import Combine // r133 (05-9): ObservableObject/@Published abajo, no vía SwiftUI
import CoreGraphics // r132 (05-2): CGPoint/CGRect/CGFloat abajo, no vía SwiftUI/UIKit
import Dispatch // r132 (05-2): DispatchQueue abajo, no vía SwiftUI/UIKit
import Foundation // r132 (05-2): NSLock/DateFormatter abajo, no vía SwiftUI/UIKit
import QuartzCore // r133 (05-9): CADisplayLink abajo, no vía UIKit
import SwiftUI
import UIKit

// r198 (05-6): el velo negro de menus/panel se
// creaba en cada render de cada menu; una vez,
// mismo velo.
private let veloMenuEnJuego = Color.black.opacity(0.35)

/// Área segura real de la ventana. La ventana del juego va a
/// pantalla completa ignorando el área segura (el juego manda),
/// así que el overlay no la recibe de SwiftUI: sin leerla de la
/// ventana, en horizontal la Dynamic Island quedaba sobre el
/// botón de sesión o el de menú rápido (centrados en el borde
/// corto) y en vertical sobre el botón de mostrar/ocultar
/// controles, dejándolos inalcanzables.
enum AreaSeguraVentana {
    static var insets: EdgeInsets {
        // r193 (05-6): compactMap+flatMap materializaban
        // dos arrays por acceso (tres por render en varias
        // vistas, con el medidor repintando); primera
        // ventana clave en el mismo orden, sin arrays.
        var ventana: UIWindow?
        for escena in UIApplication.shared.connectedScenes {
            // Solo la del teléfono (r256-07.2):
            // connectedScenes es un conjunto
            // sin orden y una escena externa
            // (TV) con ventana clave daba su
            // área segura a los botones del
            // iPhone, como ya filtraban
            // hzPantallaTelefono y la escala
            // del panel (r131).
            guard let escena = escena as? UIWindowScene,
                  escena.session.role
                      == .windowApplication
            else { continue }
            if let clave = escena.windows.first(
                where: { $0.isKeyWindow }) {
                ventana = clave
                break
            }
        }
        guard let insets = ventana?.safeAreaInsets else {
            return EdgeInsets()
        }
        return EdgeInsets(top: insets.top, leading: insets.left,
                          bottom: insets.bottom,
                          trailing: insets.right)
    }
}


// MARK: - Medidor real de fotogramas (overlay sobre el juego)
//
// Fuente real, sin cifras inventadas: mtl_present_count del
// backend Metal (fotogramas que llegaron a pantalla) muestreado
// en cada tick del display link; de ahí salen fps (presents del
// último segundo), frametime (último intervalo entre presents) y
// 1% low (percentil 99 de los intervalos de la ventana, como
// FrameStats.onePercentLowFps del original). El anillo del host
// (pn_ft_read, el Bridge.frameTimes de Android) manda en cuanto
// trae datos: el present de Metal llama a peanuts_tick por
// fotograma del juego mostrado (nvn_mtl.m, como vka_present.c;
// los generados no cuentan), así que el frametime es el real
// entre presents. El muestreo queda de respaldo hasta que el
// anillo junta 10 intervalos; su resolución es el tick del
// medidor (16,7 ms, r256 (01-3)) y se declara aquí.
final class MedidorFotogramas: ObservableObject {
    @Published private(set) var fps: Double?
    @Published private(set) var frametimeMs: Double?
    @Published private(set) var bajo1: Double?
    /// Mediana de la ventana (FrameStats.median): el
    /// objetivo contra el que se pintan las barras.
    @Published private(set) var objetivoMs: Double?
    /// Últimos intervalos (ms) para el gráfico de barras.
    @Published private(set) var intervalos: [Double] = []

    private var enlace: CADisplayLink?
    // r207 (05-3): CADisplayLink retiene su target y
    // el medidor retenía el enlace: un ciclo que solo
    // rompía parar() (onDisappear/salida de activa).
    // Si la vista dueña se desmontaba sin ese aviso,
    // el medidor vivía y tickeaba para siempre. El
    // target es un proxy débil y deinit invalida.
    // r247 (01-1): el target de CADisplayLink se despacha por
    // el runtime ObjC (@objc/#selector); una clase Swift pura
    // anidada no es representable en ObjC. NSObject, como los
    // demás delegados Swift del árbol.
    private final class ProxyTick: NSObject {
        weak var medidor: MedidorFotogramas?
        @objc func tick(_ link: CADisplayLink) {
            medidor?.tick(link)
        }
    }
    private var proxy: ProxyTick?
    private var ultimoConteo: UInt64 = 0
    private var ultimoPresent: CFTimeInterval = 0
    private var muestras: [(CFTimeInterval, UInt64)] = []
    // r197 (05-3): cabeza de las muestras vivas; las
    // caducadas se saltan sin desplazar el array en
    // cada tick y se compacta de vez en cuando.
    private var muestrasInicio = 0
    private var ventana: [Double] = []
    private var ultimaPublicacion: CFTimeInterval = 0
    private var ultimoAnillo: CFTimeInterval = 0

    func arrancar(escenaActiva: Bool = false) {
        // Fuera de activa no se crea el enlace: el tick
        // tras la suspensión metía el hueco de fondo
        // como intervalo (300 ms de Control Center =
        // frametime de 300 y 1 % bajo hundido) y las
        // muestras cruzaban el fondo. Al volver a
        // activa lo rearranca EnJuegoRealView, que es
        // el dueño; el menú rápido comparte medidor.
        guard enlace == nil,
              escenaActiva
                  || UIApplication.shared
                      .applicationState == .active
        else { return }
        // Al volver a abrir el menú, el estado del display link
        // anterior ya no describe la partida en curso.
        muestras.removeAll(keepingCapacity: true)
        muestrasInicio = 0
        ventana.removeAll(keepingCapacity: true)
        ultimoPresent = 0
        ultimaPublicacion = 0
        ultimoAnillo = 0
        limpiarPublicado() // r195 (05-2)
        ultimoConteo = PuenteMotor.fotogramasPresentados
        let proxy = ProxyTick() // r207 (05-3)
        proxy.medidor = self
        self.proxy = proxy
        let link = CADisplayLink(
            target: proxy,
            selector: #selector(ProxyTick.tick(_:)))
        // r256 (01-3): sin rango, en ProMotion el medidor
        // tickeaba a 120 Hz (y pedía esa tasa a la pantalla)
        // aunque solo publica 4 veces/s y el juego vaya a
        // 30/60: despertares y refresco por nada. A 60 el
        // conteo sigue exacto (a 120 fps delta=2 por tick,
        // intervalo medio el mismo) y el anillo del host
        // manda en frametime en cuanto trae datos; solo la
        // resolución del respaldo pasa de 8,3 a 16,7 ms.
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 30, preferred: 60, maximum: 60)
        link.add(to: .main, forMode: .common)
        enlace = link
    }

    deinit { enlace?.invalidate() } // r207 (05-3)

    func parar() {
        enlace?.invalidate()
        enlace = nil
        proxy = nil // r207 (05-3)
        // Sin cifras rancias en la foto del conmutador
        // ni ventana de antes del fondo al volver.
        muestras.removeAll(keepingCapacity: true)
        muestrasInicio = 0
        ventana.removeAll(keepingCapacity: true)
        ultimoPresent = 0
        limpiarPublicado() // r195 (05-2)
    }

    // r195 (05-2): arrancar/parar/reset reasignaban los
    // cinco @Published aunque ya estuvieran a nil/vacios
    // (parar llega en cada salida de activa y al
    // desaparecer), repintando overlay y menu sin cambio.
    private func limpiarPublicado() {
        if fps != nil { fps = nil }
        if frametimeMs != nil { frametimeMs = nil }
        if bajo1 != nil { bajo1 = nil }
        if objetivoMs != nil { objetivoMs = nil }
        if !intervalos.isEmpty { intervalos = [] }
    }

    // r207 (05-3): lo llama ProxyTick, no el enlace.
    func tick(_ link: CADisplayLink) {
        let ahora = link.timestamp
        let conteo = PuenteMotor.fotogramasPresentados
        if conteo < ultimoConteo {
            ultimoConteo = conteo
            ultimoPresent = 0
            muestras.removeAll(keepingCapacity: true)
            muestrasInicio = 0
            ventana.removeAll(keepingCapacity: true)
            limpiarPublicado() // r195 (05-2)
        }
        if conteo > ultimoConteo {
            if ultimoPresent > 0 {
                let delta = Double(conteo - ultimoConteo)
                let intervalo = (ahora - ultimoPresent) * 1000 / delta
                // Intervalos de más de 1 s son pausa/carga: el
                // original los descarta del gráfico (pn_ft_push).
                if intervalo < 1000 {
                    // Tope en Double ANTES de convertir: un salto
                    // enorme del contador pasaba el filtro de
                    // intervalo y Int(delta) crasheaba.
                    for _ in 0..<Int(min(delta, 8)) {
                        ventana.append(intervalo)
                    }
                    // r197 (05-4): el recorte a 512
                    // desplazaba la ventana entera en
                    // cada tick con presents; la ventana
                    // solo se lee al publicar (4/s) y
                    // ahi se recorta una vez, mismos
                    // valores publicados.
                }
            }
            ultimoPresent = ahora
            ultimoConteo = conteo
        }
        muestras.append((ahora, conteo))
        // r193 (05-3): removeAll escaneaba la ventana de
        // 1 s entera en cada tick del display link (hasta
        // 120/s); las muestras van en orden de tiempo y
        // solo caduca un prefijo, mismo contenido.
        // r197 (05-3): removeFirst desplazaba las ~120
        // muestras vivas en cada tick (hasta 120/s)
        // para caducar una; la cabeza avanza y el
        // array se compacta solo al pasar de 256.
        // r202 (05-1): muestras.count se releia en
        // cada vuelta del caducado por tick del
        // display link (hasta 120/s); la cuenta no
        // cambia en el bucle, una vez.
        let cuentaMuestras = muestras.count
        while muestrasInicio < cuentaMuestras,
              ahora - muestras[muestrasInicio].0 > 1.0 {
            muestrasInicio += 1
        }
        if muestrasInicio > 256 {
            muestras.removeFirst(muestrasInicio)
            muestrasInicio = 0
        }
        guard ahora - ultimaPublicacion >= 0.25 else { return }
        ultimaPublicacion = ahora
        // El anillo del host manda en cuanto trae datos.
        if ahora - ultimoAnillo >= 0.5 {
            ultimoAnillo = ahora
            let anillo = PuenteMotor.tiemposFotograma()
            if anillo.count >= 10 {
                ventana = anillo.map(Double.init)
            }
        }
        // r198 (05-1): muestras[muestrasInicio] se
        // reindexaba tres veces por publicacion.
        let primeraMuestra = muestrasInicio < muestras.count
            ? muestras[muestrasInicio] : nil
        if let primera = primeraMuestra,
           ahora > primera.0,
           conteo > primera.1 {
            let nuevoFps = Double(conteo - primera.1)
                / (ahora - primera.0)
            // Un salto del contador no debe pintar un fps
            // imposible (ni Int(inf) al formatearlo).
            // r194 (05-7): publicar el mismo valor 4/s
            // repintaba overlay y menu sin cambio.
            let fpsValido = nuevoFps.isFinite
                && nuevoFps <= 1000 ? nuevoFps : nil
            if fps != fpsValido { fps = fpsValido }
        } else if ultimoPresent > 0, ahora - ultimoPresent > 1.5 {
            // Pausa o carga sin presents: «—», como el original
            // (Session.java: pausado no da cifras del momento).
            // r193 (05-2): los cinco @Published se reasignaban
            // en cada publicacion (4/s) durante toda la pausa,
            // repintando overlay y menu sin cambio; solo si
            // algo quedaba por limpiar, mismas cifras.
            if fps != nil || frametimeMs != nil
                || bajo1 != nil || objetivoMs != nil
                || !intervalos.isEmpty {
                fps = nil
                frametimeMs = nil
                bajo1 = nil
                objetivoMs = nil
                intervalos = []
            }
            return
        }
        // r201 (05-1): ventana.count se releia en el
        // recorte, su resta y el juicio de 10 por
        // publicacion (4/s); una vez (tras recortar
        // quedan 512, que ya pasa el juicio de 10).
        let cuentaVentana = ventana.count
        if cuentaVentana > 512 { // r197 (05-4)
            ventana.removeFirst(cuentaVentana - 512)
        }
        // r198 (05-2): ventana.last y suffix(20) se
        // pedian dos veces por publicacion (4/s).
        let ultimoIntervalo = ventana.last
        if frametimeMs != ultimoIntervalo {
            frametimeMs = ultimoIntervalo
        }
        if cuentaVentana >= 10 { // r201 (05-1)
            // Selección, no ordenación entera
            // (r163-07.4): sorted() ordenaba las
            // hasta 512 muestras en cada publicación
            // (4/s) para leer la mediana y el 99 %;
            // quickselect sobre la copia da los
            // mismos dos valores en tiempo lineal.
            var ordenados = ventana
            let n = ordenados.count
            func kesimo(_ k: Int) -> Double {
                var lo = 0
                var hi = n - 1
                while lo < hi {
                    let pivote = ordenados[(lo + hi) / 2]
                    var i = lo
                    var j = hi
                    while i <= j {
                        while ordenados[i] < pivote { i += 1 }
                        while ordenados[j] > pivote { j -= 1 }
                        if i <= j {
                            ordenados.swapAt(i, j)
                            i += 1
                            j -= 1
                        }
                    }
                    if k <= j { hi = j }
                    else if k >= i { lo = i }
                    else { break }
                }
                return ordenados[k]
            }
            let nuevoObjetivo = n % 2 == 1 ? kesimo(n / 2)
                : (kesimo(n / 2 - 1) + kesimo(n / 2)) / 2
            if objetivoMs != nuevoObjetivo {
                objetivoMs = nuevoObjetivo
            }
            // Índice de FrameStats: ceil(0,99n)-1 entero.
            // Int(n*0,99) con n=100/200/… daba el peor
            // fotograma y un solo tirón hundía el 1 %
            // bajo (10 en vez de 59,9) (r60).
            let indice = (99 * n + 99) / 100 - 1
            let peor = kesimo(indice)
            // Sin cota inferior un intervalo diminuto del
            // anillo (o un salto enorme del contador) daba
            // un 1 % astronómico/infinito e Int(rounded())
            // crasheaba al pintarlo: mismo tope que fps.
            let calculado = peor > 0 ? 1000 / peor : 0
            let nuevoBajo = calculado.isFinite
                && calculado <= 1000 ? calculado : nil
            if bajo1 != nuevoBajo { bajo1 = nuevoBajo }
        } else {
            if bajo1 != nil { bajo1 = nil }
            if objetivoMs != nil { objetivoMs = nil }
        }
        // r196 (05-6): Array(suffix) asignaba los 20
        // intervalos en cada publicacion (4/s) tambien
        // sin cambio, solo para compararlos.
        let colaIntervalos = ventana.suffix(20)
        if !intervalos.elementsEqual(colaIntervalos) {
            intervalos = Array(colaIntervalos)
        }
    }
}

/// Estado térmico en palabras: iOS no da grados del SoC, así que
/// no se inventan (el original en Android lee el sensor).
func textoTermicoOverlay() -> String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "normal"
    case .fair: return "templado"
    case .serious: return "caliente"
    case .critical: return "crítico"
    @unknown default: return "—"
    }
}

/// Tamaño/texto del menú en el juego (PanelLook del
/// original): ancho 340/420/520 con tope de la parte de
/// pantalla 0,45/0,55/0,7 (en vertical manda el ajuste a
/// la ventana) y texto un paso por debajo/encima del del
/// sistema. Nadie los leía: los menús medían siempre
/// 320/340 y el texto era el del sistema (r72).
func anchoMenuEnJuego(_ tamanoMenu: String,
                      en tamano: CGSize) -> CGFloat {
    let (tope, parte): (CGFloat, CGFloat) =
        tamanoMenu == "Pequeño" ? (340, 0.45)
        : tamanoMenu == "Grande" ? (520, 0.7) : (420, 0.55)
    return min(tope,
               max(tamano.width, tamano.height) * parte,
               tamano.width * 0.86)
}

func textoMenuEnJuego(_ textoMenu: String,
                      sistema: DynamicTypeSize)
    -> DynamicTypeSize {
    // r198 (05-3): con «Normal» (o cualquier otro
    // texto) se construia allCases y se buscaba el
    // paso para devolver el mismo sistema.
    guard textoMenu == "Pequeño" || textoMenu == "Grande"
    else { return sistema }
    let pasos = DynamicTypeSize.allCases
    guard let i = pasos.firstIndex(of: sistema) else {
        return sistema
    }
    let j = textoMenu == "Pequeño" ? i - 1
        : textoMenu == "Grande" ? i + 1 : i
    return pasos[min(max(j, 0), pasos.count - 1)]
}

/// Hz de la pantalla del teléfono (r197, 05-1/2):
/// compactMap materializaba el array de escenas en
/// cada render de Rendimiento y en cada aplicación
/// en vivo de fps; primera escena de aplicación en
/// el mismo orden, sin array (r131: con TV la
/// primera puede ser la externa).
func hzPantallaTelefono() -> Int {
    // La activa primero (r261-07.2): el
    // arranque ya prefería la escena en
    // primer plano (r256-07.3) y esta vía,
    // que alimenta la etiqueta y el cambio
    // en vivo, tomaba la primera del
    // conjunto sin orden; con dos escenas
    // del teléfono la etiqueta podía decir
    // los Hz de la otra ventana.
    var hzRespaldo: Int? = nil
    for escena in UIApplication.shared.connectedScenes {
        if let escena = escena as? UIWindowScene,
           escena.session.role == .windowApplication {
            let hz = escena.screen.maximumFramesPerSecond
            if escena.activationState
                == .foregroundActive {
                hzRespaldo = hz
                break
            }
            if hzRespaldo == nil {
                hzRespaldo = hz
            }
        }
    }
    guard let hz = hzRespaldo else { return 0 }
    // r235 (01-1): con Low Power Mode un ProMotion
    // va a 60 Hz; el arranque y front_ios ya
    // capaban y esta vía no, así que cambiar el
    // límite en vivo emitía 120 y la etiqueta
    // decía que corría a 120 en esta pantalla.
    return ProcessInfo.processInfo
        .isLowPowerModeEnabled && hz > 60 ? 60 : hz
}

/// Píldora del overlay, presets del original (HudSettings):
/// Mínimo = fps; Normal = fps + térmico; Completo = fps,
/// gráfico, 1% low, frametime, térmico, batería y RAM.
/// Personalizado enseña las líneas elegidas en Ajustes
/// (r72). GPU,
/// reloj de CPU y driver no tienen fuente en iOS y no se fingen.
/// Sin datos (vista previa o antes del primer present): «—».
/// Monitorización de batería con cuentas:
/// isBatteryMonitoringEnabled es global del proceso y
/// hay dos píldoras (vista previa y juego real); si
/// coexistieran, el onDisappear de una apagaba la de
/// la otra y su bucle de 30 s no la reencendía hasta
/// cambiar el preset (r37 nombrado). Solo se apaga
/// cuando la última que la encendió se va.
private enum MonitorBateria {
    // r103 (01-3): cuentas con lock; lo tocan la tarea de batería
    // y la píldora y el tipo no garantizaba main.
    // r205 (05-8): solo bajo cerrojo.
    nonisolated(unsafe) private static var cuentas = 0
    private static let cerrojo = NSLock()
    static func encender() {
        cerrojo.lock(); cuentas += 1; cerrojo.unlock()
        // r104 (01-2): UIDevice es UIKit, solo main.
        // r105 (01-2): en main, sincrono: el async dejaba la
        // primera lectura de la tarea en -1 durante 30 s.
        if Thread.isMainThread {
            UIDevice.current.isBatteryMonitoringEnabled = true
        } else {
            DispatchQueue.main.async {
                UIDevice.current.isBatteryMonitoringEnabled = true
            }
        }
    }
    static func apagar() {
        cerrojo.lock()
        cuentas = max(0, cuentas - 1)
        let apagar = cuentas == 0
        cerrojo.unlock()
        if apagar {
            DispatchQueue.main.async {
                // Recomprobar: otro encender pudo llegar entretanto.
                cerrojo.lock(); let sigue = cuentas == 0; cerrojo.unlock()
                if sigue {
                    UIDevice.current.isBatteryMonitoringEnabled = false
                }
            }
        }
    }
}

struct PildoraOverlay: View {
    let preset: String
    let mostrarFps: Bool
    var fps: Double?
    var frametimeMs: Double?
    var bajo1: Double?
    var objetivoMs: Double?
    var intervalos: [Double] = []
    var generacionFotogramas = false
    /// Líneas del Personalizado (AjustesApp.overlay*).
    var lineasPersonalizadas: [Bool] = [true, true, true,
                                        true, true]
    @State private var bateriaTexto: String?
    @State private var bateriaNivel: Double?
    @State private var bateriaEncendida = false

    var body: some View {
        // «Mostrar fps» apaga solo la línea de fps, no la
        // píldora entera; en Mínimo sin fps no queda nada y no
        // se dibuja una píldora vacía. La píldora del original
        // (HudSettings.PILL_*) no lleva frametime ni FG: eso va
        // en la tabla de Rendimiento.
        // Ligado una vez (r161-07.5): hayAlgo
        // y las dos ramas de ViewThatFits
        // releían cada línea, y ramTexto
        // pedía la huella física y formateaba
        // hasta tres veces por repintado del
        // overlay. Mismas líneas y textos.
        // r196 (05-7): cada muestra* recalculaba
        // completo/preset y linea() por render (cinco
        // veces, con el medidor repintando); una vez.
        let esCompleto = completo
        // r198 (05-4): linea() comparaba el preset con
        // «Personalizado» cinco veces por repintado.
        let personalizado = preset == "Personalizado"
        let grafico = esCompleto && linea(0, personalizado)
        let bajo = esCompleto && linea(1, personalizado)
        let termico = preset != "Mínimo"
            && preset != "Apagado" && linea(2, personalizado)
            ? textoTermicoOverlay() : nil
        let bateria = esCompleto && linea(3, personalizado)
        let ram = esCompleto && linea(4, personalizado)
            ? ramTexto : nil
        // r195 (05-3): icono y textos se calculaban tambien
        // con la linea apagada o la pildora apagada, en
        // cada repintado del overlay.
        let icono = bateria ? iconoBateria : ""
        // r193 (05-5): el texto de fps y el de 1 % bajo se
        // formateaban en las dos ramas de ViewThatFits por
        // repintado; una vez, mismos textos.
        let textoFps = mostrarFps
            ? (fps.map { "\(Int($0.rounded())) fps" }
               ?? "— fps") : ""
        let textoBajo = bajo
            ? "1 % bajo " + (bajo1.map {
                "\(Int($0.rounded()))" } ?? "—") : ""
        // r201 (05-2): grafico && intervalos.count
        // >= 4 se juzgaba en hay y en las dos ramas
        // de ViewThatFits por repintado; una vez.
        let graficoVisible = grafico
            && intervalos.count >= 4
        let hay = mostrarFps
            || graficoVisible
            || bajo || termico != nil
            || (bateria && bateriaTexto != nil)
            || ram != nil
        return Group {
        if preset != "Apagado" && hay {
            // Completo son seis datos en fila: en vertical,
            // pantalla pequeña o Dynamic Type enorme la
            // píldora salía por los dos lados y se cortaba;
            // si no cabe en fila, va en columna.
            ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                if mostrarFps {
                    Label(textoFps,
                          systemImage: "gauge.with.dots.needle.33percent")
                }
                if graficoVisible { // r201 (05-2)
                    barras
                }
                if bajo {
                    Text(textoBajo)
                }
                if let termico {
                    Label(termico,
                          systemImage: "thermometer.medium")
                }
                if bateria, let bateria = bateriaTexto {
                    Label(bateria, systemImage: icono)
                }
                if let ram {
                    Text("RAM \(ram)")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.55), in: Capsule())
            .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 4) {
                if mostrarFps {
                    Label(textoFps,
                          systemImage: "gauge.with.dots.needle.33percent")
                }
                if graficoVisible { // r201 (05-2)
                    barras
                }
                if bajo {
                    Text(textoBajo)
                }
                if let termico {
                    Label(termico,
                          systemImage: "thermometer.medium")
                }
                if bateria, let bateria = bateriaTexto {
                    Label(bateria, systemImage: icono)
                }
                if let ram {
                    Text("RAM \(ram)")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.55), in: Capsule())
            .allowsHitTesting(false)
            }
            // Un solo elemento para VoiceOver (r93):
            // cada dato era una parada suelta sobre el
            // juego y los fps cambian cada segundo.
            .accessibilityElement(children: .combine)
        }
        }
        // La monitorización de batería se enciende al
        // aparecer y se apaga al irse, no en el body:
        // bateriaTexto era una propiedad calculada que
        // ponía isBatteryMonitoringEnabled = true en
        // cada render (dos veces, ViewThatFits) y nadie
        // lo apagaba nunca (r34/r35 nombrado).
        .task(id: bateria) { // r196 (05-7)
            guard bateria else {
                if bateriaEncendida {
                    MonitorBateria.apagar()
                    bateriaEncendida = false
                }
                if bateriaTexto != nil { bateriaTexto = nil }
                if bateriaNivel != nil { bateriaNivel = nil }
                return
            }
            if !bateriaEncendida {
                MonitorBateria.encender()
                bateriaEncendida = true
            }
            while !Task.isCancelled {
                // r104 (01-2): lectura UIDevice en main.
                let (nivel, cargando) = await MainActor.run {
                    // r195 (05-8): batteryState se leia dos veces.
                    let estado = UIDevice.current.batteryState
                    return (UIDevice.current.batteryLevel,
                     estado == .charging || estado == .full)
                }
                // r194 (05-6): porcentaje una vez y @State
                // solo si cambia (cada 30 s repintaba la
                // pildora con el mismo nivel); el empuje al
                // host sigue cada vez, que caduca a los 60 s.
                let porcentaje = nivel >= 0
                    ? Int((nivel * 100).rounded()) : nil
                let nuevoNivel = nivel >= 0
                    ? Double(nivel) : nil
                if bateriaNivel != nuevoNivel {
                    bateriaNivel = nuevoNivel
                }
                let nuevoTexto = porcentaje.map { "\($0) %" }
                if bateriaTexto != nuevoTexto {
                    bateriaTexto = nuevoTexto
                }
                pn_host_battery_set(
                    porcentaje.map { Int32($0) } ?? -1,
                    cargando ? 1 : 0)
                // r251 (01-4): sin tolerancia, los dos bucles
                 // de 30 s (píldora y juego) despertaban el
                 // proceso cada uno por su lado sin poder
                 // coalescer; la lectura caduca a los 60 s en
                 // el host, 5 s de margen no la deja caducar.
                try? await Task.sleep(
                    for: .seconds(30), tolerance: .seconds(5))
            }
        }
        .onDisappear {
            if bateriaEncendida {
                MonitorBateria.apagar()
                bateriaEncendida = false
            }
            // r195 (05-3): sin reasignar nil sobre nil.
            if bateriaTexto != nil { bateriaTexto = nil }
            if bateriaNivel != nil { bateriaNivel = nil }
        }
    }

    /// Icono según el nivel real: fijo en 75 % decía
    /// tres cuartos con la batería al 5 % (r85).
    private var iconoBateria: String {
        switch bateriaNivel ?? 0.75 {
        case ..<0.125: return "battery.0percent"
        case ..<0.375: return "battery.25percent"
        case ..<0.625: return "battery.50percent"
        case ..<0.875: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var completo: Bool {
        preset == "Completo" || preset == "Personalizado"
    }

    private func linea(_ i: Int,
                       _ personalizado: Bool) -> Bool {
        !personalizado // r198 (05-4)
            || (lineasPersonalizadas.indices.contains(i)
                && lineasPersonalizadas[i])
    }
    // r196 (05-7): muestra* sin uso tras ligar en body.
    // r197 (05-5): el blanco con opacidad se creaba
    // por barra y repintado del overlay; una vez.
    private static let colorBarraNormal =
        Color.white.opacity(0.85)
    // r198 (05-5): amarillo/rojo nacian por barra
    // alta y repintado, como el blanco de r197.
    private static let colorBarraAlta = Color.yellow
    private static let colorBarraCritica = Color.red
    private var barras: some View {
        // r195 (05-4): el objetivo se releia por barra.
        let objetivo = objetivoMs ?? 16.7
        // r201 (05-3): objetivo * 2 se calculaba en
        // el nivel y en el cubo de cada barra y
        // repintado del overlay; una vez.
        let dobleObjetivo = objetivo * 2
        return HStack(alignment: .bottom, spacing: 1) {
            // Por índices (r160-07.5):
            // Array(enumerated()) copiaba los
            // intervalos en cada repintado del
            // overlay; identidad por posición.
            ForEach(intervalos.indices, id: \.self) { i in
                let ms = intervalos[i]
                // Nivel y altura contra la mediana, como
                // FrameStats.level/bucket: con umbrales
                // fijos 17/34 un juego a 30 fps pintaba
                // todas las barras amarillas y uno a
                // 120, blancas las de 16 ms (r60).
                let nivel = ms <= objetivo * 1.15 ? 0
                    : ms >= dobleObjetivo ? 2 : 1
                let cubo = objetivo > 0 && ms > 0
                    ? min(7, Int(ms / dobleObjetivo * 8)) : 0
                Rectangle()
                    .fill(nivel == 0 ? Self.colorBarraNormal
                          : nivel == 1 ? Self.colorBarraAlta
                          : Self.colorBarraCritica)
                    .frame(width: 2,
                           height: max(2, CGFloat(cubo + 1) * 14 / 8))
            }
        }
        .frame(height: 14, alignment: .bottom)
    }

    private var ramTexto: String? {
        let huella = PuenteMotor.huellaFisica()
        guard huella > 0 else { return nil }
        let gb = Double(huella) / 1_073_741_824
        return formatoJava(gb, 1) + " GB"
    }
}

/// Toques del panel companion, multitáctiles de
/// verdad (r102): el panel solo tenía un DragGesture
/// de un dedo y mandaba siempre el id 0, así que el
/// pinch/pan de dos dedos que el runtime saca de los
/// puntos crudos (UpdateGestures: pan_zoom y on_pinch)
/// no existía en iOS, a diferencia del original. Cada
/// dedo lleva su id hasta levantarse, como el mando
/// táctil (ControlesTactiles.swift). La conversión
/// recorta al rectángulo realmente dibujado: el dedo
/// puede salir del frame (arrastrar fuera) y el
/// scaledToFit deja bandas cuando el alto tiene tope
/// (panel real en horizontal); sin recortar, el
/// runtime recibía coordenadas negativas, pasadas del
/// frame o desplazadas por la banda, y el toque caía
/// en otro sitio de la página companion (r35).
private struct ToquesPanelCompanion: UIViewRepresentable {
    let tamanoFrame: CGSize
    /// Tamaño en puntos de la tarjeta del panel (r104):
    /// es la «page view» cuyo tamaño en píxeles pide el
    /// host (nxhost_peanuts_panel) para que el runtime
    /// elija canvas/canvas_alt por la forma del panel,
    /// como en la segunda pantalla. Anunciar el frame
    /// (lo de antes) comparaba el lienzo consigo mismo
    /// y canvas_alt nunca entraba.
    let tamanoPanel: CGSize
    /// Sube para soltar todos los dedos puestos sin su
    /// fin (panel cerrado, frame retirado, app a
    /// segundo plano): el runtime los seguía viendo
    /// pulsados, como el botón/stick de r81.
    let generacionSuelta: Int

    func makeUIView(context: Context) -> VistaToquesPanelCompanion {
        let vista = VistaToquesPanelCompanion()
        vista.aplicar(tamanoFrame: tamanoFrame,
                      tamanoPanel: tamanoPanel,
                      generacionSuelta: generacionSuelta)
        return vista
    }

    func updateUIView(_ vista: VistaToquesPanelCompanion,
                      context: Context) {
        vista.aplicar(tamanoFrame: tamanoFrame,
                      tamanoPanel: tamanoPanel,
                      generacionSuelta: generacionSuelta)
    }

    static func dismantleUIView(
        _ vista: VistaToquesPanelCompanion, coordinator: Void) {
        // Por generación (r104): los dedos físicamente
        // puestos quedan en esperandoFin; soltarlos sin
        // más y restaurar el scroll dejaba que el pan
        // del ScrollView reconociera esos mismos toques
        // y desplazara el contenido bajo los dedos.
        vista.soltarTodos(porGeneracion: true)
        // r103: el ScrollView ancestro se quedaba con
        // delays/canCancel alterados para siempre tras
        // abrir el panel una vez (cabecera, deslizadores
        // y estadísticas viven en el mismo ScrollView).
        vista.restaurarDesplazamiento()
    }
}

private final class VistaToquesPanelCompanion: UIView {
    private var tamanoFrame: CGSize = .zero
    private var tamanoPanel: CGSize = .zero
    private var panelAnunciado: CGSize = .zero
    private var generacionAplicada = 0
    /// Dedos puestos: id para el runtime y último
    /// punto en píxeles del panel (para soltar en su
    /// sitio aunque el layout ya no dé conversión).
    private var dedos: [ObjectIdentifier: (id: Int32,
                                            punto: CGPoint)] = [:]
    private weak var desplazamiento: UIScrollView?
    /// Valores del ScrollView antes de tocarlos (r103),
    /// para devolverlos al desmontar o salir de ventana.
    private var desplazamientoOriginal:
        (delays: Bool, canCancel: Bool)?
    /// Dedos soltados por generación que siguen
    /// físicamente puestos (r103): su fin aún no ha
    /// llegado y el scroll no debe re-habilitarse bajo
    /// ellos, o su pan desplaza el panel.
    private var esperandoFin: Set<ObjectIdentifier> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
        // La etiqueta de VoiceOver la lleva la imagen
        // de debajo; esta capa solo recoge dedos.
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("sin storyboard") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            // r103: al salir de ventana se devuelve el
            // ScrollView como estaba; antes el guard
            // retornaba sin deshacer nada.
            restaurarDesplazamiento()
            return
        }
        // El panel vive en un ScrollView: sin esto el
        // desplazamiento retenía el toque (delay) y su
        // pan cancelaba los dedos del companion al
        // arrastrar. Con dedos puestos el desplazamiento
        // se apaga (abajo) y vuelve al levantarlos; el
        // resto del panel sigue desplazable desde fuera
        // del frame.
        var vista = superview
        while let actual = vista {
            if let scroll = actual as? UIScrollView {
                if desplazamiento !== scroll {
                    restaurarDesplazamiento()
                    desplazamiento = scroll
                }
                // También si es el mismo ScrollView tras
                // un desmontaje con dedos puestos (r104):
                // restaurar ya devolvió delays/canCancel
                // y sin recapturarlos el próximo
                // desmontaje no los restauraría.
                if desplazamientoOriginal == nil {
                    desplazamientoOriginal =
                        (scroll.delaysContentTouches,
                         scroll.canCancelContentTouches)
                }
                scroll.delaysContentTouches = false
                scroll.canCancelContentTouches = false
                // Nuevo montaje sin dedos pendientes: el
                // scroll que un desmontaje dejó apagado
                // (r104) vuelve a habilitarse aquí.
                if dedos.isEmpty && esperandoFin.isEmpty {
                    scroll.isScrollEnabled = true
                }
                break
            }
            vista = actual.superview
        }
        anunciarPanel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        anunciarPanel()
    }

    // r196 (05-2): compactMap materializaba el array
    // de escenas en cada anuncio y en cada toque/
    // movimiento sin ventana; primera escena de
    // aplicacion en el mismo orden, sin array
    // (r131: con TV la primera puede ser la externa).
    private var escalaPantalla: CGFloat {
        if let escala = window?.screen.scale {
            return escala
        }
        for escena in UIApplication.shared.connectedScenes {
            if let escena = escena as? UIWindowScene,
               escena.session.role == .windowApplication {
                return escena.screen.scale
            }
        }
        return 1 // r130 (01-9): sin UIScreen.main
    }

    /// Anuncia al host el tamaño real del panel en
    /// píxeles (r104), al montar y cuando cambia: sin
    /// esto mandaba el 1240×1080 por defecto hasta el
    /// primer toque y luego el tamaño del frame, y
    /// SelectCanvas nunca elegía canvas_alt. Sin
    /// tamaño de panel (aún sin medir) se anuncia el
    /// frame, como antes.
    private func anunciarPanel() {
        // r195 (05-5): sin tamano no hace falta la escala
        // (que sin ventana recorre las escenas).
        // r196 (05-1): la base se juzgaba dos veces
        // (basePrevia y base, resto de r195).
        // r201 (05-4): ancho/alto de la base y de
        // los pixeles se releian en la eleccion, la
        // guarda, el calculo y el anuncio, en cada
        // layout del panel; una vez cada par.
        let anchoPanel = tamanoPanel.width
        let altoPanel = tamanoPanel.height
        let base = anchoPanel > 0 && altoPanel > 0
            ? tamanoPanel : tamanoFrame
        let anchoBase = base.width
        let altoBase = base.height
        guard anchoBase > 0, altoBase > 0
        else { return }
        let escala = escalaPantalla
        guard escala > 0 else { return }
        let anchoPixeles = (anchoBase * escala).rounded()
        let altoPixeles = (altoBase * escala).rounded()
        let pixeles = CGSize(width: anchoPixeles,
                             height: altoPixeles)
        guard pixeles != panelAnunciado else { return }
        panelAnunciado = pixeles
        CompanionRuntime.panel(ancho: Int(anchoPixeles),
                               alto: Int(altoPixeles))
    }

    func aplicar(tamanoFrame: CGSize, tamanoPanel: CGSize,
                 generacionSuelta: Int) {
        // r195 (05-5): updateUIView llega en cada render
        // del panel (frame a 30 fps) y anunciarPanel
        // recalculaba escala/pixeles aunque nada cambiara;
        // el layout sigue anunciando si cambia la escala.
        let cambian = tamanoFrame != self.tamanoFrame
            || tamanoPanel != self.tamanoPanel
        // r196 (05-3): los tamanos se reasignaban en
        // cada updateUIView (frame a 30 fps) sin cambio.
        if cambian {
            self.tamanoFrame = tamanoFrame
            self.tamanoPanel = tamanoPanel
            anunciarPanel()
        }
        if generacionSuelta != generacionAplicada {
            generacionAplicada = generacionSuelta
            soltarTodos(porGeneracion: true)
        }
    }

    /// Suelta los dedos ante el runtime. Por generación
    /// (fondo/cierre con los dedos aún puestos, r103)
    /// el scroll sigue apagado hasta que esos dedos
    /// terminen de verdad: re-habilitarlo ahí dejaba
    /// que su pan desplazara el panel bajo los dedos,
    /// aunque sus movimientos ya se ignoraran.
    func soltarTodos(porGeneracion: Bool = false) {
        for dedo in dedos.values {
            CompanionRuntime.toque(
                id: dedo.id, x: Float(dedo.punto.x),
                y: Float(dedo.punto.y), abajo: false)
        }
        // r196 (05-5): formUnion/dedos=[:]/scroll se
        // tocaban tambien sin dedos (cierre/fondo
        // repetidos); solo si hay algo que soltar.
        if porGeneracion, !dedos.isEmpty {
            esperandoFin.formUnion(dedos.keys)
        }
        if !dedos.isEmpty { dedos = [:] }
        if esperandoFin.isEmpty,
           desplazamiento?.isScrollEnabled == false {
            desplazamiento?.isScrollEnabled = true
        }
    }

    /// Devuelve el ScrollView ancestro a como estaba
    /// (r103): delays/canCancel originales y scroll
    /// habilitado, como el resto de la app. Con dedos
    /// aún puestos (r104) el scroll queda apagado y la
    /// referencia se conserva: re-habilitarlo en el
    /// desmontaje dejaba que su pan reconociera esos
    /// toques y desplazara el contenido bajo los
    /// dedos, justo lo que esperandoFin evitaba con la
    /// vista montada. Se re-habilita cuando esos dedos
    /// terminan (soltar) o en el siguiente montaje.
    func restaurarDesplazamiento() {
        // r204 (05-9): dedos/esperandoFin se juzgaban
        // en las dos ramas del desmontaje; una vez,
        // mismo veredicto (nada los toca entre medias).
        let sinDedosNiEspera = dedos.isEmpty
            && esperandoFin.isEmpty
        if let desplazamiento, let desplazamientoOriginal {
            desplazamiento.delaysContentTouches =
                desplazamientoOriginal.delays
            desplazamiento.canCancelContentTouches =
                desplazamientoOriginal.canCancel
            desplazamientoOriginal = nil
            if sinDedosNiEspera { // r204 (05-9)
                desplazamiento.isScrollEnabled = true
                self.desplazamiento = nil
            } else {
                desplazamiento.isScrollEnabled = false
            }
        } else if sinDedosNiEspera { // r204 (05-9)
            desplazamiento = nil
        }
    }

    /// Punto del toque en píxeles del panel (r104):
    /// el host dice que tras anunciar el panel los
    /// toques van en sus píxeles y el runtime escala
    /// al lienzo (TouchRect: el lienzo encajado en el
    /// panel, con bandas). La fracción dentro del
    /// rectángulo dibujado se lleva a ese mismo
    /// encaje en píxeles del panel, así el runtime
    /// deshace la conversión y el toque cae donde se
    /// ve, también con canvas_alt. Sin tamaño de
    /// panel se manda en píxeles del frame, como antes.
    private func enPanel(_ punto: CGPoint) -> CGPoint? {
        let tamano = bounds.size
        // r199 (05-1): ancho/alto del frame se releian
        // en guarda, escala, dibujado, retorno sin
        // panel, escalaPanel y encajado, por toque.
        let anchoFrame = tamanoFrame.width
        let altoFrame = tamanoFrame.height
        // r200 (05-1): ancho/alto de bounds y del
        // dibujado se releian en guarda, escala,
        // origen y fracciones, por toque.
        let anchoTamano = tamano.width
        let altoTamano = tamano.height
        guard anchoTamano > 0, altoTamano > 0,
              anchoFrame > 0, altoFrame > 0
        else { return nil }
        let escala = min(anchoTamano / anchoFrame,
                         altoTamano / altoFrame)
        let anchoDibujado = anchoFrame * escala
        let altoDibujado = altoFrame * escala
        let origen = CGPoint(
            x: (anchoTamano - anchoDibujado) / 2,
            y: (altoTamano - altoDibujado) / 2)
        let fraccionX = min(max(punto.x - origen.x, 0),
                            anchoDibujado) / anchoDibujado
        let fraccionY = min(max(punto.y - origen.y, 0),
                            altoDibujado) / altoDibujado
        // r201 (05-5): ancho/alto del panel, del
        // panel en pixeles y del encajado se releian
        // en la guarda, la escala y el punto final,
        // por toque; una vez cada par.
        let anchoPanel = tamanoPanel.width
        let altoPanel = tamanoPanel.height
        guard anchoPanel > 0, altoPanel > 0
        else {
            return CGPoint(x: fraccionX * anchoFrame,
                           y: fraccionY * altoFrame)
        }
        let escalaPantalla = escalaPantalla // r196 (05-2)
        let anchoPanelPx = (anchoPanel * escalaPantalla)
            .rounded()
        let altoPanelPx = (altoPanel * escalaPantalla)
            .rounded()
        let escalaPanel = min(anchoPanelPx / anchoFrame,
                              altoPanelPx / altoFrame)
        let anchoEncajado = anchoFrame * escalaPanel
        let altoEncajado = altoFrame * escalaPanel
        return CGPoint(
            x: (anchoPanelPx - anchoEncajado) / 2
                + fraccionX * anchoEncajado,
            y: (altoPanelPx - altoEncajado) / 2
                + fraccionY * altoEncajado)
    }

    private func enviar(_ toque: UITouch, nuevo: Bool,
                        abajo: Bool) {
        let clave = ObjectIdentifier(toque)
        if !abajo {
            guard let dedo = dedos.removeValue(forKey: clave)
            else { return }
            let punto = enPanel(toque.location(in: self))
                ?? dedo.punto
            CompanionRuntime.toque(
                id: dedo.id, x: Float(punto.x),
                y: Float(punto.y), abajo: false)
            return
        }
        guard let punto = enPanel(toque.location(in: self))
        else { return }
        let id: Int32
        if let dedo = dedos[clave] {
            id = dedo.id
        } else if nuevo {
            // Id libre más bajo; el runtime capa su
            // lista de dedos y iOS no da más de 10.
            // r195 (05-6): Set+map por dedo nuevo para
            // buscar entre como mucho 10 ids.
            guard let libre = (0..<10).first(where: { candidato in
                !dedos.values.contains { $0.id == Int32(candidato) }
            })
            else { return }
            id = Int32(libre)
        } else {
            return   // movimiento de un dedo no registrado
        }
        dedos[clave] = (id, punto)
        // El panel ya va anunciado desde el layout
        // (r104); aquí solo se asegura antes del toque.
        // r196 (05-4): se anunciaba en cada movimiento
        // de dedo; aplicar/layout ya anuncian al
        // cambiar el tamano, aqui solo si nunca se hizo.
        if nuevo || panelAnunciado == .zero {
            anunciarPanel()
        }
        CompanionRuntime.toque(
            id: id, x: Float(punto.x), y: Float(punto.y),
            abajo: true)
    }

    override func touchesBegan(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        desplazamiento?.isScrollEnabled = false
        for toque in touches {
            enviar(toque, nuevo: true, abajo: true)
        }
        if dedos.isEmpty && esperandoFin.isEmpty {
            desplazamiento?.isScrollEnabled = true
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        for toque in touches {
            enviar(toque, nuevo: false, abajo: true)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        soltar(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>,
                                   with event: UIEvent?) {
        soltar(touches)
    }

    private func soltar(_ touches: Set<UITouch>) {
        for toque in touches {
            // Fin físico de un dedo soltado por
            // generación (r103): ya no retiene el scroll.
            esperandoFin.remove(ObjectIdentifier(toque))
            enviar(toque, nuevo: false, abajo: false)
        }
        if dedos.isEmpty && esperandoFin.isEmpty {
            desplazamiento?.isScrollEnabled = true
        }
    }
}

/// Velo CRT sobre el frame companion (CrtFilter.bottom
/// del original): líneas/máscara/viñeta según el modo,
/// dibujado sobre la imagen del panel. El present
/// principal sigue sin lector Metal; el panel sí puede
/// pintarlo y el interruptor no lo leía nadie (r72).
struct VeloCRT: View {
    // r196 (05-8): colores de la mascara una vez.
    private static let coloresMascara = [
        Color.red.opacity(0.16),
        Color.green.opacity(0.16),
        Color.blue.opacity(0.16),
    ]
    // r197 (05-6): oscuro/mascara/viñeta se creaban
    // en cada repintado del panel (10 fps); una vez,
    // mismo velo. La viñeta fuerte/suave, dos juegos.
    private static let colorOscuro =
        Color.black.opacity(0.22)
    private static let colorMascara =
        Color.black.opacity(0.12)
    private static let vinetaSuave = Gradient(colors: [
        .clear, Color.black.opacity(0.3)])
    private static let vinetaFuerte = Gradient(colors: [
        .clear, Color.black.opacity(0.45)])
    let modo: Int
    var body: some View {
        Canvas { ctx, tamano in
            // r201 (05-6): tamano.width/height se
            // releian en la guarda y en cada vuelta
            // de los bucles de puntos/franjas/lineas
            // (10 fps); una vez, mismo velo.
            let anchoVelo = tamano.width
            let altoVelo = tamano.height
            guard modo > 0, anchoVelo > 0,
                  altoVelo > 0 else { return }
            // Un Path por color, no un fill por punto/
            // franja: el panel repinta a 10 fps y la
            // matriz de puntos eran miles de fills por
            // frame sobre el juego (r73). Sin solapes
            // dentro de cada color, se pinta igual.
            // r196 (05-8): oscuro se calculaba tambien
            // en el modo 5, que no lo usa, y el array de
            // colores con su opacidad nacia en cada
            // repintado del panel (10 fps).
            if modo == 4 {
                let oscuro = Self.colorOscuro // r197 (05-6)
                var puntos = Path()
                var y: CGFloat = 2
                while y < altoVelo {
                    var x: CGFloat = 2
                    while x < anchoVelo {
                        puntos.addEllipse(in: CGRect(
                            x: x, y: y, width: 2, height: 2))
                        x += 4
                    }
                    y += 4
                }
                ctx.fill(puntos, with: .color(oscuro))
                return
            }
            if modo == 5 {
                for (i, color) in Self.coloresMascara
                    .enumerated() {
                    var franjas = Path()
                    var x = CGFloat(i * 3)
                    while x < anchoVelo {
                        franjas.addRect(CGRect(
                            x: x, y: 0, width: 1,
                            height: altoVelo))
                        x += 9
                    }
                    ctx.fill(franjas, with: .color(color))
                }
                return
            }
            let oscuro = Self.colorOscuro // r197 (05-6)
            var lineas = Path()
            var y: CGFloat = 0
            while y < altoVelo {
                lineas.addRect(CGRect(
                    x: 0, y: y, width: anchoVelo,
                    height: 1))
                y += 3
            }
            ctx.fill(lineas, with: .color(oscuro))
            if modo >= 2 {
                var mascara = Path()
                var x: CGFloat = 0
                while x < anchoVelo {
                    mascara.addRect(CGRect(
                        x: x, y: 0, width: 1,
                        height: altoVelo))
                    x += 3
                }
                ctx.fill(mascara, with: .color(
                    Self.colorMascara)) // r197 (05-6)
                // Viñeta (el curvado del modo 3 no se
                // finge: misma viñeta, más fuerte).
                let radio = max(anchoVelo,
                                altoVelo) * 0.75
                ctx.fill(Path(CGRect(origin: .zero,
                                     size: tamano)),
                         with: .radialGradient(
                            modo >= 3 ? Self.vinetaFuerte
                                : Self.vinetaSuave, // r197 (05-6)
                            center: CGPoint(
                                x: anchoVelo / 2,
                                y: altoVelo / 2),
                            startRadius: radio * 0.55,
                            endRadius: radio))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Menús en el juego + companion en panel + overlay, traducción de
/// `ingame/*`, `companion/*` y `overlay/*` del original 0.2.3 a una sola
/// pantalla: menú de sesión desde la izquierda, menú rápido desde la
/// derecha, panel companion deslizable y píldora de rendimiento.
/// Es la vista previa fiel accesible desde la página del juego: sin motor
/// los fps son «—» y nada finge estar jugando. Al jugar de verdad la
/// misma píldora y los menús viven sobre DmRootVC (EnJuegoRealView)
/// con los contadores reales del present de Metal.
struct VistaPreviaEnJuegoView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var textoSistema
    @Environment(\.dismiss) private var cerrar
    @Environment(\.scenePhase) private var faseEscena
    let juegoID: String
    @State private var sesionAbierta = false
    @State private var rapidoAbierto = false
    @State private var panelAbierto = false
    /// Foco VoiceOver de menús/panel (r268-07.3):
    /// al abrir un menú modal el botón de borde
    /// enfocado quedaba bajo el velo y al cerrar
    /// el control enfocado desaparecía; el foco
    /// entra al menú y vuelve a su botón de borde.
    @AccessibilityFocusState
    private var focoVozEnJuego: String?
    @State private var pausado = false
    @State private var pausaInicialDecidida = false
    @State private var frameCompanion: UIImage?
    /// La página companion pasó a espejo del juego
    /// (r103): el runtime limpió su UI y el panel lo
    /// dice en vez de enseñar la página anterior.
    @State private var paginaEspejo = false
    @State private var generacionSueltaPanel = 0
    @State private var sinFrameCompanion = 0
    // r191 (05-4): contenidoPanel escaneaba el disco
    // (hasta 4.096 carpetas y su manifiesto) en cada
    // render sin frame; se calcula al abrir el panel y
    // se reusa mientras siga abierto. Mismo texto.
    @State private var contenidoPanelCache: String?
    @State private var aviso: String?
    @State private var confirmarParar = false
    @State private var exportandoRegistro = false
    // r207 (05-4): el medidor de la previa lo posee
    // esta vista; el menú lo recibía por el valor por
    // defecto de su @ObservedObject, que se recreaba
    // en cada init de la vista del menú.
    @StateObject private var medidorPrevia =
        MedidorFotogramas()

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    private var juego: JuegoBiblioteca? {
        tienda.juego(id: juegoID) // r192 (05-3): indice cacheado, sin reescanear 10.000 por render
    }
    /// Si el frame que guarda el host es de este juego
    /// (r103): es un global del proceso sin dueño y la
    /// previa de otro juego pintaba y tocaba el
    /// companion del anterior mientras el proceso
    /// vivía. Sin runtime cargado (o sin símbolo) no
    /// hay frame ajeno que enseñar.
    private var frameEsDeEsteJuego: Bool {
        guard let titulo = CompanionRuntime.tituloRuntime()
        else { return true }
        return UInt64(juegoID, radix: 16) == titulo
    }

    var body: some View {
        // Juego ligado una vez (r163-07.3): cada
        // acceso a `juego` escaneaba la biblioteca
        // (hasta 10 000) y el cuerpo lo leía en el
        // mando, el panel, la clave de tarea y
        // dentro de la tarea, en cada repintado.
        let juegoActual = juego
        // r202 (05-2): el juicio de panel visible se
        // repetia en el cuerpo, la clave de la tarea,
        // su visible y el cambio de escena, por
        // repintado; una vez, mismo panel.
        let panelVisible = panelAbierto
            && tienda.ajustes.panelEnJuego
            && juegoActual?.ajustes.panelCompanion == true
        // r203 (05-1): textoMenu se releia de tienda
        // para el menu de sesion y el rapido en cada
        // repintado; una vez, mismo tamano de texto.
        let textoMenuGlobal = tienda.ajustes.textoMenu
        return GeometryReader { geo in
            // r200 (05-2): geo.size se pedia para el
            // panel y los dos menus en cada repintado.
            let tamanoGeo = geo.size
            ZStack {
                fondoJuego
                if let juegoActual,
                   juegoActual.ajustes.controlesTactiles {
                    MandoTactilVista(
                        disposicion: tienda.superficie.disposicion(paraJuego: juegoID),
                        opacidadJuego: juegoActual.ajustes.opacidadControles)
                        .padding(10)
                }
                overlay
                botonesBorde
                if panelVisible { panelCompanion(tamanoGeo) } // r202 (05-2)
                if sesionAbierta {
                    menuSesion(tamanoGeo)
                        .dynamicTypeSize(textoMenuEnJuego(
                            textoMenuGlobal, // r203 (05-1)
                            sistema: textoSistema))
                }
                if rapidoAbierto {
                    menuRapido(tamanoGeo)
                        .dynamicTypeSize(textoMenuEnJuego(
                            textoMenuGlobal, // r203 (05-1)
                            sistema: textoSistema))
                }
                if pausado {
                    Label("Pausa (vista previa)", systemImage: "pause.circle.fill")
                        .font(.headline).foregroundStyle(.white)
                        .padding(12)
                        .background(.black.opacity(0.55), in: Capsule())
                }
            }
        }
        // Foco de menús/panel (r268-07.3): al abrir
        // entra a su primer control y al cerrar
        // vuelve a su botón de borde, salvo que el
        // cierre sea para abrir el otro menú/panel
        // (ese onChange pone su entrada). El menú
        // de sesión y el rápido son modales: con
        // VoiceOver el foco no puede estar fuera.
        .onChange(of: sesionAbierta) { _, abierta in
            if abierta {
                focoVozEnJuego = "sesion-Volver al juego"
            } else if !rapidoAbierto, !panelAbierto {
                focoVozEnJuego = "borde-sesion"
            }
        }
        .onChange(of: rapidoAbierto) { _, abierto in
            if abierto {
                focoVozEnJuego = "rapido-cerrar"
            } else if !panelAbierto, !sesionAbierta {
                focoVozEnJuego = "borde-rapido"
            }
        }
        .onChange(of: panelAbierto) { _, abierto in
            if abierto {
                focoVozEnJuego = "panel-cerrar"
            } else if !sesionAbierta, !rapidoAbierto {
                focoVozEnJuego = "borde-panel"
            }
        }
        .onAppear {
            // «Empezar en pausa» solo al nacer, como en
            // el juego real (pausaInicialDecidida): al
            // reaparecer tras una hoja volvía a pausar
            // aunque el jugador ya hubiera reanudado
            // (r69). «Panel en el juego» manda siempre.
            if !pausaInicialDecidida {
                pausaInicialDecidida = true
                if tienda.ajustes.empezarPausado {
                    pausado = true
                }
            }
            if !tienda.ajustes.panelEnJuego { panelAbierto = false }
        }
        .task(id: panelVisible) { // r202 (05-2)
            // El panel lee el frame del runtime mientras está
            // abierto de verdad (con «Panel en el juego»
            // apagado no se presenta nada al runtime); sin
            // paquete cargado no hay frame y quedan estadísticas.
            let visible = panelVisible // r202 (05-2)
            // Pulso de antes de abrir (o de cerrado):
            // el host lo guarda hasta que se lee y
            // vibraba rancio al abrir el panel (r66).
            // Solo si es de este juego (r106, 05-4): la
            // previa de otro consumía el háptico del
            // companion en marcha y su presente(false)
            // apagaba el panel real abierto.
            if frameEsDeEsteJuego {
                _ = CompanionRuntime.hapticoPendiente()
                CompanionRuntime.presente(
                    visible && faseEscena == .active)
            }
            guard visible else {
                // Al cerrar, el frame no queda guardado:
                // al reabrir se pintaba y tocaba el de
                // antes de cerrar hasta que llegaba uno
                // nuevo o pasaban los ~2 s de rancio.
                // r193 (05-1): solo si cambia (abajo).
                if frameCompanion != nil {
                    frameCompanion = nil
                }
                if paginaEspejo { paginaEspejo = false }
                if sinFrameCompanion != 0 {
                    sinFrameCompanion = 0
                }
                return
            }
            // Al (re)abrir, el último frame se reentrega
            // (r102): el runtime solo publica al cambiar
            // la página y el host consume el frame una
            // vez; sin esto una página estática quedaba
            // en blanco tras cerrar/abrir.
            if frameEsDeEsteJuego {
                CompanionRuntime.reentregarFrame()
            }
            while !Task.isCancelled {
                // r257 (01-3): plazo desde el inicio de la
                // vuelta, no dormir el periodo tras el trabajo:
                // el sondeo era trabajo+33 ms y las cuentas de
                // rancio (15/60 sondeos = ~0,5/2 s) se estiraban.
                let vuelta = ContinuousClock.now
                guard UIApplication.shared.applicationState == .active
                else {
                    // En fondo el frame envejece sin que la
                    // cuenta de rancio corra: al volver se
                    // pintaba el de antes de salir.
                    // r193 (05-1): sin reescribir @State
                    // cada segundo en fondo si ya estaba.
                    // r194 (05-2): la generacion subia cada
                    // segundo en fondo aunque ya no hubiera
                    // frame que soltar, invalidando el panel.
                    if frameCompanion != nil {
                        frameCompanion = nil
                        generacionSueltaPanel += 1
                    }
                    if sinFrameCompanion != 0 {
                        sinFrameCompanion = 0
                    }
                    // r262 (01-4): en fondo/otro juego no hay
                    // ritmo que guardar: tolerancia para
                    // coalescer el despertar (abajo igual).
                    try? await Task.sleep(until: vuelta.advanced(by: .seconds(1)), tolerance: .milliseconds(100), clock: .continuous)
                    continue
                }
                if !frameEsDeEsteJuego {
                    // r103: el companion en marcha es de
                    // otro juego; su frame no se pinta ni
                    // se toca desde esta previa.
                    if frameCompanion != nil {
                        frameCompanion = nil
                        generacionSueltaPanel += 1
                    }
                    // r193 (05-1): cada 250 ms se reescribia
                    // paginaEspejo aunque ya fuera false.
                    if paginaEspejo { paginaEspejo = false }
                    try? await Task.sleep(until: vuelta.advanced(by: .milliseconds(250)), tolerance: .milliseconds(50), clock: .continuous) // r262 (01-4)
                    continue
                }
                CompanionRuntime.presente(
                    faseEscena == .active)
                if let nuevo = CompanionRuntime.frame() {
                    frameCompanion = nuevo
                    // r193 (05-1): por frame (33 ms) se
                    // reescribian dos @State sin cambio.
                    if paginaEspejo { paginaEspejo = false }
                    if sinFrameCompanion != 0 {
                        sinFrameCompanion = 0
                    }
                } else {
                    // r191 (05-6): estadoRuntime se pedia dos
                    // veces por sondeo sin frame (cada 33 ms)
                    // en las dos ramas; una, mismo veredicto.
                    let estado = CompanionRuntime.estadoRuntime()
                    if estado == 1
                        && !CompanionRuntime.hayFrameEnHost() {
                    // r103: página espejo (o runtime
                    // destruido): el host ya no guarda
                    // frame; la página anterior se retira
                    // y deja de tocarse, no se queda eterna.
                    if frameCompanion != nil {
                        frameCompanion = nil
                        generacionSueltaPanel += 1
                        paginaEspejo = true
                        sinFrameCompanion = 0
                    } else {
                        // r104: abrir ya en espejo también
                        // se dice. Sin frame pintado antes
                        // el aviso nunca salía y se veían
                        // estadísticas con «Companion en
                        // el panel». Estado 1 es cargado;
                        // tras la reentrega, ~0,5 s de
                        // sondeos sin frame en el host ya
                        // no es «todavía carga». Si luego
                        // llega un frame, arriba se apaga.
                        // r194 (05-1): pasado el umbral se
                        // reescribia paginaEspejo y la cuenta
                        // crecia sin tope cada 33 ms.
                        if sinFrameCompanion <= 15 {
                            sinFrameCompanion += 1
                            if sinFrameCompanion > 15 {
                                paginaEspejo = true
                            }
                        }
                    }
                    } else if estado != 1 {
                    // Ya no es espejo si el runtime dejó de
                    // estar cargado (r104).
                    if paginaEspejo { paginaEspejo = false } // r193 (05-1)
                    // Sin paquete cargado no hay frame que
                    // conservar: a los ~2 s sin frame nuevo
                    // el último no se queda pintado ni
                    // tocable (r36/r37). Con paquete cargado
                    // (estado 1) una página estática no
                    // republica y su frame no caduca, como
                    // en la segunda pantalla del original
                    // (r102: antes desaparecía a los ~2 s).
                    // r194 (05-1): a los ~2 s se ponia el
                    // frame a nil y subia la generacion en
                    // cada sondeo (33 ms) para siempre.
                    if sinFrameCompanion <= 60 {
                        sinFrameCompanion += 1
                        if sinFrameCompanion > 60,
                           frameCompanion != nil {
                            frameCompanion = nil
                            generacionSueltaPanel += 1
                        }
                    }
                    } else if sinFrameCompanion != 0 {
                    sinFrameCompanion = 0 // r193 (05-1)
                    }
                }
                CompanionRuntime.tocarHaptico(
                    vibracionApp: tienda.ajustes.vibracionApp)
                try? await Task.sleep(until: vuelta.advanced(by: .milliseconds(33)), clock: .continuous)
            }
        }
        .onDisappear {
            generacionSueltaPanel += 1
            if frameEsDeEsteJuego {
                CompanionRuntime.presente(false)
            }
        }
        .onChange(of: panelAbierto) { _, abierto in
            if !abierto {
                generacionSueltaPanel += 1
                contenidoPanelCache = nil // r191 (05-4)
            }
        }
        .onChange(of: juegoID) { _, _ in
            generacionSueltaPanel += 1
            // Menús/frame/aviso del juego anterior (r67).
            sesionAbierta = false; rapidoAbierto = false
            panelAbierto = false
            // El juego nuevo nace como al abrir su
            // previa: con «Empezar en pausa» pausado,
            // no siempre reanudado (r69).
            pausaInicialDecidida = true
            pausado = tienda.ajustes.empezarPausado
            frameCompanion = nil; sinFrameCompanion = 0
            contenidoPanelCache = nil // r191 (05-4)
            paginaEspejo = false
            aviso = nil; confirmarParar = false
            exportandoRegistro = false
        }
        .onChange(of: faseEscena) { antes, nueva in
            // Al salir de activa, fuera el frame: el
            // bucle de 33 ms puede quedar suspendido
            // en fondo sin iterar y al volver pintaba
            // y tocaba el frame de antes de salir
            // hasta 2 s (la limpieza en fondo del
            // bucle solo corría si llegaba a iterar).
            if nueva != .active {
                frameCompanion = nil
                sinFrameCompanion = 0
                generacionSueltaPanel += 1
            }
            // El frame se limpiaba pero el runtime
            // seguía con el panel «presente» en fondo
            // (renderizando una página invisible);
            // al volver se repone solo si sigue abierto.
            if frameEsDeEsteJuego {
                CompanionRuntime.presente(
                    nueva == .active && panelVisible) // r202 (05-2)
            }
            // Al volver a activa el frame se había
            // limpiado: reentrega del último (r102).
            if nueva == .active && panelAbierto
                && frameEsDeEsteJuego {
                CompanionRuntime.reentregarFrame()
            }
            // «Pausa al volver», como en real (r72).
            if antes == .background, nueva == .inactive,
               juegoActual?.ajustes.pausaAlVolver == true {
                pausado = true
            }
        }
        .sheet(isPresented: $exportandoRegistro) {
            NavigationStack {
                Form {
                    if let juegoActual {
                        ShareLink(item: registro(juegoActual)) {
                            Label("Compartir registro",
                                  systemImage: "square.and.arrow.up")
                        }
                        Text("Incluye el registro del motor. Las rutas de tu "
                             + "iPhone y tu ID de jugador van ocultos; "
                             + "compártelo solo con quien quieras que "
                             + "lo vea.")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                    }
                }.temaFormulario()
                .navigationTitle("Compartir registro")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") {
                            exportandoRegistro = false
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .navigationTitle("En el juego (vista previa)")
        .navigationBarTitleDisplayMode(.inline)
        .alert("En el juego", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .confirmationDialog("¿Parar el juego? Se pierde lo no guardado.",
                            isPresented: $confirmarParar,
                            titleVisibility: .visible) {
            Button("Seguir jugando", role: .cancel) {}
            Button("Parar", role: .destructive) { cerrar() }
        }
    }

    // MARK: Fondo y overlay

    @ViewBuilder private var fondoJuego: some View {
        if let datos = tienda.caratulas[juegoID],
           let imagen = AmiiboBase.imagenAcotada(
            datos, maximoLado: 1024,
            dueno: "caratula:" + juegoID) {
            Image(uiImage: imagen).resizable().scaledToFill()
                .overlay(Color.black.opacity(0.45))
                .clipped()
                // Fondo decorativo (r297 (05-2)):
                // la caratula de fondo de la previa
                // era una parada de imagen muda
                // antes del nombre; gemelo del
                // fondo del lienzo del editor (r96).
                .accessibilityHidden(true)
        } else {
            LinearGradient(colors: [.black, tema.tinte],
                           startPoint: .top, endPoint: .bottom)
        }
        VStack(spacing: 6) {
            Text(juego?.catalogo.nombre ?? "Juego")
                .font(.title3.bold()).foregroundStyle(.white)
                // Encabezado del rotor (r268-07.4),
                // como el nombre en la página del
                // juego (r255-07.3).
                .accessibilityAddTraits(.isHeader)
            Text("Vista previa de los menús. El juego real se abre con "
                 + "Jugar en la biblioteca o en su página; aquí nada "
                 + "finge estar en marcha.")
                .font(.caption).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 70)
    }

    /// La misma píldora que va sobre el juego real; en vista
    /// previa sin motor los datos son «—», no cifras inventadas.
    private var overlay: some View {
        // Juego una vez (r163-07.3), como en el
        // cuerpo: la píldora lo escaneaba por render.
        let juegoActual = juego
        return VStack {
            HStack {
                PildoraOverlay(
                    preset: tienda.ajustes.overlay,
                    mostrarFps: tienda.ajustes.mostrarFps,
                    generacionFotogramas: juegoActual?.ajustes
                        .generacionFotogramasEleccion
                        ?? tienda.ajustes.generacionFotogramasGlobal,
                    lineasPersonalizadas: tienda.ajustes
                        .lineasOverlayPersonalizadas)
                Spacer()
            }
            Spacer()
        }
        .padding(12)
    }

    private var estadoTermico: String {
        "Térmico: \(textoTermicoOverlay())"
    }

    private var botonesBorde: some View {
        // Juego una vez (r163-07.3): el botón del
        // panel escaneaba la biblioteca por render.
        let juegoActual = juego
        return HStack {
            Button { sesionAbierta.toggle(); rapidoAbierto = false } label: {
                Image(systemName: "sidebar.leading")
                    .padding(10).background(.black.opacity(0.5), in: Circle())
                    .foregroundStyle(.white)
                    // Objetivo táctil 44 pt (r86): el círculo
                    // visual no crece; sin el marco, fallar el
                    // botón mandaba el toque al juego.
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Menú de sesión")
            .accessibilityValue(sesionAbierta ? "Abierto" : "Cerrado")
            .accessibilityFocused(
                $focoVozEnJuego,
                equals: "borde-sesion") // r268-07.3
            Spacer()
            VStack(spacing: 10) {
                Button { rapidoAbierto.toggle(); sesionAbierta = false } label: {
                    Image(systemName: "sidebar.trailing")
                        .padding(10).background(.black.opacity(0.5), in: Circle())
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Menú rápido")
                .accessibilityValue(rapidoAbierto ? "Abierto" : "Cerrado")
                .accessibilityFocused(
                    $focoVozEnJuego,
                    equals: "borde-rapido") // r268-07.3
                // Sin «Panel en el juego» el botón no abría nada
                // y en el juego real además escondía el mando
                // táctil (activo = !panelAbierto).
                if juegoActual?.ajustes.panelCompanion == true,
                   tienda.ajustes.panelEnJuego {
                    Button { panelAbierto.toggle() } label: {
                        Image(systemName: "rectangle.on.rectangle")
                            .padding(10).background(.black.opacity(0.5), in: Circle())
                            .foregroundStyle(.white)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Pantalla compañera")
                    .accessibilityValue(panelAbierto ? "Abierto" : "Cerrado")
                    .accessibilityFocused(
                        $focoVozEnJuego,
                        equals: "borde-panel") // r268-07.3
                }
            }
        }
        .padding(.horizontal, 10)
    }

    // MARK: Menú de sesión (izquierda)

    private func menuSesion(_ tamano: CGSize) -> some View {
        // Juego una vez (r163-07.3): cabecera,
        // companion y compartir escaneaban la
        // biblioteca cada uno por render.
        let juegoActual = juego
        return HStack(spacing: 0) {
            // Desplazable: en horizontal (o Dynamic Type
            // enorme, o nombre larguísimo) el menú no
            // cabía en el alto y «Parar el juego» quedaba
            // fuera de la pantalla, sin forma de llegar.
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let juegoActual {
                    HStack(spacing: 12) {
                        CaratulaJuego(juego: juegoActual).frame(width: 54, height: 54)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(juegoActual.catalogo.nombre).font(.headline)
                                .accessibilityAddTraits(.isHeader) // r268-07.4
                            Text("\(juegoActual.textoVersion) · Jugado "
                                 + textoTiempo(juegoActual.tiempoJugadoSegundos))
                                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                        }
                    }
                }
                botonSesion("Volver al juego", "play.fill") {
                    sesionAbierta = false; pausado = false
                }
                botonSesion(pausado ? "Seguir jugando" : "Pausar el juego",
                            pausado ? "play.circle" : "pause.circle") {
                    pausado.toggle()
                }
                botonSesion("Menú rápido", "slider.horizontal.3") {
                    sesionAbierta = false; rapidoAbierto = true
                }
                // Fila companion también en previa (r67).
                botonSesion("Pantalla compañera",
                            "rectangle.on.rectangle") {
                    if juegoActual?.ajustes.panelCompanion == true,
                       tienda.ajustes.panelEnJuego {
                        sesionAbierta = false; panelAbierto = true
                    } else {
                        aviso = "El panel companion está "
                            + "apagado para este juego o en "
                            + "Ajustes › Controles."
                    }
                }
                botonSesion("Copia de la partida", "externaldrive.badge.plus") {
                    aviso = ultimaCopiaTexto
                }
                botonSesion("Asignación de botones", "gamecontroller") {
                    aviso = "La asignación botón a botón está en "
                        + "Controles de la página del juego; en el "
                        + "juego se abre desde este menú y se aplica "
                        + "al momento."
                }
                if juegoActual != nil {
                    // Bajo demanda: el registro (hasta 4 MB)
                    // no se copia en cada render del menú.
                    Button {
                        exportandoRegistro = true
                    } label: {
                        Label("Compartir registro",
                              systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity,
                                   minHeight: 44,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityFocused(
                        $focoVozEnJuego,
                        equals: "sesion-Compartir registro") // r268-07.3
                }
                Spacer()
                Button(role: .destructive) { confirmarParar = true } label: {
                    Label("Parar el juego", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity, minHeight: 44,
                               alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityFocused(
                    $focoVozEnJuego,
                    equals: "sesion-Parar el juego") // r268-07.3
                Text("En esta vista previa solo se ve el menú; al jugar, pausa y parar actúan sobre el motor real.")
                    .font(.caption2).foregroundStyle(tema.texto2) // r265-07.2
            }
            .padding(16)
            .frame(minHeight: max(0, tamano.height - 32),
                   alignment: .topLeading)
            }
            .frame(width: anchoMenuEnJuego(
                tienda.ajustes.tamanoMenu, en: tamano))
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(tema.tarjeta)
            // Tocar fuera cierra: el fondo oscurecido tapaba
            // los botones de borde que alternan los menús y
            // no dejaba pasar el toque a ninguno.
            veloMenuEnJuego
                .onTapGesture { sesionAbierta = false }
                .accessibilityHidden(true)
        }
        // Modal para VoiceOver: sin esto el foco salía a
        // los botones de borde y al mando táctil de debajo
        // del fondo oscurecido (r87).
        .accessibilityAddTraits(.isModal)
    }

    private func botonSesion(_ titulo: String, _ icono: String,
                             accion: @escaping () -> Void) -> some View {
        Button(action: accion) {
            Label(titulo, systemImage: icono)
                // Objetivo 44 pt (r91): la etiqueta
                // medía ~22 y el menú no es un Form.
                .frame(maxWidth: .infinity, minHeight: 44,
                       alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tema.texto)
        // Foco por título (r268-07.3): «Volver al
        // juego» es la entrada del menú de sesión.
        .accessibilityFocused(
            $focoVozEnJuego,
            equals: "sesion-" + titulo)
    }

    // Formateador compartido (r162-07.2),
    // como fechaPagina/fechaLegible: con
    // cerrojo y zona releída en cada uso.
    private static let cerrojoUltimaCopia = NSLock()
    private static let formatoUltimaCopia: DateFormatter = {
        let f = DateFormatter()
        f.calendar =
            Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "es_ES")
        f.dateStyle = .medium; f.timeStyle = .short
        // r196 (05-9): la zona se reasignaba bajo
        // cerrojo en cada uso; autoactualizable una
        // vez, como el formateador de Partidas (r195).
        f.timeZone = TimeZone.autoupdatingCurrent
        return f
    }()

    private var ultimaCopiaTexto: String {
        let usuario = tienda.superficie.usuarioActivo(paraJuego: juegoID)
        // La más reciente en una pasada
        // (r162-07.2): filter copiaba las
        // copias del juego (hasta 10 000) y
        // sorted las ordenaba enteras por
        // render del menú, y el DateFormatter
        // nacía en cada uno. En empate de
        // fecha manda la primera, como el
        // sorted estable de antes.
        var ultima: CopiaPartida?
        for copia in tienda.superficie.copiasPartida
        where copia.juegoID == juegoID
            && copia.usuarioID == usuario?.id {
            if ultima == nil
                || copia.fecha > ultima!.fecha {
                ultima = copia
            }
        }
        if let ultima {
            // r288 (07-1): sin fecha es el centinela
            // distantPast (r262 en Partidas); aquí el
            // formateador lo pintaba como año 1 en el
            // menú de sesión. Sin fecha, como allí.
            if ultima.fecha == .distantPast {
                return "Última copia: sin fecha. La copia "
                    + "en caliente se hace al jugar con el motor."
            }
            Self.cerrojoUltimaCopia.lock()
            let fechaTexto = Self.formatoUltimaCopia
                .string(from: ultima.fecha)
            Self.cerrojoUltimaCopia.unlock()
            return "Última copia: \(fechaTexto). La copia "
                + "en caliente se hace al jugar con el motor."
        }
        return "Sin copias todavía. La copia en caliente se hace al jugar "
            + "con el motor; importa tu partida en Partidas."
    }

    private func registro(_ juego: JuegoBiblioteca) -> String {
        let registroMotor = PuenteMotor.registro()
        return """
        Peanuts Native iOS 0.2.3-1
        Juego: \(juego.catalogo.nombre) (\(juego.catalogo.titleID))
        Estado: \(juego.textoEstado)
        Versión con perfil: \(juego.textoVersionPerfil)

        Registro del motor:
        \(registroMotor.isEmpty ? "Sin registro del motor." : registroMotor)
        """
    }

    // MARK: Menú rápido (derecha, raíl de pestañas)

    private func menuRapido(_ tamano: CGSize) -> some View {
        HStack(spacing: 0) {
            veloMenuEnJuego
                .onTapGesture { rapidoAbierto = false }
                .accessibilityHidden(true)
            MenuRapidoView(juegoID: juegoID,
                           // Cerrar el menú al abrir el
                           // panel: el panel va debajo del
                           // menú en el ZStack y «Abrir
                           // panel companion» no enseñaba
                           // nada hasta cerrar a mano
                           // (r97; en sesión ya cerraba).
                           abrirCompanion: {
                               rapidoAbierto = false
                               panelAbierto = true
                           },
                           cerrar: { rapidoAbierto = false },
                           medidor: medidorPrevia, // r207 (05-4)
                           focoVoz: $focoVozEnJuego) // r268-07.3
                .frame(width: anchoMenuEnJuego(
                    tienda.ajustes.tamanoMenu, en: tamano))
                .frame(maxHeight: .infinity)
                .background(tema.tarjeta)
        }
        .accessibilityAddTraits(.isModal)
    }

    // MARK: Panel companion deslizable

    private func panelCompanion(_ tamano: CGSize) -> some View {
        // Juego una vez (r163-07.3): fracción,
        // transparencia, velo y tiempo escaneaban
        // la biblioteca cada uno por render.
        let juegoActual = juego
        let fraccion: Double = juegoActual?.ajustes.panelTamano ?? 0.38
        let altoPanel: CGFloat = tamano.height * CGFloat(fraccion)
        // La tarjeta del panel (r104): ancho de la
        // ventana menos su padding horizontal y el
        // alto fijado abajo; es la vista de la página
        // cuyo tamaño se anuncia al runtime.
        let tamanoPanel = CGSize(width: max(tamano.width - 20, 0),
                                 height: altoPanel)
        let transparencia: Double = juegoActual?.ajustes.panelTransparencia ?? 0.92
        let fondoPanel: Color = tema.tarjeta.opacity(transparencia)
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Desplazable: con el panel bajo (0,25) o en
            // horizontal, cabecera + frame + estadísticas +
            // deslizadores no caben en el alto fijo y el
            // contenido desbordaba por arriba, con el botón
            // de cerrar fuera de la pantalla.
            ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Pantalla compañera", systemImage: "rectangle.on.rectangle")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader) // r268-07.4
                    Spacer()
                    Button { panelAbierto = false } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityLabel(
                                "Cerrar panel de pantalla compañera")
                    }
                    .accessibilityFocused(
                        $focoVozEnJuego,
                        equals: "panel-cerrar") // r268-07.3
                }
                if let frameCompanion {
                    Image(uiImage: frameCompanion)
                        .resizable().scaledToFit()
                        // Interactiva y sin etiqueta
                        // (r94): con VoiceOver era una
                        // imagen muda que además se
                        // toca; gemelo en el panel real.
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            "Pantalla compañera del juego")
                        .accessibilityHint(
                            "Tócala para pasar el toque al panel companion")
                        .aspectRatio(frameCompanion.size.width
                                     / max(frameCompanion.size.height, 1),
                                     contentMode: .fit)
                        .overlay {
                            if tienda.ajustes.filtroCRTCompanion {
                                VeloCRT(modo: juegoActual?.ajustes
                                    .filtroCRTModo
                                    ?? tienda.ajustes.filtroCRTModo)
                                    .allowsHitTesting(false)
                            }
                        }
                        // Multitáctil de verdad (r102),
                        // encima del velo: cada dedo con
                        // su id, como la segunda pantalla.
                        .overlay {
                            ToquesPanelCompanion(
                                tamanoFrame: frameCompanion.size,
                                tamanoPanel: tamanoPanel,
                                generacionSuelta:
                                    generacionSueltaPanel)
                        }
                } else if paginaEspejo {
                    Text("La página companion es un espejo "
                         + "del juego: en la segunda pantalla "
                         + "del original se ve el juego, y "
                         + "este panel no puede pintarlo.")
                        .font(.subheadline).foregroundStyle(tema.texto2) // r265-07.2
                } else {
                    Text(contenidoPanelCache ?? contenidoPanel)
                        .font(.subheadline).foregroundStyle(tema.texto2) // r265-07.2
                }
                Text(frameEsDeEsteJuego
                     ? CompanionRuntime.textoEstadoRuntime()
                     : "El companion en marcha es de otro juego.")
                    .font(.caption2).foregroundStyle(tema.texto2) // r265-07.2
                // Sin frame manda «Juegos sin companion»
                // (r72: carátula/nada se guardaban y
                // siempre salían estadísticas).
                if frameCompanion == nil && !paginaEspejo {
                    switch tienda.ajustes.juegoSinCompanion {
                    case "Carátula":
                        if let juegoActual {
                            CaratulaJuego(juego: juegoActual)
                                .frame(maxWidth: 180)
                        }
                    case "Nada":
                        EmptyView()
                    default:
                        HStack(spacing: 16) {
                            estadistica("fps", "—")
                            estadistica("Fotograma", "—")
                            estadistica("Jugado", textoTiempo(juegoActual?.tiempoJugadoSegundos ?? 0))
                            // r195 (05-4): replacingOccurrences
                            // copiaba el texto por render.
                            estadistica("Estado térmico",
                                        textoTermicoOverlay())
                        }
                    }
                }
                if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                    HStack {
                        // r192 (05-10): el porcentaje se
                        // calculaba dos veces por deslizador
                        // y render (cada wrappedValue rebusca
                        // el juego y copia sus ajustes); una
                        // vez, mismo texto.
                        // r195 (05-9): wrappedValue rebuscaba el
                        // juego y copiaba ajustes con el juego ya
                        // ligado en este render.
                        let porcentaje = Int(
                            ((juegoActual?.ajustes.panelTamano
                              ?? ajustes.wrappedValue.panelTamano)
                                * 100).rounded())
                        Text("Tamaño del panel").font(.caption)
                            .accessibilityHidden(true) // r262-07.5
                        Slider(value: ajustes.panelTamano,
                               in: 0.25...0.7, step: 0.01)
                            .accessibilityLabel("Tamaño del panel")
                            .accessibilityValue(
                                "\(porcentaje) %")
                        Text("\(porcentaje) %")
                            .font(.caption).monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                    HStack {
                        // r192 (05-10): el porcentaje se
                        // calculaba dos veces por deslizador
                        // y render (cada wrappedValue rebusca
                        // el juego y copia sus ajustes); una
                        // vez, mismo texto.
                        let porcentaje = Int(
                            ((juegoActual?.ajustes
                                .panelTransparencia
                              ?? ajustes.wrappedValue
                                .panelTransparencia)
                                * 100).rounded())
                        Text("Opacidad").font(.caption) // r284 (05-1)
                            .accessibilityHidden(true) // r262-07.5
                        Slider(value: ajustes.panelTransparencia,
                               in: 0.4...1.0, step: 0.02)
                            .accessibilityLabel("Opacidad del panel")
                            .accessibilityValue(
                                "\(porcentaje) %")
                        Text("\(porcentaje) %")
                            .font(.caption).monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                }
                Text("En Android va en la segunda pantalla; aquí es un panel "
                     + "sobre el juego. El paquete se valida entero al "
                     + "instalarlo; su módulo nativo es de Android y en "
                     + "iOS no carga, las páginas las dibuja el runtime "
                     + "del motor cuando el paquete está junto a la "
                     + "construcción.")
                    .font(.caption2).foregroundStyle(tema.texto2) // r265-07.2
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(height: altoPanel)
            .background(fondoPanel)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            // El tamaño del panel se anuncia al abrir y
            // al cambiar (r104), no al primer toque: el
            // runtime elige canvas_alt por esta forma.
            // Solo si el companion en marcha es de este
            // juego, como el frame y los toques.
            .onAppear {
                contenidoPanelCache = contenidoPanel // r191 (05-4)
                if frameEsDeEsteJuego {
                    CompanionRuntime.panel(
                        tamanoPuntos: tamanoPanel)
                }
            }
            .onChange(of: tamanoPanel) { _, nuevo in
                if frameEsDeEsteJuego {
                    CompanionRuntime.panel(tamanoPuntos: nuevo)
                }
            }
        }
    }

    /// Sin frame del runtime no se inventa contenido (nada de
    /// mapa/equipo/objetos elegidos por la app: eso lo decide el
    /// paquete): instalado según el disco y estadísticas.
    private var contenidoPanel: String {
        if let instalado = CompanionRuntime.instaladoEnDisco(
            titleID: juegoID) {
            return "Companion instalado en disco: \(instalado.texto). "
                + "Su página la dibuja el runtime al jugar; en esta "
                + "vista previa no hay frame que enseñar."
        }
        return "Sin companion instalado en disco: se enseña lo "
            + "elegido en Ajustes › Pantallas › Juegos sin "
            + "companion, como el original."
    }

    private func estadistica(_ titulo: String, _ valor: String) -> some View {
        VStack(spacing: 2) {
            Text(valor).font(.headline.monospacedDigit())
            Text(titulo).font(.caption2).foregroundStyle(tema.texto2) // r265-07.2
        }
    }
}


/// Overlay y menús sobre la ventana real del juego (DmRootVC,
/// ver VentanaJuegoView): píldora con datos del motor, menú de
/// sesión a la izquierda (pausa real y parada limpia del host),
/// menú rápido a la derecha con aplicación en vivo de lo que el
/// motor relee. El panel companion va también sobre el
/// juego real (PanelCompanionRealView), con su tamaño.
/// Un juego por proceso: parar termina el proceso con la salida
/// limpia del host, como en Android; no hay vuelta a la
/// biblioteca en el mismo proceso.
struct EnJuegoRealView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var textoSistema
    @Environment(\.scenePhase) private var faseEscena
    let juegoID: String
    @StateObject private var medidor = MedidorFotogramas()
    @State private var sesionAbierta = false
    @State private var rapidoAbierto = false
    @State private var panelAbierto = false
    /// Foco VoiceOver de menús/panel (r268-07.3),
    /// como en la vista previa.
    @AccessibilityFocusState
    private var focoVozEnJuego: String?
    /// La pausa vive en la ventana: al volver de segundo
    /// plano, los eventos de foco del front reabren la
    /// puerta gráfica y devuelven el foco al juego, y la
    /// ventana reaplica la pausa manual después de ellos
    /// en el mismo manejador (el orden entre dos onChange
    /// de vistas distintas no está garantizado).
    @Binding var pausado: Bool
    @State private var confirmarParar = false
    @State private var aviso: String?
    @State private var exportandoRegistro = false
    @State private var asignandoBotones = false
    /// «Empezar en pausa» solo al nacer la vista: si
    /// reaparecía (hoja, ventana) con el juego ya en
    /// marcha, volvía a pausar solo (r37 nombrado).
    @State private var pausaInicialDecidida = false
    /// Episodio de sala anfitriona ready ya tratado
    /// por el vigilante de anuncio (r79): anunciar
    /// una vez por sala abierta, no en cada tick
    /// —resucitaría un anuncio cerrado a mano— y
    /// parar el propio al cerrarse la sala.
    @State private var anuncioReadyTratado = false
    @State private var anuncioReadyPropio = false
    @State private var anuncioReadyGen = 0

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    private var juego: JuegoBiblioteca? {
        tienda.juego(id: juegoID) // r192 (05-3): indice cacheado, sin reescanear 10.000 por render
    }
    /// Panel companion de la partida en curso: manda
    /// el PN_COMPANION efectivo del arranque (r80),
    /// no «Mostrar el companion» de la página —un
    /// manual «off» lo apagaba en el motor y el
    /// botón abría un panel sin paquete, y un
    /// manual con otro valor lo cargaba sin botón—.
    private var panelPermitido: Bool {
        tienda.ajustes.panelEnJuego
            && ArranqueJuego.companionEnArranque != "off"
    }

    // Solo una línea manual de DM_OVERLAY tiene prioridad sobre
    // lo que el jugador acaba de elegir en el menú.
    private var presetOverlay: String {
        let elegido = tienda.ajustes.overlay
        guard let manual = ArranqueJuego.overlayManual else { return elegido }
        if !manual { return "Apagado" }
        return elegido == "Apagado" ? "Completo" : elegido
    }

    /// r251 (01-1): quién lee el medidor. Con el overlay
    /// apagado y sin menús ni panel, nadie lo pintaba, pero su
    /// CADisplayLink seguía tickeando a la tasa de la pantalla
    /// (120 Hz en ProMotion) toda la partida y publicando 4
    /// veces/s, invalidando el cuerpo entero de esta vista en
    /// cada publicación: despertares y repintados sin lector,
    /// batería y calor por nada. Solo corre con consumidor;
    /// al abrir un menú arranca y la primera cifra llega en
    /// el primer cuarto de segundo, como al volver de fondo.
    private var medidorNecesario: Bool {
        presetOverlay != "Apagado" || sesionAbierta
            || rapidoAbierto || (panelAbierto && panelPermitido)
    }

    var body: some View {
        // Juego ligado una vez (r163-07.1): la
        // píldora, el mando y la hoja de registro
        // escaneaban la biblioteca (hasta 10 000)
        // cada uno, y el medidor repinta 4/s.
        let juegoActual = juego
        // r195 (05-1): insets recorria las escenas en cada
        // acceso (cuatro en este cuerpo, con el medidor
        // repintando 4/s); una vez, mismos margenes.
        let segura = AreaSeguraVentana.insets
        return GeometryReader { geo in
            ZStack {
                // Píldora: no captura toques, el juego los recibe.
                VStack {
                    HStack {
                        if presetOverlay != "Apagado" {
                            PildoraOverlay(
                                preset: presetOverlay,
                                mostrarFps: tienda.ajustes.mostrarFps,
                                fps: medidor.fps,
                                frametimeMs: medidor.frametimeMs,
                                bajo1: medidor.bajo1,
                                objetivoMs: medidor.objetivoMs,
                                intervalos: medidor.intervalos,
                                generacionFotogramas: juegoActual?.ajustes
                                    .generacionFotogramasEleccion
                                    ?? tienda.ajustes
                                        .generacionFotogramasGlobal,
                                lineasPersonalizadas: tienda
                                    .ajustes
                                    .lineasOverlayPersonalizadas)
                        }
                        Spacer()
                    }
                    Spacer()
                }
                .padding(12)
                .padding(.top, segura.top)
                .padding(.leading, segura.leading)
                // La disposición táctil guardada, real sobre el
                // juego: botones que inyectan en el motor y toques
                // fuera de los controles a la pantalla táctil del
                // juego (ControlesTactiles.swift). Con un menú, el
                // panel o la pausa abiertos se esconde y suelta.
                if let juegoActual,
                   juegoActual.ajustes.controlesTactiles {
                    MandoTactilEnJuegoView(
                        disposicion: tienda.superficie
                            .disposicion(paraJuego: juegoID),
                        opacidadJuego: juegoActual.ajustes.opacidadControles,
                        vibracionApp: tienda.ajustes.vibracionApp,
                        activo: !sesionAbierta && !rapidoAbierto
                            && !panelAbierto && !pausado,
                        abrirSesion: { sesionAbierta = true })
                }
                botonesBorde
                    .padding(.leading, max(0, segura.leading - 10))
                    .padding(.trailing, max(0, segura.trailing - 10))
                if panelAbierto && panelPermitido {
                    PanelCompanionRealView(
                        juegoID: juegoID,
                        cerrar: { panelAbierto = false },
                        medidor: medidor,
                        focoVoz: $focoVozEnJuego) // r268-07.3
                }
                if sesionAbierta {
                    menuSesion(geo.size)
                        .dynamicTypeSize(textoMenuEnJuego(
                            tienda.ajustes.textoMenu,
                            sistema: textoSistema))
                }
                if rapidoAbierto {
                    menuRapido(geo.size)
                        .dynamicTypeSize(textoMenuEnJuego(
                            tienda.ajustes.textoMenu,
                            sistema: textoSistema))
                }
                if pausado && !sesionAbierta && !rapidoAbierto {
                    Button { alternarPausa() } label: {
                        Label("Pausa — toca para seguir",
                              systemImage: "pause.circle.fill")
                            .font(.headline).foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.55),
                                        in: Capsule())
                    }
                }
            }
        }
        // Foco de menús/panel (r268-07.3): al abrir
        // entra a su primer control y al cerrar
        // vuelve a su botón de borde, salvo que el
        // cierre sea para abrir el otro menú/panel
        // (ese onChange pone su entrada). El menú
        // de sesión y el rápido son modales: con
        // VoiceOver el foco no puede estar fuera.
        .onChange(of: sesionAbierta) { _, abierta in
            if abierta {
                focoVozEnJuego = "sesion-Volver al juego"
            } else if !rapidoAbierto, !panelAbierto {
                focoVozEnJuego = "borde-sesion"
            }
        }
        .onChange(of: rapidoAbierto) { _, abierto in
            if abierto {
                focoVozEnJuego = "rapido-cerrar"
            } else if !panelAbierto, !sesionAbierta {
                focoVozEnJuego = "borde-rapido"
            }
        }
        .onChange(of: panelAbierto) { _, abierto in
            if abierto {
                focoVozEnJuego = "panel-cerrar"
            } else if !sesionAbierta, !rapidoAbierto {
                focoVozEnJuego = "borde-panel"
            }
        }
        .onAppear {
            if medidorNecesario {   // r251 (01-1)
                medidor.arrancar(
                    escenaActiva: faseEscena == .active)
            }
            // La disposición guardada gobierna el mando en
            // pantalla de este proceso, también con «Mando en
            // pantalla» apagado (sin dibujo y todo toque a la
            // pantalla táctil del juego): el pad fijo del front
            // y su engranaje se esconden y no duplican botones.
            PuenteTactil.gobernar()
            if !pausaInicialDecidida {
                pausaInicialDecidida = true
                if tienda.ajustes.empezarPausado && !pausado {
                    alternarPausa()
                }
            }
        }
        .onDisappear { medidor.parar() }
        .onChange(of: faseEscena) { _, nueva in
            // El display link no corre en fondo ni el
            // hueco cuenta como fotograma (ver arrancar).
            if nueva == .active && medidorNecesario {
                medidor.arrancar(escenaActiva: true)
            } else {
                medidor.parar()
            }
        }
        .onChange(of: medidorNecesario) { _, necesario in
            // r251 (01-1): overlay apagado/encendido en vivo y
            // menús/panel que abren y cierran.
            if necesario && faseEscena == .active {
                medidor.arrancar(escenaActiva: true)
            } else if !necesario {
                medidor.parar()
            }
        }
        .task { await vigilarSalaReady() }
        // Batería del companion siempre en juego real (r102,
        // 01-3): antes solo la empujaba la píldora cuando el
        // preset la mostraba, y @device.* leía «sin batería»
        // con el overlay apagado. Como Bridge.battery en
        // Android: nivel/carga cada 30 s (la lectura caduca
        // a los 60 s en peanuts_services.c), sin depender
        // del preset. La píldora sigue empujando la misma
        // lectura cuando se muestra; es idempotente.
        .task {
            MonitorBateria.encender()
            while !Task.isCancelled {
                let nivel = UIDevice.current.batteryLevel
                // r195 (05-8): batteryState dos veces por lectura.
                let estadoBateria = UIDevice.current.batteryState
                pn_host_battery_set(
                    nivel >= 0
                        ? Int32((nivel * 100).rounded()) : -1,
                    (estadoBateria == .charging
                     || estadoBateria == .full)
                        ? 1 : 0)
                do {
                    // r251 (01-4): tolerancia como la píldora.
                    try await Task.sleep(
                        for: .seconds(30), tolerance: .seconds(5))
                } catch { break }
            }
            MonitorBateria.apagar()
        }
        .sheet(isPresented: $exportandoRegistro) {
            NavigationStack {
                Form {
                    if let juegoActual {
                        ShareLink(item: registro(juegoActual)) {
                            Label("Compartir registro",
                                  systemImage: "square.and.arrow.up")
                        }
                        Text("Incluye el registro del motor. Las rutas de tu "
                             + "iPhone y tu ID de jugador van ocultos; "
                             + "compártelo solo con quien quieras que "
                             + "lo vea.")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                    }
                }.temaFormulario()
                .navigationTitle("Compartir registro")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") {
                            exportandoRegistro = false
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $asignandoBotones) {
            NavigationStack {
                Form {
                    if let ajustes = tienda.ajustesDeJuego(
                        id: juegoID) {
                        // r203 (05-2): wrappedValue
                        // rebuscaba el juego y copiaba
                        // sus ajustes dos veces para la
                        // linea manual; una vez.
                        let ajustesJuego = ajustes.wrappedValue
                        AsignacionBotonesJuegoView(
                            asignacion: ajustes.asignacionBotones,
                            // Solo si el fijado sale de
                            // verdad (r253-07.4): uno
                            // vacío o con controles ya
                            // no va al env y el aviso
                            // decía que ganaba sobre la
                            // asignación sin correr.
                            lineaManual:
                                [ajustesJuego
                                    .interruptores["DM_PAD_MAP"],
                                 tienda.ajustes
                                    .interruptoresGlobales[
                                        "DM_PAD_MAP"]]
                                    .compactMap { $0 }
                                    .contains {
                                        CatalogoInterruptores
                                            .valorQueSale(
                                                clave:
                                                    "DM_PAD_MAP",
                                                valor: $0)
                                            != nil
                                    }
                                || ajustesJuego
                                    .entornoExtra
                                    .contains("DM_PAD_MAP="))
                    }
                }.temaFormulario()
                .navigationTitle("Asignación de botones")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") {
                            asignandoBotones = false
                        }
                    }
                }
            }
        }
        .onChange(of: tienda.ajustes.panelEnJuego) { _, encendido in
            if !encendido { panelAbierto = false }
        }
        .alert("En el juego", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .confirmationDialog(
            "¿Parar el juego? Se pierde lo no guardado y la app se cierra: un juego por proceso, como en el original.",
            isPresented: $confirmarParar, titleVisibility: .visible) {
            Button("Seguir jugando", role: .cancel) {}
            Button("Parar", role: .destructive) {
                // Salida limpia del host; no vuelve si hay juego.
                let resultado = PuenteMotor.parar()
                aviso = resultado.mensaje.isEmpty
                    ? (resultado.esCorrecto
                       ? "El juego se ha parado."
                       : "No se pudo parar el juego. Sigue en "
                         + "marcha: guarda dentro del juego y "
                         + "cierra la app.")
                    : resultado.mensaje
            }
        }
    }

    /// Anuncio de la sala ready (r79): el arranque
    /// normal de un juego ofrecido va DM_COOP=auto
    /// y la sala se abre dentro del juego sin pasar
    /// por Peanuts Local; sin este vigilante nadie
    /// la anunciaba y no salía en la lista de los
    /// demás. Cada 2 s, como el refresco del
    /// anuncio: sala anfitriona en curso y sin
    /// cancelación manual se anuncia una vez por
    /// episodio (el refresco de RedLocalBonjour
    /// mantiene cuenta/puerto/build/huella y
    /// reintenta si el anuncio cae); al cerrarse,
    /// se para el anuncio propio. Una sala
    /// preparada (salaPreparada) no se para aquí:
    /// su anuncio es para el próximo arranque.
    /// Con DM_COOP manual no-«auto» no hay anuncio
    /// y se para el que quedara del armado, salvo
    /// sala preparada ajena que el ready no consume.
    // r205 (05-2): async a secas corria fuera del
    // principal tocando Tienda (@MainActor), los
    // @State del anuncio y AnuncioSalaLocal.anunciar
    // (@MainActor) sin await: carrera con la vista.
    @MainActor
    private func vigilarSalaReady() async {
        // r255 (01-3): al reaparecer la vista arranca otro
        // vigilante mientras el cancelado aun duerme; su
        // limpieza al despertar paraba el anuncio vigente y
        // rearmaba las marcas (hueco de hasta 2 s). Cada
        // vigilante anota su generacion y solo limpia el
        // ultimo; si la vista no vuelve, el suyo sigue siendo
        // el ultimo y limpia como r252 (01-4).
        anuncioReadyGen += 1
        let miGen = anuncioReadyGen
        while !Task.isCancelled {
            let sala = LocalRed.salaDelMotor()
            let anfitriona = sala?.rol == "host"
                && sala?.fase != "closed"
                && sala?.fase != "left"
            let manualAuto = ArranqueJuego.coopManual?
                .hasPrefix("auto") == true
            // r195 (05-7): juego se buscaba dos veces y
            // coopManualCancelaLocal se juzgaba tres por
            // vuelta de 2 s; una vez, mismo anuncio.
            let cancela = ArranqueJuego.coopManualCancelaLocal
            let juegoActual = anfitriona ? juego : nil
            // r194 (05-4): ofreceLocal (stat del pack) se
            // juzgaba cada 2 s aunque no hubiera sala
            // anfitriona, cancelara el manual o ya
            // bastara el auto; solo si puede mandar.
            let ofrecido = anfitriona && !manualAuto
                && !cancela
                ? (juegoActual.map {
                    LocalRed.ofreceLocal(
                        juegoID: juegoID,
                        localPlay: $0.catalogo.localPlay)
                } ?? false) : false
            if anfitriona, let sala, let juego = juegoActual,
               !cancela,
               ofrecido || manualAuto {
                if !anuncioReadyTratado {
                    anuncioReadyTratado = true
                    anuncioReadyPropio =
                        AnuncioSalaLocal.anunciar(
                            tienda: tienda, juego: juego,
                            sala: sala)
                }
            } else {
                if anuncioReadyPropio,
                   tienda.superficie.local.salaPreparada,
                   LocalRed.hayAnfitrionArmado(
                       excluyendo: juegoID),
                   let preparada = tienda.biblioteca
                       .first(where: {
                           $0.id != juegoID
                               && LocalRed
                                   .anfitrionArmado(
                                       titleID: $0.id)
                       }) {
                    // La sala preparada de otro juego
                    // seguía armada y el anuncio era
                    // el ready de este: al cerrarse,
                    // el refresco lo paraba y limpiaba
                    // salaPreparada por no casar el
                    // TXT con su armado (r80). Se
                    // reanuncia la preparada, que es
                    // la que queda.
                    _ = AnuncioSalaLocal.anunciar(
                        tienda: tienda, juego: preparada,
                        sala: nil)
                } else if anuncioReadyPropio || cancela,
                   !tienda.superficie.local
                        .salaPreparada {
                    RedLocalBonjour.compartida
                        .pararAnuncio()
                }
                // r194 (05-3): los dos @State se reescribian
                // cada 2 s sin cambio, repintando el juego.
                if anuncioReadyTratado {
                    anuncioReadyTratado = false
                }
                if anuncioReadyPropio {
                    anuncioReadyPropio = false
                }
            }
            // r262 (01-1): con DM_COOP manual que cancela
            // lo local (fijo del arranque, coopManual no
            // cambia en partida) la primera pasada ya
            // paró el anuncio propio o reanunció la sala
            // preparada ajena, y ninguna pasada posterior
            // puede anunciar: el bucle seguía despertando
            // cada 2 s toda la partida, parseando la sala
            // del motor y llamando pararAnuncio() en cada
            // vuelta si no había sala preparada. Salir;
            // la limpieza de abajo deja las marcas como
            // al cancelar la tarea.
            if cancela { break }
            // r256 (01-4): sin tolerancia, el vigilante
            // despertaba el proceso cada 2 s exactos sin
            // poder coalescer con otro trabajo, toda la
            // partida aunque no haya sala; medio segundo
            // de margen no cambia el anuncio (su refresco
            // es de 2 s) ni deja una sala cerrada anunciada
            // más que ese margen.
            try? await Task.sleep(
                for: .seconds(2), tolerance: .milliseconds(500))
        }
        // r252 (01-4): la tarea cancelada al desaparecer la
        // vista dejaba su anuncio Bonjour puesto sin vigilante
        // que lo parara al cerrarse la sala. Parar el propio
        // (si no es el de una sala preparada de otro juego,
        // que sigue armada) y rearmar las marcas: si la vista
        // reaparece con la sala anfitriona viva, se reanuncia.
        if miGen == anuncioReadyGen {
            if anuncioReadyPropio,
               !tienda.superficie.local.salaPreparada {
                RedLocalBonjour.compartida.pararAnuncio()
            }
            anuncioReadyTratado = false
            anuncioReadyPropio = false
        }
    }

    private func alternarPausa() {
        if pausado {
            PuenteMotor.reanudar()
            TiempoJugado.compartido.reanudar()
        } else {
            PuenteMotor.pausar()
            // El tiempo en pausa no cuenta como jugado.
            TiempoJugado.compartido.pausar()
        }
        pausado.toggle()
    }

    private var botonesBorde: some View {
        HStack {
            Button { sesionAbierta.toggle(); rapidoAbierto = false } label: {
                Image(systemName: "sidebar.leading")
                    .padding(10).background(.black.opacity(0.5), in: Circle())
                    .foregroundStyle(.white)
                    // Objetivo táctil 44 pt (r86): el círculo
                    // visual no crece; sin el marco, fallar el
                    // botón mandaba el toque al juego.
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Menú de sesión")
            .accessibilityValue(sesionAbierta ? "Abierto" : "Cerrado")
            .accessibilityFocused(
                $focoVozEnJuego,
                equals: "borde-sesion") // r268-07.3
            Spacer()
            VStack(spacing: 10) {
                Button { rapidoAbierto.toggle(); sesionAbierta = false } label: {
                    Image(systemName: "sidebar.trailing")
                        .padding(10).background(.black.opacity(0.5), in: Circle())
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Menú rápido")
                .accessibilityValue(rapidoAbierto ? "Abierto" : "Cerrado")
                .accessibilityFocused(
                    $focoVozEnJuego,
                    equals: "borde-rapido") // r268-07.3
                // Sin «Panel en el juego» el botón no abría nada
                // y en el juego real además escondía el mando
                // táctil (activo = !panelAbierto).
                if panelPermitido {
                    Button { panelAbierto.toggle() } label: {
                        Image(systemName: "rectangle.on.rectangle")
                            .padding(10).background(.black.opacity(0.5), in: Circle())
                            .foregroundStyle(.white)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Pantalla compañera")
                    .accessibilityValue(panelAbierto ? "Abierto" : "Cerrado")
                    .accessibilityFocused(
                        $focoVozEnJuego,
                        equals: "borde-panel") // r268-07.3
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private func menuSesion(_ tamano: CGSize) -> some View {
        // Juego una vez (r163-07.1), como en la previa.
        let juegoActual = juego
        let seguraMenu = AreaSeguraVentana.insets // r195 (05-1)
        return HStack(spacing: 0) {
            // Desplazable: en horizontal (o Dynamic Type
            // enorme, o nombre larguísimo) el menú no
            // cabía en el alto y «Parar el juego» quedaba
            // fuera de la pantalla, sin forma de llegar.
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let juegoActual {
                    HStack(spacing: 12) {
                        CaratulaJuego(juego: juegoActual)
                            .frame(width: 54, height: 54)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(juegoActual.catalogo.nombre).font(.headline)
                                .accessibilityAddTraits(.isHeader) // r268-07.4
                            Text("\(juegoActual.textoVersion) · \(ArranqueJuego.estadoTexto)")
                                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                            Text(medidor.fps.map {
                                "\(Int($0.rounded())) fps" } ?? "— fps")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(tema.texto2) // r265-07.2
                        }
                    }
                }
                botonSesion("Volver al juego", "play.fill") {
                    sesionAbierta = false
                    if pausado { alternarPausa() }
                }
                botonSesion(pausado ? "Seguir jugando" : "Pausar el juego",
                            pausado ? "play.circle" : "pause.circle") {
                    alternarPausa()
                }
                botonSesion("Menú rápido", "slider.horizontal.3") {
                    sesionAbierta = false; rapidoAbierto = true
                }
                // Filas del menú de sesión del original
                // que la previa sí enseñaba y el real no:
                // companion, copia y mandos (r66).
                botonSesion("Pantalla compañera",
                            "rectangle.on.rectangle") {
                    if panelPermitido {
                        sesionAbierta = false
                        panelAbierto = true
                    } else {
                        aviso = "El panel companion está "
                            + "apagado para este juego o en "
                            + "Ajustes › Controles."
                    }
                }
                botonSesion("Copia de la partida",
                            "externaldrive.badge.plus") {
                    aviso = "La copia en caliente se hace "
                        + "desde Partidas en la página del "
                        + "juego; con el juego en marcha no "
                        + "se copia su partida."
                }
                botonSesion("Asignación de botones",
                            "gamecontroller") {
                    sesionAbierta = false
                    asignandoBotones = true
                }
                if juegoActual != nil {
                    Button {
                        exportandoRegistro = true
                    } label: {
                        Label("Compartir registro",
                              systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity,
                                   minHeight: 44,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityFocused(
                        $focoVozEnJuego,
                        equals: "sesion-Compartir registro") // r268-07.3
                }
                Spacer()
                Button(role: .destructive) { confirmarParar = true } label: {
                    Label("Parar el juego", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity, minHeight: 44,
                               alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityFocused(
                    $focoVozEnJuego,
                    equals: "sesion-Parar el juego") // r268-07.3
                Text("Pausa real: foco fuera, audio/gráficos suspendidos, reloj e hilos del juego parados, como el panel del original. Parar es la salida limpia del motor y cierra la app.")
                    .font(.caption2).foregroundStyle(tema.texto2) // r265-07.2
            }
            .padding(16)
            .padding(.leading, seguraMenu.leading)
            .padding(.top, seguraMenu.top)
            .padding(.bottom, seguraMenu.bottom)
            .frame(minHeight: max(0, tamano.height - 32),
                   alignment: .topLeading)
            }
            .frame(width: anchoMenuEnJuego(
                tienda.ajustes.tamanoMenu, en: tamano))
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(tema.tarjeta)
            // Tocar fuera cierra: el fondo oscurecido tapaba
            // los botones de borde que alternan los menús y
            // no dejaba pasar el toque a ninguno.
            veloMenuEnJuego
                .onTapGesture { sesionAbierta = false }
                .accessibilityHidden(true)
        }
        // Modal para VoiceOver: sin esto el foco salía a
        // los botones de borde y al mando táctil de debajo
        // del fondo oscurecido (r87).
        .accessibilityAddTraits(.isModal)
    }

    private func botonSesion(_ titulo: String, _ icono: String,
                             accion: @escaping () -> Void) -> some View {
        Button(action: accion) {
            Label(titulo, systemImage: icono)
                // Objetivo 44 pt (r91): la etiqueta
                // medía ~22 y el menú no es un Form.
                .frame(maxWidth: .infinity, minHeight: 44,
                       alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tema.texto)
        // Foco por título (r268-07.3): «Volver al
        // juego» es la entrada del menú de sesión.
        .accessibilityFocused(
            $focoVozEnJuego,
            equals: "sesion-" + titulo)
    }

    private func registro(_ juego: JuegoBiblioteca) -> String {
        let registroMotor = PuenteMotor.registro()
        return """
        Peanuts Native iOS 0.2.3-1
        Juego: \(juego.catalogo.nombre) (\(juego.catalogo.titleID))
        Estado: \(ArranqueJuego.estadoTexto)

        Registro del motor:
        \(registroMotor.isEmpty ? "Sin registro del motor." : registroMotor)
        """
    }

    private func menuRapido(_ tamano: CGSize) -> some View {
        let seguraMenu = AreaSeguraVentana.insets // r195 (05-1)
        return HStack(spacing: 0) {
            veloMenuEnJuego
                .onTapGesture { rapidoAbierto = false }
                .accessibilityHidden(true)
            MenuRapidoView(juegoID: juegoID,
                           // Como en la previa (r97): sin
                           // cerrar el menú, el panel se
                           // abría debajo de él y el botón
                           // parecía muerto.
                           abrirCompanion: {
                               rapidoAbierto = false
                               panelAbierto = true
                           },
                           enMarcha: true,
                           cerrar: { rapidoAbierto = false },
                           medidor: medidor,
                           focoVoz: $focoVozEnJuego) // r268-07.3
                .padding(.trailing, seguraMenu.trailing)
                .padding(.top, seguraMenu.top)
                .padding(.bottom, seguraMenu.bottom)
                .frame(width: anchoMenuEnJuego(
                    tienda.ajustes.tamanoMenu, en: tamano))
                .frame(maxHeight: .infinity)
                .background(tema.tarjeta)
        }
        .accessibilityAddTraits(.isModal)
    }
}


/// Panel companion sobre el juego en marcha: frame del runtime con
/// toque en píxeles del panel; sin paquete cargado, el estado exacto
/// y las estadísticas, como el original sin companion.
struct PanelCompanionRealView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.scenePhase) private var faseEscena
    let juegoID: String
    var cerrar: () -> Void
    /// El medidor del overlay: sin frame, las
    /// estadísticas en vivo son las reales (r72; el
    /// panel real no enseñaba ninguna).
    // r207 (05-4): sin valor por defecto; lo pasa
    // siempre el dueño (overlay o previa).
    @ObservedObject var medidor: MedidorFotogramas
    /// Foco VoiceOver del dueño (r268-07.3), como
    /// el menú rápido.
    var focoVoz: Binding<String?> = .constant(nil)
    @State private var frame: UIImage?
    /// Página espejo del juego (r103), como en la
    /// previa: se dice en español en vez de dejar la
    /// página anterior pintada y tocable.
    @State private var paginaEspejo = false
    @State private var sinFrame = 0
    @State private var generacionSuelta = 0
    /// Tamaño medido de la tarjeta del panel (r104),
    /// para anunciarlo al runtime y mandar los toques
    /// en sus píxeles; el alto real depende del
    /// contenido entre el mínimo y el tope de abajo.
    @State private var tamanoPanel: CGSize = .zero

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    private var juego: JuegoBiblioteca? {
        tienda.juego(id: juegoID) // r192 (05-3): indice cacheado, sin reescanear 10.000 por render
    }
    /// Como en la previa (r103): el frame del host es un
    /// global sin dueño; si la vista se reutiliza para
    /// otro juego, el panel real pintaba, tocaba y
    /// consumía el háptico del companion anterior
    /// (r105, 05-1). Sin runtime no hay frame ajeno.
    private var frameEsDeEsteJuego: Bool {
        guard let titulo = CompanionRuntime.tituloRuntime()
        else { return true }
        return UInt64(juegoID, radix: 16) == titulo
    }

    var body: some View {
        // El alto real de esta ventana, no UIScreen: en
        // LiveContainer la ventana puede no ser la
        // pantalla entera y el panel se dimensionaba
        // contra otra altura (r36/r37 nombrado).
        // Juego ligado una vez (r163-07.2): velo,
        // carátula, tiempo, alto y fondo escaneaban
        // la biblioteca (hasta 10 000) cada uno en
        // cada render del panel.
        let juegoActual = juego
        let seguraPanel = AreaSeguraVentana.insets // r195 (05-1)
        return GeometryReader { ventana in
        // r203 (05-3): ventana.size.height se pedia
        // para el tope del frame y los altos minimo
        // y maximo del panel en cada render; una vez.
        let altoVentana = ventana.size.height
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Desplazable, como la vista previa: en
            // horizontal o Dynamic Type enorme cabecera +
            // frame + estado pasaban del alto del panel y
            // el botón de cerrar salía por arriba.
            ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Pantalla compañera", systemImage: "rectangle.on.rectangle")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader) // r268-07.4
                    Spacer()
                    Button { cerrar() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityLabel(
                                "Cerrar panel de pantalla compañera")
                    }
                    .accessibilityFocused(
                        focoVoz,
                        equals: "panel-cerrar") // r268-07.3
                }
                if let frame {
                    Image(uiImage: frame).resizable().scaledToFit()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            "Pantalla compañera del juego")
                        .accessibilityHint(
                            "Tócala para pasar el toque al panel companion")
                        .aspectRatio(frame.size.width
                                     / max(frame.size.height, 1),
                                     contentMode: .fit)
                    // Tope de alto: el frame manda en el
                    // ancho, así que en horizontal su alto
                    // (ancho/aspecto) pasaba de la pantalla
                    // y el panel tapaba los botones de borde
                    // con su botón de cerrar fuera por
                    // arriba: no había forma de cerrarlo.
                    // Con el tope encoge entero, aspecto y
                    // toque incluidos.
                    .frame(maxHeight: max(
                        80, altoVentana // r203 (05-3)
                            * 0.92 - 110))
                    .overlay {
                        if tienda.ajustes.filtroCRTCompanion {
                            VeloCRT(modo: juegoActual?.ajustes
                                .filtroCRTModo
                                ?? tienda.ajustes.filtroCRTModo)
                                .allowsHitTesting(false)
                        }
                    }
                    // Multitáctil de verdad (r102), encima
                    // del velo: cada dedo con su id.
                    .overlay {
                        ToquesPanelCompanion(
                            tamanoFrame: frame.size,
                            tamanoPanel: tamanoPanel,
                            generacionSuelta: generacionSuelta)
                    }
                } else if paginaEspejo {
                    Text("La página companion es un espejo "
                         + "del juego: en la segunda pantalla "
                         + "del original se ve el juego, y "
                         + "este panel no puede pintarlo.")
                        .font(.subheadline)
                        .foregroundStyle(tema.texto2) // r265-07.2
                } else {
                    // «Juegos sin companion» manda (r72).
                    switch tienda.ajustes.juegoSinCompanion {
                    case "Carátula":
                        if let juegoActual {
                            CaratulaJuego(juego: juegoActual)
                                .frame(maxWidth: 180)
                        }
                    case "Nada":
                        EmptyView()
                    default:
                        HStack(spacing: 16) {
                            Text(medidor.fps.map {
                                "\(Int($0.rounded())) fps"
                            } ?? "— fps")
                            Text(medidor.frametimeMs.map {
                                formatoJava($0, 1) + " ms"
                            } ?? "— ms")
                            Text(textoTiempo(
                                juegoActual?.tiempoJugadoSegundos
                                    ?? 0))
                            Text(textoTermicoOverlay())
                        }
                        .font(.subheadline.monospacedDigit())
                    }
                }
                Text(CompanionRuntime.textoEstadoRuntime())
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                // Tamaño/transparencia también en real,
                // como en la previa (r67).
                if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                    HStack {
                        // r192 (05-10): el porcentaje se
                        // calculaba dos veces por deslizador
                        // y render (cada wrappedValue rebusca
                        // el juego y copia sus ajustes); una
                        // vez, mismo texto.
                        // r195 (05-9): wrappedValue rebuscaba el
                        // juego y copiaba ajustes con el juego ya
                        // ligado en este render.
                        let porcentaje = Int(
                            ((juegoActual?.ajustes.panelTamano
                              ?? ajustes.wrappedValue.panelTamano)
                                * 100).rounded())
                        Text("Tamaño del panel").font(.caption)
                            .accessibilityHidden(true) // r262-07.5
                        Slider(value: ajustes.panelTamano,
                               in: 0.25...0.7, step: 0.01)
                            .accessibilityLabel("Tamaño del panel")
                            .accessibilityValue(
                                "\(porcentaje) %")
                        Text("\(porcentaje) %")
                            .font(.caption).monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                    HStack {
                        // r192 (05-10): el porcentaje se
                        // calculaba dos veces por deslizador
                        // y render (cada wrappedValue rebusca
                        // el juego y copia sus ajustes); una
                        // vez, mismo texto.
                        let porcentaje = Int(
                            ((juegoActual?.ajustes
                                .panelTransparencia
                              ?? ajustes.wrappedValue
                                .panelTransparencia)
                                * 100).rounded())
                        Text("Opacidad").font(.caption) // r284 (05-1)
                            .accessibilityHidden(true) // r262-07.5
                        Slider(value: ajustes.panelTransparencia,
                               in: 0.4...1.0, step: 0.02)
                            .accessibilityLabel("Opacidad del panel")
                            .accessibilityValue(
                                "\(porcentaje) %")
                        Text("\(porcentaje) %")
                            .font(.caption).monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                }
            }
            .padding(16)
            }
            // El tamaño del panel de este juego manda también
            // sobre el juego real, no solo en la vista previa.
            .frame(maxWidth: .infinity,
                   minHeight: altoVentana // r203 (05-3)
                       * CGFloat(juegoActual?.ajustes.panelTamano ?? 0.38),
                   maxHeight: altoVentana * 0.92,
                   alignment: .topLeading)
            .background(tema.tarjeta.opacity(
                juegoActual?.ajustes.panelTransparencia ?? 0.92))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            // Medir la tarjeta tal como queda (r104) y
            // anunciar su tamaño al runtime: por su
            // forma elige canvas/canvas_alt, y los
            // toques van en sus píxeles.
            .background {
                GeometryReader { tarjeta in
                    Color.clear
                        .onAppear { tamanoPanel = tarjeta.size }
                        .onChange(of: tarjeta.size) { _, nuevo in
                            tamanoPanel = nuevo
                        }
                }
            }
            .onChange(of: tamanoPanel) { _, nuevo in
                if frameEsDeEsteJuego {
                    CompanionRuntime.panel(tamanoPuntos: nuevo)
                }
            }
            .padding(.leading, 10 + seguraPanel.leading)
            .padding(.trailing, 10 + seguraPanel.trailing)
            .padding(.bottom, 10 + seguraPanel.bottom)
        }
        }
        .task {
            if frameEsDeEsteJuego {
                _ = CompanionRuntime.hapticoPendiente()
                CompanionRuntime.presente(
                    faseEscena == .active)
                // Reentrega del último frame al abrir
                // (r102), como en la previa.
                CompanionRuntime.reentregarFrame()
            }
            while !Task.isCancelled {
                // r257 (01-3): plazo desde el inicio de la
                // vuelta, no dormir el periodo tras el trabajo:
                // el sondeo era trabajo+33 ms y las cuentas de
                // rancio (15/60 sondeos = ~0,5/2 s) se estiraban.
                let vuelta = ContinuousClock.now
                guard UIApplication.shared.applicationState == .active
                else {
                    // r193 (05-1): sin reescribir @State
                    // cada segundo en fondo si ya estaba.
                    // r194 (05-2): idem en el panel real.
                    if frame != nil {
                        frame = nil
                        generacionSuelta += 1
                    }
                    if sinFrame != 0 { sinFrame = 0 }
                    try? await Task.sleep(until: vuelta.advanced(by: .seconds(1)), tolerance: .milliseconds(100), clock: .continuous) // r262 (01-4)
                    continue
                }
                // r193 (05-7): frameEsDeEsteJuego se juzgaba
                // dos veces por sondeo de 33 ms (fn del host
                // y parseo hex del title ID); una por vuelta,
                // mismo veredicto para rama y haptico.
                let esEsteJuego = frameEsDeEsteJuego
                if !esEsteJuego {
                    // Frame de otro juego (r105, 05-1):
                    // ni pintarlo ni tocarlo ni consumir
                    // su háptico; se espera al propio.
                    if frame != nil {
                        frame = nil
                        generacionSuelta += 1
                    }
                    // r193 (05-1): cada 33 ms se reescribian
                    // dos @State aunque no cambiaran.
                    if paginaEspejo { paginaEspejo = false }
                    if sinFrame != 0 { sinFrame = 0 }
                } else if let nuevo = CompanionRuntime.frame() {
                    frame = nuevo
                    if paginaEspejo { paginaEspejo = false }
                    if sinFrame != 0 { sinFrame = 0 }
                } else {
                    // r191 (05-6): gemelo de la previa, estado
                    // una vez por sondeo sin frame.
                    let estado = CompanionRuntime.estadoRuntime()
                    if estado == 1
                        && !CompanionRuntime.hayFrameEnHost() {
                    // r103: espejo o runtime destruido;
                    // el host vació el frame (clear_ui) y
                    // la página anterior se retira.
                    if frame != nil {
                        frame = nil
                        generacionSuelta += 1
                        paginaEspejo = true
                        sinFrame = 0
                    } else {
                        // r104: abrir ya en espejo también
                        // se dice, como en la previa: tras
                        // la reentrega, ~0,5 s de sondeos
                        // con estado 1 y sin frame en el
                        // host ya no es «todavía carga».
                        if sinFrame <= 15 { // r194 (05-1)
                            sinFrame += 1
                            if sinFrame > 15 {
                                paginaEspejo = true
                            }
                        }
                    }
                    } else if estado != 1 {
                    if paginaEspejo { paginaEspejo = false } // r104; r193 (05-1)
                    // Como en la vista previa (r102): sin
                    // paquete cargado, a los ~2 s sin frame
                    // nuevo el último no se queda pintado
                    // ni tocable; con paquete cargado una
                    // página estática no republica y su
                    // frame no caduca.
                    if sinFrame <= 60 { // r194 (05-1)
                        sinFrame += 1
                        if sinFrame > 60, frame != nil {
                            frame = nil
                            generacionSuelta += 1
                        }
                    }
                    } else if sinFrame != 0 {
                    sinFrame = 0 // r193 (05-1)
                    }
                }
                if esEsteJuego { // r193 (05-7)
                    CompanionRuntime.tocarHaptico(
                        vibracionApp: tienda.ajustes.vibracionApp)
                }
                // r256 (01-1): con el frame de otro juego no
                // hay nada que pintar ni háptico que consumir,
                // pero el panel real sondeaba a 33 ms para
                // siempre; la previa ya espera 250 ms en ese
                // caso. El propio sigue a 33 ms.
                try? await Task.sleep(until: vuelta.advanced(by: .milliseconds(esEsteJuego ? 33 : 250)), tolerance: esEsteJuego ? nil : .milliseconds(50), clock: .continuous) // r262 (01-4): el propio a 33 ms sin tolerancia, el de otro juego coalesce
            }
        }
        .onDisappear {
            generacionSuelta += 1
            if frameEsDeEsteJuego {
                CompanionRuntime.presente(false)
            }
        }
        .onChange(of: juegoID) { _, _ in
            generacionSuelta += 1
            frame = nil; sinFrame = 0 // (r67)
            paginaEspejo = false
        }
        .onChange(of: faseEscena) { _, nueva in
            // Como en la vista previa: sin esperar a
            // que el bucle itere en fondo (puede
            // quedar suspendido), el frame de antes
            // de salir no se pinta ni se toca al
            // volver.
            if nueva != .active {
                frame = nil
                sinFrame = 0
                generacionSuelta += 1
            }
            // Como en la previa: presente solo en activa
            // y solo si el runtime es de este juego.
            if frameEsDeEsteJuego {
                CompanionRuntime.presente(nueva == .active)
                if nueva == .active {
                    CompanionRuntime.reentregarFrame()
                }
            }
        }
    }
}

/// Menú rápido con raíl de pestañas del original, en el orden de
/// PestanasEnJuego.orden: Peanuts, Rendimiento, Pantalla,
/// [Trucos], [Mods], [amiibo], [Jugadores], Controles y Ajustes
/// del menú (General). Trucos/Mods solo si hay algo que mostrar
/// y ni el global «Pestaña de mods» ni el «Mostrar en el
/// juego» de este juego lo esconden (ModsTab.wanted), amiibo
/// solo encendido en un juego que lo usa (AmiiboTab.wanted) y
/// Jugadores con sala local en curso o juego enlazado.
struct MenuRapidoView: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    let juegoID: String
    var abrirCompanion: () -> Void = {}
    /// true sobre la ventana real: los cambios que el motor
    /// relee se aplican en vivo (PuenteMotor.aplicarEnVivo) y
    /// Rendimiento muestra los contadores reales. En la vista
    /// previa todo queda guardado para el arranque, sin fingir.
    var enMarcha = false
    /// Cierra el menú: sin esto, sobre el juego real no
    /// había forma de salir de él (los botones de borde
    /// quedan bajo la zona oscurecida y el menú no traía
    /// cierre propio); tocar fuera también cierra.
    var cerrar: () -> Void = {}
    @State private var pestana = "Peanuts"
    @State private var notaTrucos: String?
    @State private var notaMods: String?
    @State private var notaJugadores: String?
    @State private var notaAmiibo: String?
    /// Sobre el juego real es el medidor del overlay
    /// (compartido): dos MedidorFotogramas eran dos
    /// display links leyendo el mismo contador y
    /// publicando por separado con el menú abierto
    /// (r34; nombrado en r33). En la vista previa es
    /// uno propio que nunca arranca («—»).
    // r207 (05-4): sin valor por defecto; lo pasa
    // siempre el dueño (overlay o previa).
    @ObservedObject var medidor: MedidorFotogramas
    @ObservedObject private var redLocal = RedLocalBonjour.compartida
    /// Destino abierto en hoja: sobre el juego real no hay
    /// pila de navegación (la ventana es una pantalla
    /// completa sin NavigationStack) y los NavigationLink
    /// de Local/editor/colección eran botones muertos;
    /// en la vista previa empujaban y aquí no hacían nada.
    @State private var destinoHoja: DestinoHoja?
    /// Foco VoiceOver del dueño (r268-07.3/08.4):
    /// «Cerrar menú rápido» y las pestañas son
    /// destinos del traspaso al abrir y del
    /// repliegue cuando una pestaña desaparece.
    var focoVoz: Binding<String?> = .constant(nil)

    enum DestinoHoja: String, Identifiable {
        case local, editorTactil, coleccionAmiibo, asignacionBotones
        var id: String { rawValue }
    }

    // Listas fijas una vez (r160-07.5):
    // allCases y los literales de los pickers
    // se reconstruían en cada render del menú.
    private static let limitesFpsDefecto =
        [15, 20, 30, 40, 45, 60]
    private static let modosConsola =
        AjustesJuego.ModoConsola.allCases
    private static let reescaladores =
        Reescalador.allCases
    private static let superposiciones =
        ["Apagado", "Mínimo", "Normal",
         "Completo", "Personalizado"]
    private static let formas = ["Ajustar", "Estirar"]
    private static let posiciones =
        ["Centro", "Arriba", "Abajo"]

    /// Soporte amiibo y sala son del proceso (r68):
    /// desde la previa/segunda ventana de otro juego
    /// se colocaba/quitaba/expulsaba en la partida
    /// que corre, como ya guardaba la colección.
    private var otroJuegoEnMarcha: Bool {
        if let enMarcha = ArranqueJuego.juegoEnMarchaID {
            return enMarcha != juegoID
        }
        return false
    }

    /// Puerta exacta (r79): imports nn::ldn y fila
    /// local_play != "0" (LocalRed.ofreceLocal).
    private var ofreceLocal: Bool {
        guard let juego = tienda.juego(id: juegoID) // r192 (05-3)
        else {
            return false
        }
        return LocalRed.ofreceLocal(
            juegoID: juegoID,
            localPlay: juego.catalogo.localPlay)
    }

    /// DM_COOP manual no-«auto» en el arranque de
    /// este juego: cancela el ready (sin pestaña
    /// Jugadores ni entrada Local en este menú).
    /// Solo del juego en marcha: la previa de otro
    /// no hereda la cancelación del que corre.
    private var coopCancela: Bool {
        ArranqueJuego.juegoEnMarchaID == juegoID
            && ArranqueJuego.coopManualCancelaLocal
    }

    private var listoLocal: Bool {
        // r194 (05-5): la puerta barata primero; ofreceLocal
        // hace stat del pack y se pagaba aun cancelado.
        !coopCancela && ofreceLocal
    }

    /// Sala preparada DE ESTE juego (r80): el estado
    /// es global y la previa de otro juego heredaba
    /// pestaña Jugadores y cartel de anfitrión de la
    /// sala ajena. Armado vigente de este título, o
    /// ninguno vigente (preparada propia caducada,
    /// que Local limpia al abrirse).
    private var salaPreparadaDeEsteJuego: Bool {
        tienda.superficie.local.salaPreparada
            && (LocalRed.anfitrionArmado(titleID: juegoID)
                || !LocalRed.hayAnfitrionArmado())
    }

    private var pestanas: [String] {
        // ModsTab.wanted del original: el global «Pestaña de
        // mods» Y el «Mostrar en el juego» de este juego
        // mandan sobre las dos mitades (Trucos y Mods); sin
        // eso, apagar el global escondía Mods pero Trucos
        // seguía en el menú rápido y se podía tocar en el
        // juego contra lo apagado.
        // Juego una vez (r162-07.1): pestanas
        // escaneaba la biblioteca (10 000)
        // tres o cuatro veces por render del
        // menú (mostrar, ofreceLocal, linkPlay
        // y amiibo), que se repinta con el
        // medidor. Mismas pestañas.
        let juego = tienda.juego(id: juegoID) // r192 (05-3)
        // r195 (05-10): coopCancela se juzgaba dos veces y
        // otroJuegoEnMarcha otra por render del menu.
        // r196 (05-10): juegoEnMarchaID se releia en
        // coopCancela, listoReady y amiiboEncendido por
        // render (medidor repintando); una vez, mismos
        // juicios que coopCancela/otroJuegoEnMarcha.
        let enMarchaID = ArranqueJuego.juegoEnMarchaID
        let cancela = enMarchaID == juegoID
            && ArranqueJuego.coopManualCancelaLocal
        let otroEnMarcha = enMarchaID != nil
            && enMarchaID != juegoID
        let mostrarTrucosMods = tienda.ajustes.pestanaMods
            && (juego?.ajustes
                .mostrarTrucosModsEnJuego ?? true)
        let hayTrucos = mostrarTrucosMods
            && tienda.superficie.trucos.contains {
                $0.juegoID == juegoID
            }
        let hayMods = mostrarTrucosMods
            && tienda.superficie.mods.contains { $0.juegoID == juegoID }
        // «unirse» guardado de una sesión anterior no basta:
        // la unión armada caduca a los 2 minutos y es por
        // título; sin vigencia no hay pestaña Jugadores.
        // Ready (r79): este juego en marcha y
        // ofrecido ya tiene pestaña Jugadores sin
        // sala preparada, como el original; y la
        // cancelación manual la quita entera,
        // también con sala/unión/linkPlay.
        // r194 (05-5): con cancelacion manual el ready no
        // entra y ofreceLocal (stat) se pagaba igual.
        let listoReady = !cancela
            && enMarchaID == juegoID
            && (juego.map {
                LocalRed.ofreceLocal(
                    juegoID: juegoID,
                    localPlay: $0.catalogo.localPlay)
            } ?? false)
        // r197 (05-10): salaPreparada/union/sala del
        // motor (lecturas de disco/puente) se juzgaban
        // antes que listoReady/linkPlay, ya calculados;
        // con cualquiera de esos dos la pestaña ya
        // entra y lo demás se pagaba por render igual.
        let hayJugadores = !cancela
            && (listoReady
            || (juego?.ajustes.linkPlay ?? false)
            || salaPreparadaDeEsteJuego
            || (tienda.superficie.local.rol == "unirse"
                && LocalRed.hayUnionArmada(
                    titleID: juegoID,
                    endpointTexto:
                        tienda.superficie.local.endpointUnion))
            || (!otroEnMarcha
                && LocalRed.salaDelMotor() != nil))
        // AmiiboTab.wanted: la pestaña amiibo solo sale con
        // amiibo encendido para este juego (elección o
        // global) y en un juego que lo usa; apagado, la
        // pestaña seguía ofreciendo la colección y el
        // soporte contra lo apagado. Encenderlo va desde
        // la página del juego, como en el original.
        // En marcha manda el PN_AMIIBO efectivo del
        // arranque (r80): cambiar la elección en el
        // menú es para el próximo arranque y no
        // esconde el soporte en curso, y un manual
        // «=1»/«=0» manda sobre el toggle. En la
        // previa, la elección guardada.
        let amiiboEncendido = enMarcha
            && enMarchaID == juegoID
            ? ArranqueJuego.amiiboEnArranque == "1"
            : (juego?.ajustes.amiiboEfectivo(
                    global: tienda.ajustes.amiiboGlobal)
                ?? false)
        // r194 (05-5): apagado no hace falta el cerrojo ni
        // la carga de usos de usaAmiibo por render.
        let hayAmiibo = amiiboEncendido
            && AmiiboBase.usaAmiibo(titleID: juegoID)
        return PestanasEnJuego.orden(
            trucos: hayTrucos, mods: hayMods,
            amiibo: hayAmiibo,
            jugadores: hayJugadores)
    }
    private static let iconos = [
        "Peanuts": "globe",
        "Rendimiento": "gauge.with.dots.needle.33percent",
        "Pantalla": "display",
        "Trucos": "wand.and.stars",
        "Mods": "puzzlepiece.extension",
        "amiibo": "figure.stand",
        "Jugadores": "person.2",
        "Controles": "gamecontroller",
        "Ajustes del menú": "slider.horizontal.3",
    ]

    var body: some View {
        // r192 (05-2): pestanas se calculaba dos veces por
        // render (ForEach y onChange), escaneando trucos y
        // mods (hasta 20.000) en cada publicacion del
        // medidor; una vez, mismas pestanas.
        let pestanasActuales = pestanas
        return HStack(spacing: 0) {
            // Desplazable: con todas las pestañas el raíl
            // mide ~512 pt y en horizontal (el juego va en
            // horizontal) Controles y Ajustes del menú
            // quedaban fuera, intocables.
            ScrollView(showsIndicators: false) {
            VStack(spacing: 4) {
                Button { cerrar() } label: {
                    Image(systemName: "xmark")
                        .frame(width: 62)
                        .frame(minHeight: 44)
                        .foregroundStyle(tema.texto2) // r265-07.2
                }
                .accessibilityLabel("Cerrar menú rápido")
                .accessibilityFocused(
                    focoVoz,
                    equals: "rapido-cerrar") // r268-07.3
                ForEach(pestanasActuales, id: \.self) { nombre in
                    // r198 (05-7): pestana == nombre se
                    // juzgaba tres veces por pestaña y
                    // render (color, fondo y rasgos).
                    let seleccionada = pestana == nombre
                    Button {
                        pestana = nombre
                        // Solo el toque guarda la última
                        // pestaña: el onChange también
                        // disparaba con el repliegue a
                        // Peanuts cuando la guardada no
                        // existía en este juego y la
                        // preferencia se perdía (r35).
                        tienda.ajustes.ultimaPestanaEnJuego = nombre
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: Self.iconos[nombre] ?? "circle")
                            // caption2 sigue a Dynamic Type;
                            // el 8 fijo no crecía nunca.
                            Text(nombre).font(.caption2)
                                .multilineTextAlignment(.center)
                        }
                        .frame(width: 62)
                        .frame(minHeight: 52)
                        .foregroundStyle(seleccionada
                                         ? tema.acento : tema.texto2) // r265-07.2
                        .background(seleccionada
                                    ? tema.acento.opacity(0.15)
                                    : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityAddTraits(
                        seleccionada
                            ? AccessibilityTraits(
                                [.isButton, .isSelected])
                            : .isButton)
                    .accessibilityFocused(
                        focoVoz,
                        equals: "rapido-pestana-"
                            + nombre) // r268-08.4
                }
            }
            .padding(.vertical, 10)
            }
            .fixedSize(horizontal: true, vertical: false)
            Divider()
            Form { contenido }.temaFormulario()
                .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            if enMarcha { medidor.arrancar() }
            // Abre en la última pestaña mostrada, como el
            // original; si ya no existe (sin trucos/mods…),
            // Peanuts.
            // r193 (05-4): pestanas se recalculaba aqui
            // (escaneo de trucos/mods) con pestanasActuales
            // ya calculado en este render.
            // r202 (05-3): la ultima pestana guardada
            // se leia en el juicio y otra vez en el
            // valor al aparecer; una vez, misma pestana.
            let ultimaPestanaGuardada = tienda.ajustes
                .ultimaPestanaEnJuego
            pestana = pestanasActuales.contains(
                ultimaPestanaGuardada)
                ? ultimaPestanaGuardada : "Peanuts"
        }
        .onChange(of: pestanasActuales) { _, nuevas in
            if !nuevas.contains(pestana) {
                // La pestaña en uso desaparece
                // (r268-08.4: apagar amiibo en la
                // previa, cerrarse la sala de
                // Jugadores, quedarse sin
                // trucos/mods): el contenido se
                // cambia por Peanuts y el foco que
                // estaba en él o en su pestaña va a
                // la pestaña Peanuts; si estaba en
                // «Cerrar» u otra pestaña, no se
                // roba.
                let anterior = pestana
                pestana = "Peanuts"
                if focoVoz.wrappedValue == nil
                    || focoVoz.wrappedValue
                        == "rapido-pestana-" + anterior {
                    focoVoz.wrappedValue =
                        "rapido-pestana-Peanuts"
                }
            }
        }
        // Sin parar al desaparecer: en marcha el medidor
        // es del overlay y sigue con la píldora tras
        // cerrar el menú; en la previa nunca arrancó.
        .onChange(of: juegoID) { _, _ in
            // Notas/hoja del juego anterior (r67).
            notaTrucos = nil; notaMods = nil
            notaJugadores = nil; notaAmiibo = nil
            destinoHoja = nil
        }
        .sheet(item: $destinoHoja) { destino in
            NavigationStack {
                Group {
                    switch destino {
                    case .local:
                        LocalView(juegoID: juegoID)
                    case .editorTactil:
                        EditorTactilView(juegoID: juegoID)
                    case .coleccionAmiibo:
                        AmiiboColeccionView(juegoID: juegoID)
                    case .asignacionBotones:
                        Form {
                            if let ajustes = tienda
                                .ajustesDeJuego(id: juegoID) {
                                // r204 (05-2): wrappedValue
                                // rebuscaba el juego y copiaba
                                // ajustes dos veces para la
                                // linea manual de la hoja.
                                let ajustesHoja =
                                    ajustes.wrappedValue
                                AsignacionBotonesJuegoView(
                                    asignacion: ajustes
                                        .asignacionBotones,
                                    // Como la otra hoja
                                    // (r253-07.4): solo
                                    // si el fijado sale.
                                    lineaManual:
                                        [ajustesHoja
                                            .interruptores[
                                                "DM_PAD_MAP"],
                                         tienda.ajustes
                                            .interruptoresGlobales[
                                                "DM_PAD_MAP"]]
                                            .compactMap { $0 }
                                            .contains {
                                                CatalogoInterruptores
                                                    .valorQueSale(
                                                        clave:
                                                            "DM_PAD_MAP",
                                                        valor: $0)
                                                    != nil
                                            }
                                        || ajustesHoja
                                            .entornoExtra.contains(
                                                "DM_PAD_MAP="))
                            }
                        }.temaFormulario()
                    }
                }
                // Identidad por juego (r69): la hoja se
                // identifica solo por destino y al cambiar
                // de juego con ella abierta el contenido
                // se re-renderizaba con el juego nuevo y
                // el estado del anterior (el borrador de
                // nombre de Local se confirmaba sobre el
                // usuario del otro juego al salir); el
                // onChange que la cierra corre después.
                .id(juegoID)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") { destinoHoja = nil }
                    }
                }
            }
            .environmentObject(tienda)
        }
        .onChange(of: tienda.juego(id: juegoID)?.ajustes) // r192 (05-3) {
            antes, despues in
            guard enMarcha, let antes, let despues else { return }
            aplicarEnVivo(antes: antes, despues: despues)
        }
        .onChange(of: tienda.ajustes) { antes, despues in
            guard enMarcha else { return }
            if antes.tamanoPantalla != despues.tamanoPantalla
                || antes.posicionPantalla != despues.posicionPantalla {
                // El Predeterminado global solo manda si este
                // juego no fijó su Display.
                let propio = tienda.juego(id: juegoID)?.ajustes // r192 (05-3)
                aplicarViewport(
                    tamano: propio?.tamanoPantallaEleccion
                        ?? despues.tamanoPantalla,
                    posicion: propio?.posicionPantallaEleccion
                        ?? despues.posicionPantalla)
            }
            if antes.overlay != despues.overlay,
               ArranqueJuego.overlayManual == nil {
                PuenteMotor.aplicarEnVivo(
                    clave: "DM_OVERLAY",
                    valor: despues.overlay == "Apagado" ? "0" : "1")
            }
        }
    }

    private func aplicarViewport(tamano: Double, posicion: String) {
        let personalizado = tamano < 1 || posicion != "Centro"
        PuenteMotor.aplicarEnVivo(
            clave: "DM_VIEWPORT_CUSTOM",
            valor: personalizado ? "1" : "0")
        PuenteMotor.aplicarEnVivo(
            clave: "DM_VIEWPORT_SCALE",
            valor: formatoJava(max(0.6, tamano), 2,
                               coma: false))
        PuenteMotor.aplicarEnVivo(
            clave: "DM_VIEWPORT_Y",
            valor: posicion == "Arriba" ? "-1"
                : posicion == "Abajo" ? "1" : "0")
    }

    /// Lo que el motor relee con el juego en marcha, al instante;
    /// el resto de campos se guarda y manda en el próximo
    /// arranque (la pantalla lo dice en cada sección).
    private func aplicarEnVivo(antes: AjustesJuego,
                               despues: AjustesJuego) {
        // r194 (05-9): el catalogo se buscaba hasta tres
        // veces en una misma aplicacion (fps, velocidad y
        // modo cambiados a la vez); una, mismo catalogo.
        var catalogoCache: JuegoCatalogo??
        func catalogo() -> JuegoCatalogo? {
            if let catalogoCache { return catalogoCache }
            let nuevo = tienda.juego(id: juegoID)?.catalogo
            catalogoCache = nuevo
            return nuevo
        }
        if antes.limiteFps != despues.limiteFps {
            // Volver a Predeterminado en vivo es el defecto
            // del perfil, no «sin límite»: si no, tocar el
            // menú y deshacer dejaba Animal Crossing a 30
            // hasta el próximo arranque. Y no solo el
            // límite: las líneas compañeras del arranque
            // (present, objetivo, hz, desacoplado del Game
            // owned) se reaplican con el estado nuevo y
            // las que el estado nuevo ya no emite se
            // devuelven a su valor de arranque; aplicar
            // solo DM_FPS_LIMIT dejaba, p. ej., el present
            // a tick de pantalla sin tope al pasar a «El
            // del juego» en un solo-presenta.
            let catalogo = catalogo()
            let hz = hzPantallaTelefono() // r197 (05-2)
            // r203 (05-4): tienda.ajustes se copiaba
            // para las lineas de antes y de despues;
            // una vez, mismas lineas.
            let ajustesGlobales = tienda.ajustes
            let lineasAntes = CatalogoInterruptores.lineasFps(
                juego: antes, catalogo: catalogo,
                global: ajustesGlobales, hzPantalla: hz)
            let lineasDespues = CatalogoInterruptores
                .lineasFps(juego: despues, catalogo: catalogo,
                           global: ajustesGlobales,
                           hzPantalla: hz)
            var aplicadas: Set<String> = []
            for (clave, valor) in lineasDespues {
                PuenteMotor.aplicarEnVivo(clave: clave,
                                          valor: valor)
                aplicadas.insert(clave)
            }
            // Sin línea nueva de límite (Predeterminado sin
            // defecto ni global): el del juego, como al
            // arrancar no se escribiría nada y mandaría el
            // objetivo del perfil.
            if !aplicadas.contains("DM_FPS_LIMIT") {
                PuenteMotor.aplicarEnVivo(clave: "DM_FPS_LIMIT",
                                          valor: "0")
                aplicadas.insert("DM_FPS_LIMIT")
            }
            for (clave, _) in lineasAntes
            where !aplicadas.contains(clave) {
                let restaurado: String
                switch clave {
                case "DM_FPS_TARGET":
                    restaurado = "\(catalogo?.fpsObjetivoPerfil ?? 0)"
                case "DM_PRESENT_INTERVAL":
                    restaurado = catalogo?.fpsSoloPresenta
                        == true ? "display" : "game"
                case "DM_PRESENT_HZ", "DM_VSYNC_HZ":
                    restaurado = "60"
                case "DM_FPS_DECOUPLE":
                    restaurado = despues.velocidadCompleta
                        ? "1" : "0"
                default:
                    continue
                }
                PuenteMotor.aplicarEnVivo(clave: clave,
                                          valor: restaurado)
            }
        }
        if antes.mantener60 != despues.mantener60 {
            PuenteMotor.aplicarEnVivo(clave: "DM_FPS_HOLD60",
                                      valor: despues.mantener60 ? "1" : "0")
        }
        if antes.velocidadCompleta != despues.velocidadCompleta {
            // Con «El del juego» efectivo manda el Game
            // owned (DM_FPS_DECOUPLE=0 de lineasFps):
            // encender velocidad completa en vivo lo
            // deshacía y el juego quedaba desacoplado sin
            // límite hasta el próximo arranque.
            let catalogo = catalogo()
            let owned = catalogo.map {
                $0.limiteFpsEfectivo(
                    eleccion: despues.limiteFps,
                    global: tienda.ajustes
                        .limiteFpsGlobal) == 0
                    && ($0.esLimitadoPerfil
                        || $0.fpsObjetivoPerfil > 0
                        || $0.fpsSoloPresenta)
            } ?? false
            PuenteMotor.aplicarEnVivo(
                clave: "DM_FPS_DECOUPLE",
                valor: owned || !despues.velocidadCompleta
                    ? "0" : "1")
        }
        if antes.modoConsola != despues.modoConsola {
            // Efectivo con perfil (ScreenMode): volver a
            // Predeterminado aplica global o defecto del
            // juego en vivo, y un fijo no se pisa (r71).
            let catalogo = catalogo()
            // r203 (05-7): la eleccion y el global de
            // modo consola se releian en el efectivo
            // y en los dos repliegues; una vez.
            let eleccionModo = despues.modoConsola
            let globalModo = tienda.ajustes
                .modoConsolaGlobalEleccion
            let modo = catalogo?.modoConsolaEfectivo(
                eleccion: eleccionModo,
                global: globalModo)
                ?? eleccionModo
                ?? globalModo
            if let modo {
                PuenteMotor.aplicarEnVivo(
                    clave: "DM_OPMODE",
                    valor: modo == .sobremesa ? "1" : "0")
            }
        }
        if antes.vibracion != despues.vibracion {
            PuenteMotor.aplicarEnVivo(clave: "DM_RUMBLE",
                                      valor: despues.vibracion ? "1" : "0")
        }
        if antes.tamanoPantallaEleccion
            != despues.tamanoPantallaEleccion
            || antes.posicionPantallaEleccion
                != despues.posicionPantallaEleccion {
            aplicarViewport(
                tamano: despues.tamanoPantallaEleccion
                    ?? tienda.ajustes.tamanoPantalla,
                posicion: despues.posicionPantallaEleccion
                    ?? tienda.ajustes.posicionPantalla)
        }
        if antes.sensibilidadMovimiento != despues.sensibilidadMovimiento {
            PuenteMotor.aplicarEnVivo(
                clave: "DM_MOTION_SENS",
                valor: formatoJava(
                    despues.sensibilidadMovimiento, 2,
                    coma: false))
        }
    }

    @ViewBuilder private var contenido: some View {
        switch pestana {
        case "Rendimiento": rendimiento
        case "Pantalla": pantalla
        case "Trucos": trucos
        case "Mods": mods
        case "amiibo": amiibo
        case "Jugadores": jugadores
        case "Controles": controles
        case "Ajustes del menú": ajustesMenu
        default: peanuts
        }
    }

    @ViewBuilder private var rendimiento: some View {
        // Juego una vez (r160-07.2): cada picker
        // escaneaba la biblioteca (10 000) en su
        // get y en su texto Predeterminado, unas
        // diez veces por render del menú. Los
        // ajustes siguen leyéndose del binding
        // vivo; el catálogo ligado es el mismo.
        let juego = tienda.juego(id: juegoID) // r192 (05-3)
        // r198 (05-8): juego?.catalogo se reencadenaba
        // en cada picker/texto del render (y el
        // objetivo del perfil dos veces seguidas).
        let catalogo = juego?.catalogo
        let hzPantalla = hzPantallaTelefono() // r197 (05-1)
        Section("Rendimiento") {
            if enMarcha {
                LabeledContent("fps", value: medidor.fps.map {
                    "\(Int($0.rounded()))" } ?? "—")
                LabeledContent("Tiempo por fotograma",
                               value: medidor.frametimeMs.map {
                    formatoJava($0, 1) + " ms"
                } ?? "—")
                LabeledContent("1 % más bajo", value: medidor.bajo1.map {
                    "\(Int($0.rounded()))" } ?? "—")
                LabeledContent("Estado térmico",
                               value: textoTermicoOverlay())
                Text("Contadores reales del present de Metal; iOS no da grados del SoC ni carga de GPU, y no se inventan.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            } else {
                LabeledContent("fps", value: "—")
                LabeledContent("Tiempo por fotograma", value: "—")
                Text("Vista previa sin motor: no hay cifras que mostrar; no se inventan.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
        }
        if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
            Section("Velocidad e imagen") {
                // Predeterminado de verdad (-1 = sin
                // elección): el picker enseñaba el efectivo
                // como si fuera elección expresa y no dejaba
                // volver a Predeterminado desde el menú; una
                // elección vieja fuera de lo ofrecido salía
                // en blanco. Sin elección, o con una ya no
                // ofrecida, marca Predeterminado.
                Picker("Límite de fps", selection: Binding<Int>(
                    // r199 (05-2): dentro de ajustes
                    // (ajustesDeJuego no nil) el juego
                    // existe; la rama juego == nil era
                    // muerta y solo quedaba el -1.
                    get: { catalogo?
                            .limiteFpsValido(
                                ajustes.wrappedValue.limiteFps)
                        ?? -1 },
                    set: { ajustes.wrappedValue.limiteFps =
                        $0 < 0 ? nil : $0 })) {
                    // r204 (05-3): el objetivo del perfil
                    // se releia en el juicio y en el texto
                    // Predeterminado por render; una vez.
                    let objetivoPerfil =
                        catalogo?.fpsObjetivoPerfil ?? 0
                    Text("Predeterminado ("
                         + (catalogo?
                                .limiteFpsEfectivo(
                                    eleccion: nil,
                                    global: tienda.ajustes
                                        .limiteFpsGlobal)
                                .map {
                                    $0 == 0 ? "el del juego"
                                        : "\($0)"
                                }
                            // Sin defecto ni global manda
                            // el objetivo del perfil, o 60
                            // (targetDefault, r63): el menú
                            // decía «el del juego» donde la
                            // página ya decía 60 (r64).
                            // Con el número, como la página:
                            // «el del juego» a secas escondía
                            // el objetivo del perfil (r65).
                            ?? (objetivoPerfil > 0 // r204 (05-3)
                                ? "el del juego (\(objetivoPerfil) fps de su perfil)"
                                : "60"))
                         + ")").tag(-1)
                    Text("El del juego").tag(0)
                    ForEach(catalogo?
                                .limitesFpsOfrecidos
                            ?? Self.limitesFpsDefecto,
                            id: \.self) { limite in
                        // Hz una vez (r160-07.2): las
                        // escenas se recorrían por
                        // límite ofrecido y render.
                        // r131 (01-1): connectedScenes
                        // es un conjunto sin orden y
                        // con TV la primera puede ser
                        // la externa; la del teléfono
                        // es windowApplication.
                        Text(JuegoCatalogo.etiquetaLimite(
                            limite, hz: hzPantalla))
                            .tag(limite)
                    }
                }
                Toggle("Mantener 60 fps", isOn: ajustes.mantener60)
                Toggle("Velocidad completa", isOn: ajustes.velocidadCompleta)
                // Predeterminado propio en estos pickers,
                // como el de fps de r24 y el SidePanel del
                // original: enseñaban el efectivo global
                // como elección expresa y tocarlo la fijaba
                // sin vuelta atrás desde el menú.
                if catalogo?.modoConsolaFijo
                    == true {
                    LabeledContent(
                        "Modo consola",
                        value: "Portátil (lo necesita)")
                } else {
                    Picker("Modo consola",
                           selection: Binding<String>(
                        get: { ajustes.wrappedValue.modoConsola?
                            .rawValue ?? "" },
                        set: { ajustes.wrappedValue.modoConsola =
                            AjustesJuego.ModoConsola(
                                rawValue: $0)
                        })) {
                        Text("Predeterminado ("
                             + (tienda.ajustes
                                    .modoConsolaGlobalEleccion?
                                    .rawValue
                                ?? catalogo?
                                    .modoConsolaDefecto.rawValue
                                ?? "el de cada juego")
                             + ")").tag("")
                        ForEach(Self.modosConsola,
                                id: \.self) {
                            Text($0.rawValue).tag($0.rawValue)
                        }
                    }
                }
                Picker("Escala", selection: Binding<Double>(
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
                Picker("Reescalador", selection: Binding<String>(
                    get: { ajustes.wrappedValue.reescalador?
                        .rawValue ?? "" },
                    set: { ajustes.wrappedValue.reescalador =
                        Reescalador(rawValue: $0) })) {
                    Text("Predeterminado ("
                         + tienda.ajustes.reescaladorGlobal
                             .rawValue
                         + ")").tag("")
                    ForEach(Self.reescaladores,
                            id: \.self) {
                        Text($0.rawValue).tag($0.rawValue)
                    }
                }
                Picker("Nitidez", selection: Binding<Double>(
                    get: { ajustes.wrappedValue.nitidezEleccion
                        ?? -2 },
                    set: { ajustes.wrappedValue
                        .nitidezEleccion = $0 == -2 ? nil : $0 })) {
                    Text("Predeterminado ("
                         + (Nitidez.pasos.first {
                                $0.valor == tienda.ajustes
                                    .nitidezGlobal
                            }?.nombre ?? "Predeterminada")
                         + ")").tag(-2.0)
                    ForEach(Nitidez.pasos.indices,
                            id: \.self) { i in
                        // r202 (05-4): el paso se
                        // reindexaba para nombre y valor
                        // por fila y render; una vez.
                        let pasoNitidez = Nitidez.pasos[i]
                        Text(pasoNitidez.nombre)
                            .tag(pasoNitidez.valor)
                    }
                }
                // Por rango, como el original, no un interruptor.
                Picker("Resolución dinámica", selection: Binding<Int>(
                    get: { ajustes.wrappedValue
                        .resolucionDinamicaIndice ?? -1 },
                    set: { ajustes.wrappedValue
                        .resolucionDinamicaIndice =
                        $0 < 0 ? nil : $0 })) {
                    Text("Predeterminado ("
                         + ResolucionDinamica.texto(
                             tienda.ajustes
                                 .resolucionDinamicaIndiceGlobal)
                         + ")").tag(-1)
                    ForEach(ResolucionDinamica
                                .minimos.indices,
                            id: \.self) { indice in
                        Text(ResolucionDinamica.texto(indice)).tag(indice)
                    }
                }
                Toggle("Generación de fotogramas",
                       isOn: Binding<Bool>(
                        get: { ajustes.wrappedValue
                            .generacionFotogramasEleccion
                            ?? tienda.ajustes
                                .generacionFotogramasGlobal },
                        set: { ajustes.wrappedValue
                            .generacionFotogramasEleccion = $0 }))
                // r199 (05-3): con ajustes no nil el
                // juego existe y su eleccion es la del
                // binding; si es nil, wrappedValue
                // rebuscaba y copiaba para el mismo nil.
                if juego?.ajustes
                    .generacionFotogramasEleccion != nil {
                    Button("Generación: Predeterminado ("
                           + (tienda.ajustes
                                  .generacionFotogramasGlobal
                              ? "activada" : "apagada")
                           + " en todos los juegos)") {
                        ajustes.wrappedValue
                            .generacionFotogramasEleccion = nil
                    }
                }
                Toggle("Ahorro de RAM", isOn: ajustes.ahorroRAM)
                Toggle("Usar núcleos rápidos",
                       isOn: Binding<Bool>(
                        get: { ajustes.wrappedValue
                            .nucleosRapidosEleccion
                            ?? tienda.ajustes.nucleosRapidosGlobal },
                        set: { ajustes.wrappedValue
                            .nucleosRapidosEleccion = $0 }))
                // r199 (05-4): idem nucleos (05-3).
                if juego?.ajustes
                    .nucleosRapidosEleccion != nil {
                    Button("Núcleos rápidos: Predeterminado ("
                           + (tienda.ajustes.nucleosRapidosGlobal
                              ? "activado" : "apagado")
                           + " en todos los juegos)") {
                        ajustes.wrappedValue
                            .nucleosRapidosEleccion = nil
                    }
                }
                Text(enMarcha
                     ? "En vivo: límite de fps con su present/objetivo (90/120 necesitan reiniciar para el ritmo de pantalla), mantener 60, velocidad completa y modo consola. La variante de fps/aspecto del pack, la escala, el reescalador, la resolución dinámica y la generación de fotogramas mandan en el próximo arranque. Escala mayor de 1×, bilineal interno y vecino más cercano no tienen lector en iOS; ahorro de RAM tampoco (sin lector en iOS) y los núcleos rápidos ya van por la prioridad del motor."
                     : "Al jugar: límite de fps, mantener 60, velocidad completa y modo consola aplican en vivo; escala (solo bajar de 1×), reescalador MetalFX, resolución dinámica y generación de fotogramas se escriben en el env de arranque. Escala mayor de 1×, bilineal interno, vecino más cercano y ahorro de RAM no tienen lector en iOS.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
        }
    }

    @ViewBuilder private var pantalla: some View {
        // Ajustes del juego una vez
        // (r160-07.2): Forma, Tamaño, Posición,
        // CRT y companion escaneaban la
        // biblioteca (10 000) en cada get y
        // texto, unas diez veces por render y
        // arrastre del deslizador. Al cambiar un
        // valor la tienda publica y se religa.
        let ajustesJuego = tienda.juego(id: juegoID)?.ajustes // r192 (05-3)
        let tamanoTextoValor = Int(
            TamanoImagen.normalizado(
                ajustesJuego?.tamanoPantallaEleccion
                    ?? tienda.ajustes.tamanoPantalla)
                * 100)
        Section("Superposición") {
            Picker("Superposición", selection: $tienda.ajustes.overlay) {
                ForEach(Self.superposiciones,
                        id: \.self) { Text($0).tag($0) }
            }
            Toggle("Mostrar fps", isOn: $tienda.ajustes.mostrarFps)
            if enMarcha, let manual = ArranqueJuego.overlayManual {
                Text(manual
                     ? "DM_OVERLAY=1 mantiene la superposición activa. Si eliges Apagado, se usa Completo en esta partida."
                     : "DM_OVERLAY=0 mantiene la superposición oculta en esta partida.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
            if tienda.ajustes.overlay == "Personalizado" {
                Toggle("Gráfico de fotogramas",
                       isOn: $tienda.ajustes.overlayGrafico)
                Toggle("1 % más bajo",
                       isOn: $tienda.ajustes.overlayBajo1)
                Toggle("Estado térmico",
                       isOn: $tienda.ajustes.overlayTermico)
                Toggle("Batería",
                       isOn: $tienda.ajustes.overlayBateria)
                Toggle("RAM", isOn: $tienda.ajustes.overlayRAM)
            }
            Text("Píldora sobre el juego real: Mínimo fps; Normal añade estado térmico; Completo añade gráfico, 1 % más bajo, batería y RAM (el tiempo por fotograma va en Rendimiento, no en la píldora). «Mostrar fps» apaga solo la línea de fps. Personalizado enseña las líneas elegidas arriba. DM_OVERLAY=0 en el catálogo la esconde. iOS no da grados del procesador ni carga de GPU.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
        Section("Imagen") {
            // Display y CRT de este juego, como el original:
            // antes esta pestaña cambiaba los globales y el
            // tamaño elegido para un juego encogía todos.
            // Sin elección manda el Predeterminado de Ajustes.
            // r202 (05-5): la forma global se leia en
            // el texto Predeterminado y en el repliegue
            // de Rellenar, por render; una vez (el set
            // sigue escribiendo en tienda).
            let formaGlobal = tienda.ajustes.formaPantalla
            Picker("Forma", selection: Binding<String>(
                get: { ajustesJuego?
                    .formaPantallaEleccion ?? "" },
                set: { nuevo in
                    if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                        ajustes.wrappedValue
                            .formaPantallaEleccion =
                            nuevo.isEmpty ? nil : nuevo
                    } else if !nuevo.isEmpty {
                        tienda.ajustes.formaPantalla = nuevo
                    }
                })) {
                Text("Predeterminado ("
                     + formaGlobal
                     + ")").tag("") // r202 (05-5)
                ForEach(Self.formas, id: \.self) {
                    Text($0).tag($0)
                }
                // Rellenar solo existe en juegos con plan de
                // aspecto: no se ofrece, como en Ajustes.
                if (ajustesJuego?.formaPantallaEleccion
                    ?? formaGlobal) // r202 (05-5)
                    == "Rellenar" {
                    Text("Rellenar (guardado, sin efecto en iOS)")
                        .tag("Rellenar")
                }
            }
            HStack {
                Text("Tamaño")
                    .accessibilityHidden(true) // r262-07.5
                Slider(value: Binding<Double>(
                    get: { TamanoImagen.normalizado(
                        ajustesJuego?
                            .tamanoPantallaEleccion
                            ?? tienda.ajustes
                                .tamanoPantalla) },
                    set: { nuevo in
                        let valor = TamanoImagen.normalizado(nuevo)
                        if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                            ajustes.wrappedValue
                                .tamanoPantallaEleccion = valor
                        } else {
                            tienda.ajustes.tamanoPantalla = valor
                        }
                    }), in: 0.5...1.0, step: 0.05)
                    .accessibilityLabel("Tamaño de la imagen")
                    .accessibilityValue(
                        "\(tamanoTextoValor) %")
                Text("\(tamanoTextoValor) %")
                    .monospacedDigit()
                    .accessibilityHidden(true) // r262-07.5
            }
            if ajustesJuego?.tamanoPantallaEleccion
                != nil {
                Button("Predeterminado ("
                       + "\(Int(TamanoImagen.normalizado(tienda.ajustes.tamanoPantalla) * 100)) %)") {
                    if let ajustes = tienda
                        .ajustesDeJuego(id: juegoID) {
                        ajustes.wrappedValue
                            .tamanoPantallaEleccion = nil
                    }
                }
            }
            Picker("Posición", selection: Binding<String>(
                get: { ajustesJuego?
                    .posicionPantallaEleccion ?? "" },
                set: { nuevo in
                    if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                        ajustes.wrappedValue
                            .posicionPantallaEleccion =
                            nuevo.isEmpty ? nil : nuevo
                    } else if !nuevo.isEmpty {
                        tienda.ajustes.posicionPantalla = nuevo
                    }
                })) {
                Text("Predeterminado ("
                     + tienda.ajustes.posicionPantalla
                     + ")").tag("")
                ForEach(Self.posiciones, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Picker("Filtro CRT", selection: Binding<Int>(
                get: { ajustesJuego?
                    .filtroCRTModo ?? -1 },
                set: { nuevo in
                    if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                        ajustes.wrappedValue.filtroCRTModo =
                            nuevo < 0 ? nil : nuevo
                    } else if nuevo >= 0 {
                        tienda.ajustes.filtroCRTModo = nuevo
                    }
                })) {
                Text("Predeterminado ("
                     + FiltroCRT.texto(
                         tienda.ajustes.filtroCRTModo)
                     + ")").tag(-1)
                ForEach(FiltroCRT.modos.indices,
                        id: \.self) { indice in
                    Text(FiltroCRT.modos[indice])
                        .tag(indice)
                }
            }
            Text("Forma, tamaño, posición y filtro CRT son de este juego; sin elección manda el Predeterminado de Ajustes. Tamaño y posición aplican en vivo (viewport del front, escala 0,6–1). Forma Estirar/Rellenar y filtro CRT son de la imagen Vulkan de Android: en iOS no tienen lector y no cambian la imagen; rellenar de verdad es «Forma de la pantalla» en Relación de aspecto de su página, en los juegos con plan o cámara.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            // Misma puerta que sesión/borde (r68):
            // incondicional era botón muerto sin
            // «Panel en el juego» y abría contra el
            // companion apagado de este juego.
            if tienda.ajustes.panelEnJuego
                && (enMarcha
                    ? ArranqueJuego
                        .companionEnArranque != "off"
                    : ajustesJuego?.panelCompanion
                        == true) {
                Button("Abrir panel companion") {
                    abrirCompanion()
                }
            } else {
                Text("El panel companion está apagado "
                     + "para este juego o en Ajustes › "
                     + "Controles.")
                    .font(.caption)
                    .foregroundStyle(tema.texto2) // r265-07.2
            }
        }
    }

    /// Trucos: al tocar se sincroniza el archivo fusionado
    /// siempre, y con el juego en marcha se intenta el puente
    /// real nxhost_cheat_set; solo si el motor devuelve 1 se
    /// dice «en vivo», si no, «desde el próximo arranque».
    @ViewBuilder private var trucos: some View {
        Section("Trucos") {
            if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                Toggle("Trucos activados", isOn: ajustes.trucosActivados)
                    .onChange(of: ajustes.wrappedValue.trucosActivados) {
                        _, _ in
                        // r206 (05-6): el interruptor se
                        // vuelca antes de sincronizar la
                        // pareja: morir a mitad dejaba la
                        // pareja nueva con el registro viejo.
                        tienda.guardarEstadoAhora()
                        notaTrucos = ModsYTrucosAplicados
                            .sincronizarTrucos(tienda: tienda,
                                               juegoID: juegoID)
                    }
            }
            // Por posición global (r106, 05-3): con un id
            // repetido en el mismo juego, ForEach y el
            // interruptor tocaban la primera fila.
            // En una pasada y sin copiar la
            // lista (r161-07.3): el filter
            // recorría los hasta 10 000 trucos
            // y el map copiaba los de este
            // juego solo para mirar vacío y si
            // hay no principales, en cada
            // publicación del medidor (4/s con
            // el menú abierto).
            // r204 (05-1): la lista de trucos se releia
            // en la reserva, el recorrido y cada fila
            // por render; una vez (CoW), mismos trucos.
            let trucosSuperficie = tienda.superficie.trucos
            var indices: [Int] = []
            // r192 (05-5): sin reserva reasignaba al crecer
            // en cada render del menu; acotada, mismos indices.
            indices.reserveCapacity(
                min(trucosSuperficie.count, 1024))
            var hayNoPrincipal = false
            for (indice, truco) in trucosSuperficie
                .enumerated()
            where truco.juegoID == juegoID {
                indices.append(indice)
                if !hayNoPrincipal,
                   !ModsYTrucosAplicados
                       .esMaster(truco) {
                    hayNoPrincipal = true
                }
            }
            if indices.isEmpty {
                Text("Sin trucos importados para este juego.")
                    .foregroundStyle(tema.texto2) // r265-07.2
            }
            ForEach(indices, id: \.self) { indice in
                let truco = trucosSuperficie[indice] // r204 (05-1)
                if ModsYTrucosAplicados.esMaster(truco) {
                    HStack {
                        Text(truco.nombre)
                        Spacer()
                        Text("Principal").font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.2
                        Image(systemName: "lock.fill")
                            .foregroundStyle(tema.texto2) // r265-07.2
                            .accessibilityHidden(true) // r265-08.4: «Principal» ya va en el texto
                    }
                    // Una parada
                    // (r265-08.4), como
                    // en Mods r264-08.1:
                    // nombre y «Principal»
                    // eran paradas sueltas.
                    .accessibilityElement(
                        children: .combine)
                } else {
                    // El valor de la fila ya viene de la
                    // lista de este render; buscarlo otra
                    // vez escaneaba hasta 10.000 trucos por
                    // fila visible en cada publicación del
                    // medidor (4/s con el menú abierto).
                    Toggle(truco.nombre, isOn: Binding<Bool>(
                        get: { truco.activado },
                        set: { nuevo in
                            tocarTruco(truco, indice: indice,
                                       activado: nuevo)
                        }))
                }
            }
            if hayNoPrincipal {
                Button("Apagar todos") {
                    // r192 (05-1): tocarTruco por truco
                    // publicaba la superficie entera y
                    // rearmaba el guardado por truco (hasta
                    // 10.000 renders), pedia su clave en
                    // vivo reescaneando todos los trucos y
                    // el build del pack por truco, y
                    // asignaba notaTrucos por truco aunque
                    // la sincronizacion final la pisa. Se
                    // apagan en local de una vez y las
                    // claves vienen en una pasada; mismos
                    // trucos apagados, mismo puente en el
                    // mismo orden y misma nota final.
                    var apagar: [Int] = []
                    // r197 (05-9): trucos[indice] se
                    // reindexaba cuatro veces por truco
                    // al apagar todos; ligado una vez,
                    // mismos trucos apagados.
                    // r203 (05-5): la lista de trucos se
                    // releia en la guarda, cada fila y
                    // la copia local, y apagar.isEmpty
                    // dos veces; una vez cada uno (CoW).
                    let trucosSuperficie =
                        tienda.superficie.trucos
                    for indice in indices
                    where trucosSuperficie.indices
                        .contains(indice) {
                        let truco = trucosSuperficie[indice]
                        if truco.juegoID == juegoID,
                           truco.activado,
                           !ModsYTrucosAplicados
                               .esMaster(truco) {
                            apagar.append(indice)
                        }
                    }
                    let hayApagar = !apagar.isEmpty // r203 (05-5)
                    if hayApagar {
                        var trucosLocales = trucosSuperficie
                        for indice in apagar {
                            trucosLocales[indice]
                                .activado = false
                        }
                        tienda.superficie.trucos =
                            trucosLocales
                        // r206 (05-5): registro durable
                        // antes del puente y la pareja.
                        tienda.guardarEstadoAhora()
                    }
                    if hayApagar, enMarcha, // r203 (05-5)
                       !otroJuegoEnMarcha,
                       tienda.ajustesDeJuego(id: juegoID)?
                           .wrappedValue.trucosActivados
                           == true {
                        let claves = ModsYTrucosAplicados
                            .clavesEnVivoPorIndice(
                                tienda: tienda,
                                juegoID: juegoID)
                        for indice in apagar {
                            if let clave = claves[indice] {
                                _ = ModsYTrucosAplicados
                                    .aplicarTrucoEnVivo(
                                        nombre: clave,
                                        activado: false)
                            }
                        }
                    }
                    notaTrucos = ModsYTrucosAplicados.sincronizarTrucos(
                        tienda: tienda, juegoID: juegoID)
                    // Fin anunciado
                    // (r265-08.3), gemelo
                    // de r264-08.3: los
                    // interruptores de
                    // arriba cambiaban en
                    // silencio, y sin
                    // ninguno encendido
                    // el botón no decía
                    // nada.
                    AccessibilityNotification
                        .Announcement(
                            hayApagar
                            ? "Todos los trucos apagados."
                            : "No había trucos "
                                + "encendidos que apagar.")
                        .post()
                }
            }
            if let notaTrucos {
                Text(notaTrucos)
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
            Text(enMarcha
                 ? "Al tocar, el archivo de trucos se sincroniza y se "
                   + "intenta aplicar en vivo por el puente del motor "
                   + "(nxhost_cheat_set); si el motor no tiene ese "
                   + "truco cargado, manda desde el próximo arranque. "
                   + "Los principales van siempre con «Trucos activados»."
                 : "Vista previa: al tocar, el archivo de trucos se "
                   + "sincroniza y manda desde el próximo arranque; "
                   + "aquí no hay motor al que aplicarlos en vivo.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }

    @MainActor // r205 (06-9): toca Tienda y sincronizarTrucos
    private func tocarTruco(_ truco: TrucoJuego, indice: Int,
                            activado: Bool,
                            sincronizarAlFinal: Bool = true) {
        // Por posición (r106, 05-3; antes id+juego,
        // r105): con un id repetido en el mismo juego
        // se tocaba la primera fila, no esta.
        // r200 (05-3): la lista de trucos se releia
        // en indices, juego y asignacion por toque;
        // juicio sobre la copia (CoW) y escritura
        // por la misma posicion.
        let trucosActuales = tienda.superficie.trucos
        if trucosActuales.indices.contains(indice),
           trucosActuales[indice].juegoID == juegoID {
            tienda.superficie.trucos[indice].activado = activado
            // r206 (05-5): el interruptor solo vivía en el
            // guardado con pausa mientras el puente y la
            // pareja ya cambiaban; morir en esa ventana lo
            // revertía al relanzar. Se vuelca antes de
            // aplicar en vivo y sincronizar.
            tienda.guardarEstadoAhora()
        }
        var nota: String?
        if enMarcha,
           tienda.ajustesDeJuego(id: juegoID)?
               .wrappedValue.trucosActivados != true {
            // Con «Trucos activados» apagado no se llama
            // al puente (r104): encender un truco suelto
            // lo aplicaba en vivo y la sincronización de
            // después lo volvía a apagar, con una nota
            // contradictoria y una activación momentánea.
            // Queda guardado para cuando se encienda.
            nota = "«\(truco.nombre)» guardado; «Trucos "
                + "activados» está apagado, así que no se "
                + "aplica en vivo."
        } else if enMarcha, !otroJuegoEnMarcha {
            // La clave del archivo fusionado, no el nombre
            // crudo: con nombres que se limpian igual, el
            // puente encendía otro truco en vivo. Y solo
            // si el que corre es este juego (r106, 05-3):
            // el puente es global y desde la previa de
            // otro encendía el truco homónimo del que
            // está en marcha.
            let codigo = ModsYTrucosAplicados.claveEnVivo(
                indiceGlobal: indice, tienda: tienda,
                juegoID: juegoID).map {
                ModsYTrucosAplicados.aplicarTrucoEnVivo(
                    nombre: $0, activado: activado)
            } ?? -1
            nota = codigo == 1
                ? "«\(truco.nombre)» \(activado ? "activado" : "apagado") "
                  + "en vivo por el puente del motor."
                : "«\(truco.nombre)» guardado; el motor no lo aplicó "
                  + "en vivo (código \(codigo)), así que manda desde "
                  + "el próximo arranque."
        }
        if sincronizarAlFinal {
            let estado = ModsYTrucosAplicados.sincronizarTrucos(
                tienda: tienda, juegoID: juegoID)
            notaTrucos = nota.map { $0 + " " + estado } ?? estado
        } else if let nota {
            notaTrucos = nota
        }
    }

    /// Mods en el juego: el overlay se lee al montar el romfs,
    /// así que tocar aquí escenifica y emite para el próximo
    /// arranque; no cambia el juego en marcha y se dice.
    @ViewBuilder private var mods: some View {
        Section("Mods") {
            // r192 (05-4): filter sobre indices reindexaba
            // la superficie por mod y sin reserva, en cada
            // publicacion del medidor; una pasada como
            // trucos (r161), mismos indices y orden.
            // r202 (05-6): la lista de mods se releia
            // en la reserva, el recorrido y cada fila
            // por render; una vez (CoW). El set del
            // interruptor sigue en vivo en tienda.
            let modsSuperficie = tienda.superficie.mods
            var indices: [Int] = []
            indices.reserveCapacity(
                min(modsSuperficie.count, 1024))
            for (indice, mod) in modsSuperficie
                .enumerated()
            where mod.juegoID == juegoID {
                indices.append(indice)
            }
            if indices.isEmpty {
                Text("Sin mods para este juego.").foregroundStyle(tema.texto2) // r265-07.2
            }
            ForEach(indices, id: \.self) { indice in
                let mod = modsSuperficie[indice] // r202 (05-6)
                Toggle("\(mod.nombre) (\(mod.tipo))", isOn: Binding<Bool>(
                    get: { mod.activado },
                    set: { nuevo in
                        // Por posición, como el truco
                        // (r106, 05-3).
                        // r203 (05-6): la lista de mods se
                        // releia en la guarda, el juego y
                        // la asignacion; local una vez y
                        // de vuelta solo si casa (CoW).
                        var modsLocales = tienda.superficie.mods
                        if modsLocales.indices
                               .contains(indice),
                           modsLocales[indice]
                               .juegoID == juegoID {
                            modsLocales[indice]
                                .activado = nuevo
                            tienda.superficie.mods = modsLocales
                            // r206 (05-6): como el truco,
                            // registro durable antes de
                            // reescenificar/emitir el overlay.
                            tienda.guardarEstadoAhora()
                        }
                        notaMods = ModsYTrucosAplicados.sincronizarMods(
                            tienda: tienda, juegoID: juegoID)
                    }))
            }
            if let notaMods {
                Text(notaMods)
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
            Text("El orden y los interruptores mandan desde el "
                 + "próximo arranque (la superposición se lee al montar el "
                 + "romfs); el juego en marcha no cambia. El código "
                 + "exefs necesita construcción con mods.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }

    @ViewBuilder private var jugadores: some View {
        // r193 (05-8): listoLocal (busca el juego y juzga
        // ofreceLocal) y coopCancela se calculaban dos
        // veces por render de la seccion; una, mismas filas.
        let listo = listoLocal
        let cancela = coopCancela
        Section("Jugadores") {
            let sala = otroJuegoEnMarcha
                ? nil : LocalRed.salaDelMotor()
            if let sala, !sala.nodos.isEmpty {
                ForEach(sala.nodos) { nodo in
                    // r200 (05-4): indice/nombre del nodo
                    // se releian en etiqueta, icono y
                    // juicio de propio, por fila y render.
                    let indiceNodo = nodo.indice
                    let nombreNodo = nodo.nombre
                    HStack {
                        Label(nombreNodo.isEmpty
                              ? "Jugador \(indiceNodo)" : nombreNodo,
                              systemImage: indiceNodo == 0
                                  ? "crown" : "person")
                        // Anfitrión solo por la
                        // corona (r265-07.4),
                        // gemelo de Local
                        // r264-07.3: VoiceOver
                        // no lo decía, y «Este
                        // dispositivo» era otra
                        // parada suelta.
                        .accessibilityValue(
                            [indiceNodo == 0
                                ? "Anfitrión" : nil,
                             indiceNodo == sala.propio
                                ? "Este dispositivo"
                                : nil]
                                .compactMap { $0 }
                                .joined(
                                    separator: ". "))
                        Spacer()
                        if indiceNodo == sala.propio {
                            Text("Este dispositivo").font(.caption)
                                .foregroundStyle(tema.texto2) // r265-07.2
                                .accessibilityHidden(true) // r265-07.4: va en el valor
                        } else if sala.rol == "host" {
                            Button("Expulsar", role: .destructive) {
                                expulsarJugador(nodo)
                            }
                            // Con el jugador
                            // (r265-07.4): en el
                            // rotor todos los
                            // «Expulsar» eran
                            // iguales.
                            .accessibilityLabel(
                                "Expulsar a "
                                + (nombreNodo.isEmpty
                                    ? "Jugador \(indiceNodo)"
                                    : nombreNodo))
                            .font(.caption)
                            // Objetivo 44 pt (r91): en el
                            // HStack de la fila, caption.
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                    }
                }
                Text("Sala \(sala.fase == "open" ? "abierta" : sala.fase == "closed" ? "cerrada" : "en curso"): "
                     + "\(sala.cuenta) de \(sala.maximo). Expulsar es del "
                     + "anfitrión, como el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                if let notaJugadores {
                    Text(notaJugadores)
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                }
            } else if salaPreparadaDeEsteJuego {
                Label("\(tienda.superficie.usuarioActivo(paraJuego: juegoID)?.nombre ?? "Jugador 1") (anfitrión)",
                      systemImage: "crown")
                // Veraz: salaPreparada guardada no es anuncio
                // vivo (reapertura de la app, anuncio fallido).
                Text(redLocal.anunciando
                     ? "Sala «\(tienda.superficie.local.nombreSala)» anunciada "
                       + "en tu Wi-Fi. La sala del juego se abre desde su "
                       + "juego local inalámbrico, como en una consola."
                     : "Sala preparada, pero aún no anunciada en tu "
                       + "Wi-Fi: entra en Peanuts Local para anunciarla.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            } else if listo {
                Text("Listo para juego local: crea o únete a una sala en "
                     + "Peanuts Local, o desde el propio juego.")
                    .foregroundStyle(tema.texto2) // r265-07.2
            } else if cancela {
                Text("Peanuts Local está cancelado en este arranque "
                     + "por tu línea DM_COOP manual.")
                    .foregroundStyle(tema.texto2) // r265-07.2
            } else {
                Text("Este juego no ofrece Peanuts Local.")
                    .foregroundStyle(tema.texto2) // r265-07.2
            }
            if listo {
                Button("Peanuts Local") { destinoHoja = .local }
            }
        }
    }

    private func expulsarJugador(_ nodo: LocalRed.Nodo) {
        guard !otroJuegoEnMarcha else {
            notaJugadores = "Hay otro juego en marcha "
                + "en este proceso: no se ha expulsado "
                + "a nadie de su sala."
            return
        }
        let codigo = LocalRed.expulsar(nodo: nodo.indice)
        let nombre = nodo.nombre.isEmpty
            ? "Jugador \(nodo.indice)" : nodo.nombre
        switch codigo {
        case 0:
            notaJugadores = "\(nombre) expulsado de la sala. Puede "
                + "volver a unirse."
        case -1:
            notaJugadores = "No se pudo expulsar a \(nombre): el "
                + "módulo local del motor no está en este arranque."
        default:
            notaJugadores = "No se pudo expulsar a \(nombre): el "
                + "motor devolvió el error \(codigo)."
        }
    }

    @ViewBuilder private var controles: some View {
        Section("Controles") {
            if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                LabeledContent("Jugador 1",
                               value: tienda.superficie
                                   .usuarioActivo(paraJuego: juegoID)?.nombre
                                   ?? "Jugador 1")
                Toggle("Vibración", isOn: ajustes.vibracion)
                Picker("Sensibilidad de movimiento",
                       selection: ajustes.sensibilidadMovimiento) {
                    ForEach(SensibilidadMovimiento.pasos, id: \.self) {
                        Text(SensibilidadMovimiento.texto($0)).tag($0)
                    }
                }
                Toggle("Mando en pantalla", isOn: ajustes.controlesTactiles)
                // r194 (05-8): wrappedValue (rebusca el juego
                // y copia ajustes) tres veces por render de
                // la seccion; una lectura, mismos valores.
                let ajustesActuales = ajustes.wrappedValue
                if ajustesActuales.controlesTactiles {
                    let deDisposicion = tienda.superficie
                        .disposicion(paraJuego: juegoID)
                        .opacidadGlobal
                    // r193 (05-9): el porcentaje se calculaba
                    // dos veces por render y cada wrappedValue
                    // rebusca el juego y copia ajustes; una vez.
                    let porcentajeOpacidad = Int(
                        ((ajustesActuales.opacidadControles
                          ?? deDisposicion) * 100).rounded())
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
                                "\(porcentajeOpacidad) %")
                        Text("\(porcentajeOpacidad) %")
                            .monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                    if ajustesActuales.opacidadControles != nil {
                        Button("Predeterminado (\(Int((deDisposicion * 100).rounded())) %)") {
                            ajustes.wrappedValue
                                .opacidadControles = nil
                            ajustes.wrappedValue
                                .opacidadControlesFijada = true
                        }
                    }
                }
            }
            Button("Editar disposición táctil") {
                destinoHoja = .editorTactil
            }
            Button("Asignación de botones") {
                destinoHoja = .asignacionBotones
            }
            Text("Vibración y sensibilidad de movimiento aplican en vivo. El mando en pantalla es la disposición guardada del editor, aplicada sobre el juego real e inyectando en el motor; apagado, no se dibuja y todo toque va a la pantalla táctil del juego. La opacidad de aquí sustituye a la de la disposición. Con un mando físico conectado el mando en pantalla se esconde y vuelve al desconectarlo, salvo con Mostrar en Siempre en su disposición. La asignación de botones del mando físico se aplica al momento y queda guardada para este juego.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }

    @ViewBuilder private var peanuts: some View {
        // La nota por juego del original (`note_<titleId>`):
        // estaba guardada y decodificada (notaPeanuts) pero
        // ninguna pantalla la enseñaba ni dejaba escribirla,
        // así que una nota traída de Android era invisible
        // y no se podía crear ninguna en iOS (r35).
        if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
            Section("Nota de este juego") {
                TextEditor(text: Binding(
                    get: { ajustes.wrappedValue.notaPeanuts },
                    set: { nuevo in
                        // Mismo tope que al decodificar: pegar
                        // un texto enorme no debe inflar el
                        // estado guardado en cada tecla.
                        // Bytes, como el decode: prefix
                        // contaba caracteres y una nota de
                        // marcas combinadas inflaba el
                        // estado muy por encima del tope.
                        ajustes.wrappedValue.notaPeanuts =
                            textoAcotado(nuevo, maximo: 65_536)
                    }))
                    .frame(minHeight: 80)
                    .accessibilityLabel("Nota de este juego")
                Text("Se guarda solo para este juego, como la nota de la pestaña Peanuts del original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
        }
        if listoLocal {
            Section("Peanuts Local") {
                Button("Crear o unirse a una sala") {
                    destinoHoja = .local
                }
                Text("Misma Wi-Fi, desde el propio juego, como el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
        }
        Section("Peanuts Online") {
            LabeledContent("Estado", value: "Apagado")
            Text("Apagado también en Android: Nextendo cerró sus servidores.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }

    @ViewBuilder private var amiibo: some View {
        Section("amiibo") {
            if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                Picker("amiibo en este juego",
                       selection: ajustes.amiiboEleccion) {
                    Text("Como el global (\(tienda.ajustes.amiiboGlobal ? "activado" : "apagado"))")
                        .tag(Bool?.none)
                    Text("Activado en este juego").tag(Bool?.some(true))
                    Text("Apagado en este juego").tag(Bool?.some(false))
                }
                Text("La elección manda sobre el global y entra en el "
                     + "próximo arranque del juego (PN_AMIIBO).")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
                // Atado a la asignación por id
                // (r224-07.1, gemelo de
                // r223-07.2 en la página del
                // juego): `amiiboVirtual` es
                // solo el nombre guardado al
                // asignar y un estado
                // restaurado podía traer el
                // de otro amiibo —o uno ya
                // borrado— y el panel lo
                // enseñaba como asignado.
                LabeledContent("amiibo virtual",
                               value: tienda.superficie
                                   .amiiboPorJuego[juegoID]
                                   .flatMap { id in
                                       tienda.superficie
                                           .amiibos.first {
                                               $0.id == id
                                           }?.nombre
                                   } ?? "Ninguno")
            }
            Button("Colección amiibo") {
                destinoHoja = .coleccionAmiibo
            }
            if otroJuegoEnMarcha {
                Text("Hay otro juego en marcha en este "
                     + "proceso: su soporte amiibo no se "
                     + "toca desde este juego.")
                    .font(.caption)
                    .foregroundStyle(tema.texto2) // r265-07.2
            } else if let estado = AmiiboBase.estado() {
                LabeledContent("Soporte",
                               value: !estado.activado
                                   ? "apagado para este juego"
                                   : estado.buscando
                                       ? "el juego está buscando un amiibo"
                                       : estado.enSoporte.isEmpty
                                           ? "vacío" : "con un amiibo")
                if estado.activado,
                   let asignado = tienda.superficie.amiiboPorJuego[juegoID],
                   let amiibo = tienda.superficie.amiibos
                       .first(where: { $0.id == asignado }) {
                    Button("Colocar «\(amiibo.nombre)» en el soporte") {
                        colocarAmiibo(amiibo)
                    }
                    Button("Quitar del soporte") {
                        // Sin nota, el botón era mudo y la
                        // línea «Soporte» seguía diciendo
                        // «con un amiibo» hasta re-renderizar.
                        notaAmiibo = AmiiboBase.quitar()
                            ? "Amiibo quitado del soporte."
                            : "El soporte amiibo del motor no "
                              + "está en esta compilación; no se "
                              + "ha quitado nada."
                    }
                }
            } else {
                Text("El soporte amiibo del motor no está en esta "
                     + "compilación.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
            if let notaAmiibo {
                Text(notaAmiibo)
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
            }
            Text("Cuando el juego busca un amiibo, esta tarjeta lo coloca "
                 + "por software, sin NFC fingido.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }

    private func colocarAmiibo(_ amiibo: AmiiboVirtual) {
        guard !otroJuegoEnMarcha else {
            notaAmiibo = "Hay otro juego en marcha en "
                + "este proceso: no se ha colocado nada "
                + "en su soporte."
            return
        }
        let usuario = tienda.superficie.usuarioActivo(paraJuego: juegoID)
        let mii = usuario?.miiID.flatMap { id in
            tienda.superficie.miis.first { $0.id == id }
        }
        // Mismo dueño que en la colección (Amiibo.swift):
        // Mii(nombre:) a secas llevaba otro create ID (o
        // ninguno) y sin campos, y el juego veía otro
        // dueño según desde dónde se colocara.
        let miiHex = MiiCharInfo.hex(MiiCharInfo.charInfo(
            de: mii ?? MiiCharInfo.dueno(
                nombre: usuario?.nombre ?? "Jugador 1",
                usuarioID: usuario?.id)))
        guard let descripcion = AmiiboBase.descripcion(
            amiibo: amiibo, titleID: juegoID, miiHex: miiHex)
        else {
            notaAmiibo = "«\(amiibo.nombre)» no tiene ID de "
                + "amiibo: elige uno de la lista o importa tu "
                + ".bin para colocarlo."
            return
        }
        // El código manda, como en la colección: sin esto
        // el botón no decía nada si no se colocaba.
        switch AmiiboBase.colocar(descripcion) {
        case 1:
            notaAmiibo = "«\(amiibo.nombre)» está en el "
                + "soporte y el juego lo lee."
        case 2:
            notaAmiibo = "«\(amiibo.nombre)» queda listo en "
                + "el soporte para cuando el juego lo busque."
        case -1:
            notaAmiibo = "El soporte amiibo del motor no "
                + "está en esta compilación; no se ha "
                + "colocado nada."
        default:
            notaAmiibo = "No se colocó: amiibo tiene que "
                + "estar encendido para este juego desde su "
                + "arranque."
        }
    }

    // Listas de Ajustes del menú una vez
    // (r161-07.4): cuatro arrays literales
    // se reconstruían en cada render de la
    // sección, con el medidor publicando
    // 4/s. Mismos textos, orden y tags.
    private static let botonesMenuRapido = [
        "Inicio del mando", "− y + mantenidos",
        "Ambos (como el original)", "Apagado"]
    private static let tamanosMenu = [
        "Pequeño", "Normal", "Grande"]
    private static let textosMenu = [
        "Pequeño", "Normal", "Grande"]
    private static let aperturasMenu = [
        "Dos menús", "Un menú a la derecha"]

    @ViewBuilder private var ajustesMenu: some View {
        Section("Ajustes del menú") {
            Toggle("Panel en el juego", isOn: $tienda.ajustes.panelEnJuego)
            Toggle("Pestaña de mods", isOn: $tienda.ajustes.pestanaMods)
            Picker("Botón de menú rápido", selection: $tienda.ajustes.botonMenuRapido) {
                ForEach(Self.botonesMenuRapido,
                        id: \.self) {
                    Text($0).tag($0)
                }
            }
            Toggle("Vibración de la app", isOn: $tienda.ajustes.vibracionApp)
            Toggle("Sonidos de menú", isOn: $tienda.ajustes.sonidosMenu)
            Toggle("Movimiento reducido", isOn: $tienda.ajustes.movimientoReducido)
            Picker("Tamaño del menú", selection: $tienda.ajustes.tamanoMenu) {
                ForEach(Self.tamanosMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Picker("Texto del menú", selection: $tienda.ajustes.textoMenu) {
                ForEach(Self.textosMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Picker("Se abre como", selection: $tienda.ajustes.menuAbreComo) {
                ForEach(Self.aperturasMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Toggle("Empezar en pausa", isOn: $tienda.ajustes.empezarPausado)
            Text("Disposición: dos menús, sesión a la izquierda y rápido a la "
                 + "derecha, en una sola pantalla. Tamaño y texto del "
                 + "menú mandan aquí. Sin efecto en iOS todavía: botón "
                 + "de menú rápido, sonidos de menú y «Un menú a la "
                 + "derecha» se guardan y nada los lee aún.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.2
        }
    }
}

import Combine // r133 (06-1): ObservableObject/@Published abajo, no vía SwiftUI
import CryptoKit
import Dispatch // r133 (06-1): DispatchQueue abajo
import Foundation // r133 (06-1): NotificationCenter/NSLock/Data abajo
import SwiftUI
import UIKit

/// Peanuts Native para iOS: traducción del original 0.2.3-1, en español.
/// El motor (engine/host + NVN sobre Metal de nxnative/DmIOS) se enlaza en la
/// fase del motor; esta app es el menú y la funcionalidad: setup, biblioteca
/// escaneada de la carpeta del jugador, página de juego, ajustes, importar y
/// menú en el juego. Nada se finge: sin motor no se construye ni se juega.
@main
struct PeanutsIOSApp: App {
    @StateObject private var tienda = Tienda()
    /// Para el distintivo de Biblioteca cuando una
    /// construcción espera el permiso del kit (r92):
    /// en Importar/Ajustes no había señal ninguna y la
    /// cola quedaba parada sin que se viera.
    @ObservedObject private var constructor =
        ConstructorJuego.compartido
    @State private var preguntandoQuienJuega = false
    @State private var quienJuegaPreguntado = false
    @State private var pestanaInicial: String?
    /// Aviso de migración esperando a que el aviso
    /// global quede libre: si ya había uno al arrancar,
    /// el de la migración se perdía (r35/r38 nombrado).
    @State private var avisoMigracionPendiente: String?
    @Environment(\.scenePhase) private var faseEscena
    @Environment(\.accessibilityReduceMotion)
    private var movimientoReducidoSistema

    /// r218 (01-1): SwiftUI puede instanciar el App más de
    /// una vez en el proceso y registrar el mismo BGTask
    /// otra vez no es idempotente en BGTaskScheduler: una
    /// sola vez por proceso, como exige el registro.
    private static var tareaFondoRegistrada = false
    /// r218 (01-2): aviso de migración ya enseñado en este
    /// proceso; la .task de la raíz puede relanzarse al
    /// reaparecer la escena y lo repetía entero.
    private static var migracionAvisada = false

    init() {
        // BGTask del feed de kits: se registra antes de que la app
        // termine de arrancar, como exige BGTaskScheduler. Solo
        // actúa si el jugador permitió buscar kits (FeedKits).
        if !Self.tareaFondoRegistrada {
            // r241 (05-1): la marca sigue el resultado y
            // registrarTareaFondo intenta una sola vez por
            // proceso; otro init ya lanzada la app no
            // vuelve a registrar (fuera de la ventana de
            // arranque BGTask lanza excepción).
            Self.tareaFondoRegistrada =
                FeedKits.registrarTareaFondo()
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if tienda.configuracion.completada {
                    TabView(selection: Binding(
                        get: { pestanaInicial ?? (tienda.ajustes.pantallaInicio == "Importar" ? "Importar" : "Biblioteca") },
                        set: { pestanaInicial = $0 })) {
                        BibliotecaView()
                            .tabItem { Label("Biblioteca", systemImage: "square.grid.2x2") }
                            .badge(constructor.esperandoPermiso
                                   ? "!" : nil)
                            .tag("Biblioteca")
                        ImportarView()
                            .tabItem { Label("Importar", systemImage: "square.and.arrow.down") }
                            .tag("Importar")
                        AjustesView()
                            .tabItem { Label("Ajustes", systemImage: "gearshape") }
                            .tag("Ajustes")
                    }
                } else {
                    // Primera vez: bienvenida y los 5 pasos del original.
                    ConfiguracionInicialView()
                }
            }
            .temaFormulario()
            .environmentObject(tienda)
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication
                    .didReceiveMemoryWarningNotification)
                .receive(on: RunLoop.main)) { _ in
                // r107-17: en la raiz, no solo en VentanaJuego:
                // el pico fuera de partida es construyendo un
                // juego (packer+traductor) y ahi nadie soltaba
                // presion ni lo anotaba. Solo al log y soltar
                // el asignador, sin bloquear (r102 01-7/10-6).
                // r243 (01-1): soltar primero (asignador y
                // cachés de búsqueda, funciones puras) y anotar
                // después: el fprintf al log es E/S de disco en
                // el hilo principal justo bajo presión, y las
                // cachés Swift quedaban residentes.
                PuenteMotor.soltarPresionMemoria()
                JuegoCatalogo.soltarCachesBusqueda()
                // r243-07.1: también las cachés
                // puras de Ajustes/Biblioteca.
                AjustesView.soltarCachesPresion()
                BibliotecaView.soltarCachesPresion()
                // r243 (05-2): y las de mod kits.
                ModKits.soltarCachesPresion()
                // r243 (06-3): y las de mods/trucos.
                ModsYTrucosAplicados.soltarCachesPresion()
                // r249 (10-4): y las de controles y
                // amiibo (miniaturas/fotos NSCache y
                // derivados puros), que el aviso no
                // soltaba; la nota al log va la última
                // de verdad: estaba en medio y su E/S
                // de disco corría antes de soltar las
                // cachés de Ajustes/Biblioteca/kits.
                GeometriaTactil.soltarCachesPresion()
                AmiiboBase.soltarCachesPresion()
                // r287 (09-1): y las de Local y
                // overlays del pack, puras igual.
                LocalRed.soltarCachesPresion()
                RutasJuego.soltarCachesPresion()
                "aviso de presión de memoria de iOS"
                    .withCString { pn_arranque_nota($0) }
            }
            .onAppear {
                // La pantalla de inicio se fija al arrancar:
                // antes el get leía pantallaInicio en vivo y
                // cambiarla en Ajustes cambiaba la pestaña
                // de debajo al momento si aún no se había
                // tocado ninguna, en vez de en el próximo
                // arranque (r35).
                if pestanaInicial == nil {
                    pestanaInicial =
                        tienda.ajustes.pantallaInicio == "Importar"
                        ? "Importar" : "Biblioteca"
                }
                // El onChange de abajo no corre al nacer:
                // un «construyendo» restaurado (o un juego
                // ya en marcha) dejaba el autobloqueo
                // puesto hasta el primer cambio de estado.
                // «Mantener pantalla encendida preparando»
                // manda: apagado, construir/escanear ya no
                // desactiva el autobloqueo (r72; antes el
                // interruptor no lo leía nadie y la nota lo
                // daba por sin efecto mientras siempre
                // estaba encendido).
                UIApplication.shared.isIdleTimerDisabled =
                    tienda.ajustes.pantallaEncendidaPreparando
                    && (tienda.escaneando
                        // Del resumen cacheado
                        // (r185-07.1): contains
                        // escaneaba la biblioteca
                        // (10 000) en cada render
                        // de la raíz. Mismo
                        // autobloqueo.
                        || tienda.hayConstruyendoBiblioteca)
                    || ArranqueJuego.juegoEnMarchaID != nil
            }
            .onChange(of: tienda.aviso) { _, ahora in
                if ahora == nil,
                   let pendiente = avisoMigracionPendiente {
                    avisoMigracionPendiente = nil
                    Self.migracionAvisada = true // r218 (01-2)
                    tienda.aviso = pendiente
                }
            }
            .onChange(of: tienda.configuracion.completada) {
                _, completada in
                // Completar el asistente en este mismo
                // proceso también pregunta quién juega:
                // antes solo se programaba en el .task de
                // arranque y el primer juego salía con el
                // usuario anterior hasta reabrir la app
                // (r35). Una vez por proceso: reabrir el
                // asistente desde Ajustes no repregunta.
                if completada, !quienJuegaPreguntado,
                   tienda.superficie.preguntarQuienJuega,
                   tienda.superficie.usuarios.count > 1 {
                    quienJuegaPreguntado = true
                    preguntandoQuienJuega = true
                }
            }
            .transaction { transaccion in
                // «Movimiento reducido»: sin animaciones de la
                // app. También manda el del sistema (r86):
                // con el de iOS encendido y el de la app
                // apagado, el salto del raíl de letras seguía
                // animado contra lo que el jugador pidió.
                if tienda.ajustes.movimientoReducido
                    || movimientoReducidoSistema {
                    transaccion.animation = nil
                }
            }
            // Autobloqueo: durante el primer pack (construir
            // puede tardar minutos sin tocar la pantalla) y
            // el escaneo, la pantalla no se apaga ni la app
            // se suspende a medias; en juego manda front_ios
            // y aquí no se le quita. Al terminar vuelve el
            // autobloqueo de siempre en los menús.
            .onChange(of: (tienda.ajustes
                          .pantallaEncendidaPreparando
                      && (tienda.escaneando
                          // Como arriba
                          // (r185-07.1).
                          || tienda.hayConstruyendoBiblioteca))
                      // r104 (01-10): al terminar el juego también
                      // se reevalúa el autobloqueo.
                      || ArranqueJuego.juegoEnMarchaID != nil) {
                _, trabajando in
                UIApplication.shared.isIdleTimerDisabled =
                    trabajando
                    || ArranqueJuego.juegoEnMarchaID != nil
            }
            .onChange(of: faseEscena) { _, nueva in
                // Al pasar a segundo plano, el estado se escribe ya,
                // sin esperar a la pausa del guardado normal.
                if nueva == .background {
                    tienda.guardarEstadoAhora()
                    FeedKits.programarTareaFondo()
                }
            }
            .task {
                // packs/saves visibles en Archivos + migración.
                // Sus avisos se enseñan aquí, una vez al
                // arrancar: los cuatro llamadores los
                // descartaban y una migración a medias (la
                // copia vieja quedaba en datos internos, o
                // no se pudo mover) no se decía nunca.
                let avisosMigracion =
                    RutasJuego.prepararCarpetasVisibles()
                // r218 (01-2): preparar es idempotente y
                // devuelve los mismos avisos en cada
                // relanzamiento de la .task; enseñarlos
                // una vez por proceso, como dice arriba.
                if !avisosMigracion.isEmpty,
                   !Self.migracionAvisada {
                    let texto = avisosMigracion.prefix(3)
                        .joined(separator: " ")
                        + (avisosMigracion.count > 3
                           ? " Y " + textoCantidad(
                               avisosMigracion.count - 3,
                               "aviso", "avisos")
                             + " más de la migración a Archivos."
                           : "")
                    if tienda.aviso == nil {
                        Self.migracionAvisada = true // r218 (01-2)
                        tienda.aviso = texto
                    } else {
                        avisoMigracionPendiente = texto
                    }
                }
                fijarConfianzaKits()
                // «¿Quién juega?» y el escaneo, antes de
                // esperar a la red: la comprobación del feed
                // puede tardar segundos y en ese hueco se
                // podía arrancar un juego con el usuario
                // anterior (su partida, no la de quien iba a
                // elegir) y la hoja ya no llegaba, porque el
                // proceso queda comprometido con ese juego.
                tienda.escanearSiHaceFalta()
                // r137 (01-3): sin la guarda, un .task relanzado
                // (la vista reaparece) repreguntaba «¿Quién juega?»
                // pese al «una vez por proceso» del onChange.
                if tienda.configuracion.completada,
                   !quienJuegaPreguntado,
                   tienda.superficie.preguntarQuienJuega,
                   tienda.superficie.usuarios.count > 1 {
                    quienJuegaPreguntado = true
                    preguntandoQuienJuega = true
                }
                // Feed de kits: solo si el jugador lo permitió, una
                // vez al día y en Wi-Fi (FeedKits lo comprueba).
                await FeedKits.comprobarSiToca()
            }
            // Sheet y alerta cuelgan del mismo Group: si el
            // aviso global llega con «¿Quién juega?» abierto,
            // SwiftUI puede no presentar la alerta. El sheet
            // espera a que no haya aviso y aparece al cerrarlo.
            .sheet(isPresented: Binding(
                get: { preguntandoQuienJuega && tienda.aviso == nil },
                set: { presentado in
                    // Solo el cierre de verdad apaga la
                    // pregunta: si un aviso llega con la hoja
                    // abierta, el get pasa a false y SwiftUI
                    // llama aquí — apagarla perdía «¿Quién
                    // juega?» y quedaba el usuario anterior
                    // sin elegir (r34). Con aviso presente la
                    // hoja espera y vuelve al cerrarlo.
                    if !presentado, tienda.aviso == nil {
                        preguntandoQuienJuega = false
                    }
                })) {
                QuienJuegaView().environmentObject(tienda)
            }
            // Un solo aviso para toda la app: un fallo al registrar
            // claves, firmware o carpeta se ve estés donde estés,
            // nunca queda silencioso en otra pestaña.
            .alert("Peanuts Native", isPresented: Binding(
                        get: { tienda.aviso != nil },
                        set: { if !$0 { tienda.aviso = nil } })) {
                Button("Vale", role: .cancel) {}
            } message: { Text(tienda.aviso ?? "") }
        }
    }

    /// Al arrancar: la confianza guardada entera (claves raíz
    /// del bundle `root_keys.toml` más delegaciones y
    /// revocaciones del feed), como la reaplica cada juicio.
    /// Antes solo se fijaban las raíces con delegaciones y
    /// revocaciones a nil, y eso las limpia en memoria: si
    /// esta tarea corría tras una sincronización concurrente
    /// (tarea de fondo, o importar un kit mientras la
    /// migración de carpetas tardaba), las revocaciones
    /// quedaban borradas hasta la próxima reaplicación y un
    /// kit revocado podía salir de confianza. Si la guardada
    /// no se puede leer no se aplica nada (tier 2, pide el
    /// «sí», como sin claves raíz en el original) en vez de
    /// limpiar las revocaciones fijando solo las raíces.
    private func fijarConfianzaKits() {
        // Sin claves raíz en el bundle no se toca nada,
        // como antes: aplicar con todo a nil limpiaría
        // una confianza concurrente sin dar ninguna.
        guard Bundle.main.url(forResource: "root_keys",
                              withExtension: "toml") != nil
        else { return }
        _ = try? FeedKits.aplicarConfianzaGuardada()
    }
}

/// Estado guardado en un JSON propio en el contenedor (LiveContainer), como
/// pide la auditoría: biblioteca encontrada, ajustes por juego y ajustes de
/// la app. El setup va aparte en UserDefaults con sus bookmarks.
private struct EstadoGuardado: Codable {
    var biblioteca: [JuegoBiblioteca] = []
    var ajustes = AjustesApp()
    var superficie = EstadoSuperficie()
    /// IDs no detectados en el último escaneo (huérfanos ocultos,
    /// como los «hidden» del original): se conservan con sus ajustes
    /// hasta que el jugador los muestra y los quita, o reaparecen.
    var huerfanos: [String] = []

    init() {}
    init(biblioteca: [JuegoBiblioteca], ajustes: AjustesApp,
         superficie: EstadoSuperficie, huerfanos: [String] = []) {
        self.biblioteca = biblioteca; self.ajustes = ajustes
        self.superficie = superficie; self.huerfanos = huerfanos
    }
    // Solo el tipo del contenedor, sin leer el
    // contenido (r220-07.4, abajo).
    private struct SoloLista: Decodable {
        init(from decoder: Decoder) throws {
            _ = try decoder.unkeyedContainer()
        }
    }
    private struct SoloObjeto: Decodable {
        private enum Claves: CodingKey {}
        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: Claves.self)
        }
    }

    // Tolerante: un JSON de una tanda anterior no debe perder la biblioteca.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Presente pero de otro tipo de contenedor
        // no es «ausente» (r220-07.4): una biblioteca
        // guardada como objeto/cadena por otra
        // versión leía como biblioteca vacía, el
        // estado «decodificaba» y al guardar esa
        // copia vacía pisaba también el .bak bueno.
        // Lanzando, cargarEstado manda el .bak y el
        // principal queda en .roto; ausente o null
        // sigue siendo el estado viejo sin la clave.
        for clave in [CodingKeys.biblioteca, .huerfanos]
        where c.contains(clave)
            && !((try? c.decodeNil(forKey: clave)) ?? false) {
            _ = try c.decode(SoloLista.self, forKey: clave)
        }
        for clave in [CodingKeys.ajustes, .superficie]
        where c.contains(clave)
            && !((try? c.decodeNil(forKey: clave)) ?? false) {
            _ = try c.decode(SoloObjeto.self, forKey: clave)
        }
        // Topes de filas: el JSON ya tiene tope de bytes,
        // pero 64 MiB de filas mínimas son cientos de miles
        // de juegos que congelaban la biblioteca y hacían
        // cada guardado carísimo. 10k va muy por encima de
        // una biblioteca real.
        // Sin ids repetidos ni vacíos, como el catálogo:
        // el id es la identidad de las tarjetas y la
        // clave de packs/saves, y un duplicado guardado
        // (estado editado/importado) pisaba filas y
        // ajustes entre copias. Dedup antes de recortar,
        // la primera copia manda como en la fusión del
        // escaneo (r32).
        biblioteca = Array(sinDuplicados(
            c.decodeListaTolerante(
                JuegoBiblioteca.self, forKey: .biblioteca)
                .filter { !$0.id.isEmpty })
            .prefix(10_000))
        // r283 (06-1): ajustes presente manda su juicio
        // ({} sin claves lanza, ver AjustesApp) en vez de
        // caer a defectos con decodeTolerante y ganar al
        // .bak; ausente/null sigue siendo el estado viejo
        // sin ajustes. Como la superficie de r262 (06-4).
        if c.contains(.ajustes),
           !((try? c.decodeNil(forKey: .ajustes))
             ?? false) {
            ajustes = try c.decode(
                AjustesApp.self, forKey: .ajustes)
        } else {
            ajustes = AjustesApp()
        }
        // r262 (06-4): superficie presente manda
        // su juicio ({} sin claves lanza, ver
        // EstadoSuperficie) en vez de caer a
        // defectos con decodeTolerante y ganar
        // al .bak; ausente/null sigue siendo el
        // estado viejo sin superficie. Y un
        // estado sin ninguna clave conocida ({})
        // tampoco es un estado que esta app
        // escriba: lanza y manda el .bak. Una
        // biblioteca [] explícita sí vale.
        if c.contains(.superficie),
           !((try? c.decodeNil(forKey: .superficie))
             ?? false) {
            superficie = try c.decode(
                EstadoSuperficie.self, forKey: .superficie)
        } else {
            superficie = EstadoSuperficie()
        }
        guard [CodingKeys.biblioteca, .ajustes,
               .superficie, .huerfanos].contains(where: {
            c.contains($0)
                && !((try? c.decodeNil(forKey: $0))
                     ?? false)
        }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "estado sin claves"))
        }
        // Ids con el mismo tope que titleID
        // (r219-07.2): sin él, 10 000 huérfanos de
        // KiB en un estado artesanal se retenían,
        // hasheaban y re-codificaban en cada guardado
        // aunque ningún juego puede tener ese id.
        huerfanos = Array(sinDuplicados(
            c.decodeListaTolerante(
                String.self, forKey: .huerfanos)
                .filter {
                    !$0.isEmpty
                        && $0.utf8.prefix(1025).count <= 1024
                        && rutaRelativaSegura($0) == $0
                }
                // El title ID de la biblioteca se
                // normaliza a mayúsculas al
                // decodificar y el huérfano no
                // (r220-07.2): un estado viejo con
                // ids en minúsculas perdía el
                // huérfano en la intersección con
                // la biblioteca y el juego oculto
                // reaparecía visible. Misma regla
                // que JuegoCatalogo, antes de
                // deduplicar.
                .map { id in
                    id.utf8.count == 16
                        && id.utf8.allSatisfy({
                            (48...57).contains($0)
                                || (65...70).contains($0)
                                || (97...102).contains($0)
                        }) ? id.uppercased() : id
                })
            .prefix(10_000))
    }
}

/// Huella del último estado escrito bien, compartida entre
/// el hilo principal y la cola de guardado.
private final class CajaHuellaEstado: @unchecked Sendable {
    private let cerrojo = NSLock()
    private var valor: String?
    var huella: String? {
        get {
            cerrojo.lock()
            defer { cerrojo.unlock() }
            return valor
        }
        set {
            cerrojo.lock()
            valor = newValue
            cerrojo.unlock()
        }
    }
}

/// Estado de la app.
@MainActor
final class Tienda: ObservableObject {
    /// La tienda viva de la app, si ya existe: el constructor y el
    /// arranque del juego la usan para sincronizar la biblioteca y
    /// guardar el estado sin que cada vista tenga que pasársela.
    private(set) static weak var compartida: Tienda?

    /// Catálogo completo de perfiles (Acerca de › Juegos).
    let catalogoCompleto: [JuegoCatalogo]
    // Hay/versión de nuevos y companion
    // del catálogo, una vez (r183-07.6):
    // el catálogo no cambia en el
    // proceso y la vista lo reescaneaba
    // (282) en cada tecla de búsqueda
    // para los chips. Mismos valores:
    // hay si alguno, versión la del
    // primer nuevo o «0.2.3».
    let hayNuevosCatalogo: Bool
    let hayCompanionCatalogo: Bool
    let versionNuevosCatalogo: String
    /// Solo los juegos encontrados en la carpeta del jugador.
    @Published var biblioteca: [JuegoBiblioteca] = [] {
        didSet {
            // Generación para los
            // ausentes del índice
            // (r182-07.2, abajo).
            generacionBiblioteca += 1
            guardarEstado()
        }
    }
    /// Índice id→posición validado (r181-07.1):
    /// AreaBase y el Binding de ajustes
    /// reescaneaban la biblioteca (hasta
    /// 10 000) en cada render y en cada
    /// acceso a `ajustes.`. La posición
    /// guardada solo vale si sigue trayendo
    /// ese id; si un reescaneo reordenó o
    /// quitó el juego se reescanea una vez
    /// y se actualiza. Mismo juego y mismo
    /// nil si ya no está (la biblioteca no
    /// trae ids repetidos).
    private var indiceJuegoPorID: [String: Int] = [:]
    // Ausentes cacheados por
    // generación (r182-07.2): el
    // catálogo pregunta por fila
    // (282) y casi todas no están;
    // sin esto cada fila ausente
    // reescaneaba los 10 000 en cada
    // render. Cualquier cambio de
    // biblioteca sube la generación
    // y los ausentes se rejuzgan una
    // vez. Mismo nil.
    private var generacionBiblioteca = 0
    private var ausentesIndice: Set<String> = []
    private var generacionAusentes = -1
    @Published var ajustes = AjustesApp() { didSet { guardarEstado() } }
    // Generación de superficie y
    // cachés por ella (r183-07.3,
    // r183-07.9): conteos amiibo y de
    // mods se reconstruían por render/
    // tecla aunque solo cambian con la
    // superficie. Cualquier cambio de
    // superficie sube la generación y
    // se rejuzgan una vez. Mismos
    // conteos.
    private var generacionSuperficie = 0
    private var conteosAmiiboCache:
        (generacion: Int, conteos: [String: Int])?
    private var conteosModsCache:
        (generacion: Int, conteos: [String: Int])?
    // Ids «De la lista» por superficie
    // (r184-07.3): la colección escaneaba
    // los hasta 10 000 amiibo en cada
    // render y tecla solo para marcar
    // «tuyo» en las 120 filas pintadas.
    // Mismo conjunto de ids válidos.
    private var idsAmiiboDeListaCache:
        (generacion: Int, ids: Set<String>)?
    // Resumen de biblioteca por
    // generación (r183-07.2, r183-07.10):
    // amiibo encendido en algún sitio,
    // listos, tiempo e informes se
    // escaneaban (10 000) por render/
    // tecla de amiibo/Ajustes. Solo
    // cambian con la biblioteca, cuya
    // generación ya sube en su didSet.
    // Mismos valores.
    private var resumenBibliotecaCache: (
        generacion: Int, amiiboEncendido: Bool,
        listos: Int, segundos: Int,
        juegosConTiempo: Int, informes: Int,
        indicesInformes: [Int],
        hayConstruyendo: Bool)?
    // Texto de búsqueda de «Mis informes»
    // perezoso por generación (r184-07.1):
    // el buscador unía nombre e informe
    // de hasta 10 000 juegos (~2,6 MB)
    // en cada tecla; no va en el resumen
    // porque este se pide sin buscar.
    // Mismo texto de conteo.
    private var textoInformesCache:
        (generacion: Int, texto: String)?
    /// Editor táctil, usuarios/Miis, amiibo, partidas, mods/trucos y Local.
    @Published var superficie = EstadoSuperficie() {
        didSet {
            generacionSuperficie += 1
            guardarEstado()
        }
    }
    /// Fotos de usuario elegidas por el jugador, en el contenedor.
    @Published var fotosUsuarios: [String: Data] = [:] {
        didSet {
            // Miniaturas por dueño fuera
            // al sustituir fotos
            // (r182-07.5).
            AmiiboBase.invalidarMiniaturas(
                duenoPrefijo: "foto-usuario")
        }
    }
    /// Foto de fondo del editor táctil, en el contenedor.
    @Published var fotoFondoEditor: Data? {
        didSet {
            AmiiboBase.invalidarMiniaturas(
                duenoPrefijo: "fondo-editor")
        }
    }
    @Published var clavesImportadas = false      // prod.keys propios
    @Published var firmwareImportado = false     // firmware propio
    @Published var escaneando = false
    /// Operación de partidas en curso (r103, 06-1): la
    /// pone Partidas al lanzar su trabajo en segundo
    /// plano para que Usuarios se entere y no deje
    /// borrar/crear usuarios a mitad; la guarda de
    /// verdad sigue siendo
    /// PartidasJuegoView.operacionEnCurso.
    @Published var operacionPartidasEnCurso = false
    @Published var errorEscaneo: String?
    /// Aviso no fatal del escaneo (subcarpetas ilegibles): el escaneo
    /// vale, pero esos juegos no aparecen y se dice por qué.
    @Published var avisoEscaneo: String?
    /// Huérfanos del último escaneo: ocultos tras su interruptor en
    /// la biblioteca, con sus ajustes intactos.
    @Published var idsHuerfanos: Set<String> = [] { didSet { guardarEstado() } }
    @Published var ultimoEscaneo: Date?
    /// Carátulas reales leídas de la carpeta, por title ID. Solo en memoria.
    @Published var caratulas: [String: Data] = [:] {
        didSet {
            AmiiboBase.invalidarMiniaturas(
                duenoPrefijo: "caratula")
        }
    }
    /// Carátulas elegidas a mano: ganan a las de la carpeta y sobreviven
    /// al reescaneo y al reinicio (archivos en el contenedor, no en el JSON).
    private var caratulasPropias: [String: Data] = [:]
    /// Aviso veraz para diálogos (errores de selector, etc.).
    /// Un segundo aviso con el primero aún en pantalla se
    /// añade debajo en vez de pisarlo: el de antes se
    /// perdía sin leerse (r87 nombrado; p. ej. el nombre
    /// rechazado al salir con otra alerta puesta). El
    /// mismo texto repetido no se duplica.
    @Published var aviso: String? {
        didSet {
            if let antes = oldValue, let nuevo = aviso,
               nuevo != antes, !antes.contains(nuevo),
               !nuevo.contains(antes) {
                aviso = antes + "\n\n" + nuevo
            }
        }
    }

    /// Setup en 4 pasos; se guarda en cada cambio para no volver a salir
    /// una vez completado o saltado, y para reanudar en el paso que iba.
    @Published var configuracion = ConfiguracionInicial() {
        didSet { guardarConfiguracion() }
    }

    private static let claveConfiguracion = "peanuts.configuracionInicial.v1"
    /// Tope de la configuración guardada (r219-07.1):
    /// tres bookmarks de ≤1 MiB en base64 y tres nombres
    /// acotados caben de sobra; sin tope, una preferencia
    /// restaurada de decenas de MiB se escaneaba,
    /// decodificaba y se copiaba a `.roto` en cada
    /// arranque, como el estado ya evita con maxEstado.
    private static let maxConfiguracion = 8 << 20
    private var cargando = true
    /// Acceso de seguridad de la carpeta de juegos abierto
    /// para jugar (r220 01-1): uno solo, ligado al bookmark
    /// vigente, como accesoClaves en VentanaJuego.
    private var accesoCarpetaJuegos: (marca: Data, url: URL)?
    private var tareaEscaneo: Task<Void, Never>?
    private var banderaEscaneo: BanderaCancelacionEscaneo?
    /// Generación del escaneo vivo: el cancelado no debe
    /// apagar «escaneando» del que lo sustituyó.
    private var generacionEscaneo = 0

    init() {
        catalogoCompleto = Catalogo.cargar()
        // Una vez (r183-07.6, arriba).
        var hayNuevos = false
        var hayCompanion = false
        var versionNuevos = "0.2.3"
        for juego in catalogoCompleto {
            if juego.esNuevo, !hayNuevos {
                hayNuevos = true
                versionNuevos =
                    juego.nuevoEn ?? "0.2.3"
            }
            if juego.companion {
                hayCompanion = true
            }
            if hayNuevos, hayCompanion { break }
        }
        hayNuevosCatalogo = hayNuevos
        hayCompanionCatalogo = hayCompanion
        versionNuevosCatalogo = versionNuevos
        // Principal ausente o roto: manda el .bak, como
        // cargarEstado. Antes sin principal el .bak bueno
        // se ignoraba: principal roto cargaba el .bak y
        // se borraba, y al reabrir sin cambios se empezaba
        // de cero perdiendo claves/firmware/carpeta (r74).
        let datosConfig = UserDefaults.standard
            .data(forKey: Self.claveConfiguracion)
        var configuracionRecuperada = false
        if let datosConfig,
           datosConfig.count <= Self.maxConfiguracion,
           !ValorJSON.anidamientoExcesivo(datosConfig),
           let guardada = try? JSONDecoder()
            .decode(ConfiguracionInicial.self, from: datosSinBOM(datosConfig)) {
            configuracion = guardada
        } else if let copia = UserDefaults.standard
            .data(forKey: Self.claveConfiguracion + ".bak"),
                  copia.count <= Self.maxConfiguracion,
                  !ValorJSON.anidamientoExcesivo(copia),
                  let guardada = try? JSONDecoder()
            .decode(ConfiguracionInicial.self, from: datosSinBOM(copia)) {
            configuracion = guardada
            configuracionRecuperada = true
            if let datosConfig {
                // El enorme no se copia a `.roto`
                // (r219-07.1): duplicarlo en
                // preferencias era el daño.
                if datosConfig.count
                    <= Self.maxConfiguracion {
                    UserDefaults.standard.set(
                        datosConfig,
                        forKey: Self.claveConfiguracion
                            + ".roto")
                }
                UserDefaults.standard.removeObject(
                    forKey: Self.claveConfiguracion)
            }
        } else if let datosConfig {
            // JSON que no decodifica: se conserva como .roto en vez
            // de perderlo al guardar la configuración nueva.
            configuracionRecuperada = true
            if datosConfig.count
                <= Self.maxConfiguracion {
                UserDefaults.standard.set(
                    datosConfig,
                    forKey: Self.claveConfiguracion + ".roto")
            }
            UserDefaults.standard.removeObject(
                forKey: Self.claveConfiguracion)
        }
        clavesImportadas = configuracion.clavesImportadas
        firmwareImportado = configuracion.firmwareImportado
        // Lo recuperado vuelve al principal ya (r218-07.1):
        // sin esto cada arranque recuperaba del .bak (o del
        // .roto sin principal) y el principal seguía ausente
        // hasta el primer cambio del asistente; si el .bak
        // se estropeaba entre tanto, lo recuperado se perdía
        // pese a haberse leído bien en cada arranque. El
        // .bak no se pisa: guardarConfiguracion solo lo
        // copia de un principal que decodifica, y el roto ya
        // se apartó arriba.
        if configuracionRecuperada { guardarConfiguracion() }
        if let estado = Self.cargarEstado() {
            // Ids repetidos romperían la identidad de las
            // tarjetas y los ajustes por juego.
            biblioteca = sinDuplicados(estado.biblioteca)
            // El catálogo guardado en cada entrada es una
            // foto de la versión que la escaneó: sin
            // refrescarlo, un juego ya en la biblioteca
            // seguía con el catálogo viejo (sin defecto de
            // fps/variante, plan de aspecto ni modos de
            // r23) hasta el próximo escaneo que lo
            // detectara — y un huérfano listo para jugar o
            // un escaneo con error, para siempre. Manda el
            // catálogo de esta versión; ajustes, archivos
            // y estado de la entrada no se tocan. Sin
            // catálogo en el bundle no se borra nada.
            if !catalogoCompleto.isEmpty {
                let porID = Dictionary(
                    catalogoCompleto.map { ($0.titleID, $0) },
                    uniquingKeysWith: { primero, _ in primero })
                for i in biblioteca.indices {
                    if let perfil = porID[biblioteca[i].id] {
                        biblioteca[i].catalogo = perfil
                        biblioteca[i].tienePerfil = true
                    } else if biblioteca[i].tienePerfil,
                              biblioteca[i].id.count == 16,
                              biblioteca[i].id.allSatisfy(
                                  { $0.isASCII && $0.isHexDigit }) {
                        // Su perfil ya no está en el catálogo
                        // de esta versión: sin esto seguía
                        // «con perfil» para siempre (un
                        // huérfano listo no se reescanea) con
                        // los datos de la foto vieja. Se
                        // conserva el nombre guardado; el
                        // próximo escaneo lo cruza de nuevo.
                        biblioteca[i].tienePerfil = false
                        if biblioteca[i].estado
                            == .versionNoProbada {
                            biblioteca[i].estado = .importado
                        }
                    }
                }
            }
            ajustes = estado.ajustes
            superficie = estado.superficie
            // Sin huérfanos no hay conjunto
            // que montar (r186-07.8): el
            // Set de los hasta 10 000 ids
            // (con su map) se construía al
            // arrancar también en el caso
            // normal sin huérfanos. Mismo
            // conjunto.
            if estado.huerfanos.isEmpty {
                idsHuerfanos = []
            } else {
                var idsBiblioteca: Set<String> = []
                idsBiblioteca.reserveCapacity(
                    biblioteca.count)
                for juego in biblioteca {
                    idsBiblioteca.insert(juego.id)
                }
                idsHuerfanos = Set(estado.huerfanos)
                    .intersection(idsBiblioteca)
            }
        }
        // SetupSteps.needed: con juegos ya listados el
        // asistente no vuelve y queda hecho, salvo reapertura
        // manual desde Ajustes (r77).
        // En init el didSet no corre (r217-07.1): sin
        // guardar a mano abajo, completada solo vivía en
        // memoria y al quitar todos los juegos el
        // asistente volvía como si nunca se hubiera hecho.
        var completadaAutomatica = false
        if !configuracion.completada,
           !configuracion.reabiertaManual,
           !biblioteca.isEmpty {
            configuracion.completada = true
            completadaAutomatica = true
        }
        caratulasPropias = Self.cargarCaratulasPropias()
        caratulas = caratulasPropias
        // Fotos de ids remapeados al decodificar
        // (r103, 06-9): renombrar el archivo al id
        // nuevo antes de cargarlas; si no se puede,
        // tieneFoto deja de fingirla y el huérfano se
        // intenta borrar.
        var huboRemapeoFoto = false
        if !superficie.fotosRemapeadas.isEmpty {
            huboRemapeoFoto = true
            let remapeos = superficie.fotosRemapeadas
            superficie.fotosRemapeadas = []
            for remapeo in remapeos
            where !Self.renombrarFotoUsuario(
                de: remapeo.viejo, a: remapeo.nuevo) {
                if let i = superficie.usuarios.firstIndex(
                    where: { $0.id == remapeo.nuevo }) {
                    superficie.usuarios[i].tieneFoto = false
                }
            }
        }
        fotosUsuarios = Self.cargarFotosUsuarios()
        fotoFondoEditor = Self.cargarFotoFondoEditor()
        cargando = false
        Self.compartida = self
        var idJugadorRegenerado = false
        if !LocalRed.idJugadorValido(superficie.local.idJugador) {
            // Tras cargando=false para que el ID generado se persista.
            // Era «PN-» + 8 hex: no es un PlayerId válido
            // (32 hex) y quedaba guardado como estado
            // falso hasta que Local lo regeneraba.
            // En init el didSet de superficie tampoco
            // corre (r217-07.1): se guarda a mano abajo.
            superficie.local.idJugador = LocalRed.idJugadorNuevo()
            idJugadorRegenerado = true
        }
        if completadaAutomatica { guardarConfiguracion() }
        // El id nuevo tiene que quedar guardado ya
        // (06-9): si no, el próximo arranque remapea
        // otra vez a otro UUID y la foto renombrada
        // queda huérfana con el de esta vez.
        if huboRemapeoFoto || idJugadorRegenerado {
            guardarEstadoAhora()
        }
    }

    func indice(de juego: JuegoBiblioteca) -> Int? {
        biblioteca.firstIndex { $0.id == juego.id }
    }

    /// Quita un huérfano de la biblioteca a mano (el «Remove» del
    /// original): su entrada y sus ajustes se van; ningún archivo
    /// del jugador ni su partida guardada se toca. Si el juego
    /// reaparece en un escaneo, entra como nuevo.
    func quitarDeBiblioteca(id: String) {
        // En marcha no se quita nada (r27): antes la entrada
        // y sus ajustes/mods/copias se iban igual y solo se
        // declaraba el overlay; el proceso queda comprometido
        // con ese juego (un juego por proceso, juegoEnMarchaID
        // no se limpia) y el menú en vivo y TiempoJugado
        // quedaban sin su entrada. Sin distinguir mayúsculas:
        // en APFS «…abc» y «…ABC» son la misma carpeta.
        if let enMarcha = ArranqueJuego.juegoEnMarchaID,
           plegadoAPFS(enMarcha) == plegadoAPFS(id) {
            aviso = "Ese juego está preparado en este proceso: "
                + "no se ha quitado nada. Cierra Peanuts, ábrelo "
                + "de nuevo y quítalo entonces."
            return
        }
        // Con una operación de partidas de este juego en
        // curso tampoco (r104, 06-3): quitarlo borraba
        // sus registros de copias declarando que quedan
        // sin registro en importadas/, pero al terminar
        // la operación su previa automática o la
        // importada en curso se registraba de nuevo para
        // un juego que ya no está, y resucitaba en su
        // lista si reaparecía en un escaneo.
        if PartidasJuegoView.operacionEnCurso,
           let enOperacion = PartidasJuegoView
               .juegoOperacionEnCursoID,
           plegadoAPFS(enOperacion) == plegadoAPFS(id) {
            aviso = "Hay una operación con las partidas de "
                + "ese juego en marcha: no se ha quitado "
                + "nada. Espera a que termine y quítalo "
                + "entonces."
            return
        }
        // Construyendo de verdad tampoco: el constructor
        // sincronizaría su estado sobre una entrada que ya
        // no está y el pack quedaría huérfano sin declarar.
        // Un «construyendo» viejo sin trabajo vivo sí se
        // puede quitar (si no, el huérfano quedaba para
        // siempre tras un cierre a mitad de build).
        // La sonda es por juego y no por estado (r28): un
        // escaneo a mitad de «Construir todo» devolvía a
        // «Falta construir» a los encolados que no son el
        // actual (sincronizar solo restaura el actual) y
        // quitarlos pasaba con su trabajo vivo en la cola.
        let constructor = ConstructorJuego.compartido
        // Por el índice validado, no dos
        // escaneos (r185-07.6): first
        // recorría la biblioteca (10 000)
        // dos veces al quitar. El estado
        // se relee tras la sonda, como
        // antes. Mismo nombre y estado.
        let nombreQuitar = juego(id: id)?
            .catalogo.nombre ?? id
        if constructor.motivoSiYaEnCola(titleID: id,
                                       nombre: nombreQuitar) != nil
            || (juego(id: id)?.estado
                    == .construyendo
                && (constructor.enMarcha
                    || constructor.esperandoPermiso
                    || constructor.enCola > 0)) {
            aviso = "Ese juego se está construyendo: no se ha "
                + "quitado nada. Espera a que termine la "
                + "construcción y quítalo entonces."
            return
        }
        // Lo que quedará en el iPhone se captura antes de
        // quitar registros: sin decirlo, el escenificado, el
        // kit y las copias quedaban huérfanos en silencio
        // (r25-datos) contra el «se quita con sus ajustes».
        // Contadas sin copiar las que
        // casan (r185-07.6): filter
        // materializaba las copias de
        // este juego solo para contarlas.
        // Mismo número.
        var copiasRegistradas = 0
        for copia in superficie.copiasPartida
        where copia.juegoID == id {
            copiasRegistradas += 1
        }
        // Solo el nombre que el feed/importar registra para
        // este juego («<id>-….pnk» o «<id>.pnk»): con
        // contains(id) un id corto o SINID declaraba el kit
        // de otro juego cuyo nombre lo contuviera.
        // Buscado y sus formas una vez
        // (r185-07.5): se subía el id a
        // mayúsculas y se concatenaban
        // «.PNK»/«-» por kit registrado
        // (hasta 1 000) al quitar.
        // Mismo veredicto.
        let buscadoKit = mayusculasASCII(id)
        let buscadoKitPnk = buscadoKit + ".PNK"
        let buscadoKitPrefijo = buscadoKit + "-"
        let kitRegistrado = ajustes.kitsImportados.contains {
            let nombre = URL(fileURLWithPath: $0)
                .lastPathComponent
            let nombreMayus = mayusculasASCII(nombre)
            return nombreMayus.hasSuffix(".PNK")
                && (nombreMayus == buscadoKitPnk
                    || nombreMayus.hasPrefix(buscadoKitPrefijo))
        }
        let idSeguro = PartidasJuegoView.componenteSeguro(id)
        // Otra entrada que solo difiere en mayúsculas
        // comparte carpeta derivada en APFS: borrarla
        // dejaba a la otra sin escenificado/kit instalado.
        // Plegado del id una vez
        // (r185-07.4): se replegaba (con
        // su cerrojo y hash de caché) por
        // juego de la biblioteca (10 000)
        // al quitar. Mismo veredicto.
        let idPlegado = plegadoAPFS(id)
        let comparteCarpeta = biblioteca.contains {
            $0.id != id && plegadoAPFS($0.id) == idPlegado
        }
        // r258 (05-1): el companion instalado vive en
        // packs/peanuts y no se borra al quitar el
        // juego (es soporte del jugador, como el .pnk
        // y las copias), pero tampoco se declaraba:
        // si el juego reaparecía en un escaneo entraba
        // con el panel encendido por defecto y el
        // companion volvía activo aunque sus ajustes
        // —también el «Mostrar» apagado— se hubieran
        // ido con la entrada. Se captura antes de
        // quitar registros y se declara abajo.
        // r260 (05-4): también el archivado, y nil
        // (raíz enlace/sin raíz) no es «no había».
        let companionQueda = CompanionRuntime
            .quedaEnDisco(titleID: id)
        biblioteca.removeAll { $0.id == id }
        idsHuerfanos.remove(id)
        caratulas[id] = nil
        // Lo que el aviso promete («se quita con sus
        // ajustes»): sin esto, mods/trucos/copias/disposición/
        // asignaciones y la carátula propia resucitaban si el
        // juego reaparecía en un escaneo. La partida viva y
        // los archivos del jugador no se tocan.
        superficie.mods.removeAll { $0.juegoID == id }
        superficie.trucos.removeAll { $0.juegoID == id }
        superficie.copiasPartida.removeAll {
            $0.juegoID == id
        }
        superficie.disposicionesPorJuego[id] = nil
        superficie.amiiboPorJuego[id] = nil
        superficie.usuarioPorJuego[id] = nil
        let teniaCaratulaPropia =
            caratulasPropias[id] != nil
        caratulasPropias[id] = nil
        // r255 (05-2): el borrado se vuelca antes de
        // retirar las derivadas de disco, como r252
        // (06-4) con la foto de usuario: morir
        // borrando el escenificado/kit/carátula
        // resucitaba el juego con sus ajustes y
        // registros ya sin lo derivado. Lo que no se
        // deje borrar se sigue declarando abajo.
        guardarEstadoAhora()
        var quedan: [String] = []
        // Carpetas derivadas que sí se borran: su
        // escenificado (root/mods-stage/<id>, root/cheats/<id>,
        // copia derivada de los mods/trucos quitados; la
        // limpieza de sincronizarMods solo corre para un juego
        // de la biblioteca) y el kit instalado
        // (kits-instalados/<id>, expansión regenerable del
        // .pnk o del feed). Con el juego en marcha no se
        // tocan: el motor lee el overlay por ruta. Sin seguir
        // enlaces ni salir de su carpeta: un id guardado con
        // «../» o una carpeta enlazada no borra nada ajeno.
        // Antes, en marcha o con id no seguro el bloque se
        // saltaba entero y en silencio; ahora lo que exista y
        // no se borre se declara en el aviso.
        func borrarDerivada(_ carpeta: URL?, ancestros: [URL],
                            que: String) {
            // Id no seguro: ni construir ni sondear la ruta
            // (antes fileExists miraba fuera de su carpeta
            // con «../» y la declaración dependía de lo que
            // hubiera allí). Se declara en condicional.
            guard idSeguro, let carpeta else {
                quedan.append(que + ", si lo había (su id "
                              + "guardado no es un componente "
                              + "de ruta seguro)")
                return
            }
            guard FileManager.default.fileExists(
                atPath: carpeta.path) else { return }
            if comparteCarpeta {
                quedan.append(que + " (otra entrada de la "
                              + "biblioteca comparte esa carpeta)")
            } else if ancestros.contains(where: {
                PartidasJuegoView.esEnlace($0)
            }) || (try? FileManager.default.removeItem(
                at: carpeta)) == nil {
                quedan.append(que)
            }
        }
        if let base = RutasJuego.base {
            for relativa in ["root/mods-stage", "root/cheats"] {
                let padre = base.appendingPathComponent(
                    relativa, isDirectory: true)
                let carpeta = idSeguro
                    ? padre.appendingPathComponent(
                        id, isDirectory: true) : nil
                borrarDerivada(
                    carpeta,
                    ancestros: [
                        carpeta ?? padre,
                        padre,
                        base.appendingPathComponent(
                            "root", isDirectory: true),
                        base,
                    ],
                    que: "su escenificado de mods/trucos en "
                        + "Application Support")
            }
        } else {
            // Sin carpeta de la app no se puede ni mirar.
            quedan.append("su escenificado de mods/trucos, si "
                          + "lo había (iOS no dio la carpeta de "
                          + "la app)")
        }
        if let soporte = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first {
            let instalados = soporte.appendingPathComponent(
                "kits-instalados", isDirectory: true)
            let carpeta = idSeguro
                ? instalados.appendingPathComponent(
                    id, isDirectory: true) : nil
            borrarDerivada(
                carpeta,
                ancestros: [carpeta ?? instalados, instalados,
                            soporte],
                que: "su kit instalado en kits-instalados")
            // r241 (05-10): el marcador/respaldo de una
            // instalación cortada (FeedKits r239) no se
            // retiraban con el kit: al abrir kits, la
            // recuperación reponía el .bak-<id> como
            // expansión de un juego ya quitado. Solo si
            // la expansión se fue de verdad, sin compartir
            // carpeta con otra entrada y sin enlaces en
            // los ancestros ni en lo que se retira; el
            // .pnk de kits/ queda, como abajo.
            if idSeguro, !comparteCarpeta,
               let carpeta,
               !FileManager.default.fileExists(
                   atPath: carpeta.path),
               !PartidasJuegoView.esEnlace(instalados),
               !PartidasJuegoView.esEnlace(soporte) {
                for nombre in [".pendiente-\(id)",
                               ".bak-\(id)"] {
                    let sitio = instalados
                        .appendingPathComponent(nombre)
                    if !PartidasJuegoView.esEnlace(sitio) {
                        try? FileManager.default
                            .removeItem(at: sitio)
                    }
                }
            }
        } else {
            quedan.append("su kit instalado en "
                          + "kits-instalados, si lo había (iOS "
                          + "no dio la carpeta de la app)")
        }
        if companionQueda != false {
            // r258 (05-1): declarado, como el .pnk y las
            // copias de abajo; quitarlo de verdad es
            // «Quitar companion» en la página del juego
            // si vuelve a aparecer. r260 (05-4): el
            // archivado y el no-mirable también.
            quedan.append(companionQueda == true
                ? "su companion en Archivos › Peanuts "
                    + "› packs › peanuts (activo o "
                    + "archivado), que volverá a "
                    + "mostrarse si el juego reaparece"
                : "su companion, si lo había, en "
                    + "Archivos › Peanuts › packs › "
                    + "peanuts (no se pudo mirar esa "
                    + "carpeta)")
        }
        if kitRegistrado {
            // El .pnk de kits/ no se borra: es un archivo
            // traído por el jugador y puede ser su única
            // copia en la app; queda registrado en
            // Importar y se reusará si el juego reaparece
            // (eso no es un ajuste, es su soporte).
            quedan.append("su kit .pnk registrado en "
                          + "Importar, que se reusará si el "
                          + "juego vuelve a aparecer")
        }
        // Las copias de partida: el registro se va con los
        // ajustes, pero los archivos de importadas/ son
        // partida del jugador y no se borran; quedan en
        // Archivos sin registro en la app, y se dice.
        let carpetaImportadas = idSeguro
            ? RutasJuego.visible?.appendingPathComponent(
                "importadas/\(id)", isDirectory: true)
            : nil
        if copiasRegistradas > 0
            || (carpetaImportadas.map {
                FileManager.default.fileExists(atPath: $0.path)
            } ?? false) {
            quedan.append("sus copias de partida en Archivos "
                          + "› Peanuts › importadas, ya sin "
                          + "registro en la app")
        }
        if teniaCaratulaPropia {
            if let carpeta = Self.carpetaCaratulas {
                let nombreSeguro = Self.nombreBase64Seguro(id)
                let archivo = carpeta.appendingPathComponent(
                    nombreSeguro + ".img")
                if FileManager.default.fileExists(atPath: archivo.path),
                   PartidasJuegoView.esEnlace(carpeta)
                       || !borrarSoloArchivo(archivo) {
                    // Sin decirlo, al reabrir la carátula
                    // propia resucitaba si el juego volvía
                    // a aparecer en un escaneo, contra lo
                    // que promete el aviso de quitar.
                    quedan.append("su carátula propia, que "
                                  + "seguirá si el juego vuelve "
                                  + "a aparecer")
                }
            } else {
                quedan.append("su carátula propia, que seguirá "
                              + "si el juego vuelve a aparecer")
            }
        }
        if !quedan.isEmpty {
            // Sin duplicados (mods-stage y cheats declaran
            // lo mismo) y en una sola frase.
            var vistos: Set<String> = []
            let lista = quedan.filter {
                vistos.insert($0).inserted
            }
            let texto = "El juego se quitó de la biblioteca "
                + "con sus ajustes. Queda en el iPhone: "
                + lista.joined(separator: "; ") + "."
            aviso = aviso.map { $0 + " " + texto } ?? texto
        }
        guardarEstadoAhora()
    }

    /// Posición del juego por id, con el
    /// índice cacheado y validado de arriba
    /// (r181-07.1).
    func indiceJuego(id: String) -> Int? {
        if let i = indiceJuegoPorID[id],
           biblioteca.indices.contains(i),
           biblioteca[i].id == id {
            return i
        }
        if generacionAusentes
            != generacionBiblioteca {
            ausentesIndice = []
            generacionAusentes =
                generacionBiblioteca
        } else if ausentesIndice.contains(id) {
            return nil
        }
        guard let i = biblioteca.firstIndex(
            where: { $0.id == id }) else {
            indiceJuegoPorID.removeValue(forKey: id)
            if ausentesIndice.count >= 4096 {
                ausentesIndice = []
            }
            ausentesIndice.insert(id)
            return nil
        }
        indiceJuegoPorID[id] = i
        return i
    }

    /// El juego por id, sin reescanear la
    /// biblioteca en cada render (r181-07.1).
    func juego(id: String) -> JuegoBiblioteca? {
        indiceJuego(id: id).map { biblioteca[$0] }
    }

    /// Resumen de biblioteca cacheado
    /// por generación (r183-07.2,
    /// r183-07.10, arriba): una pasada
    /// cuando la biblioteca cambia, no
    /// por render/tecla. Mismos valores
    /// que los escaneos de antes.
    private func resumenBiblioteca() -> (
        amiiboEncendido: Bool, listos: Int,
        segundos: Int, juegosConTiempo: Int,
        informes: Int, indicesInformes: [Int],
        hayConstruyendo: Bool) {
        if let cache = resumenBibliotecaCache,
           cache.generacion
               == generacionBiblioteca {
            return (cache.amiiboEncendido,
                    cache.listos, cache.segundos,
                    cache.juegosConTiempo,
                    cache.informes,
                    cache.indicesInformes,
                    cache.hayConstruyendo)
        }
        var amiiboEncendido = false
        var listos = 0
        var segundos = 0
        var juegosConTiempo = 0
        var informes = 0
        // Índices de informes en la misma
        // pasada (r184-07.2): «Mis informes»
        // filtraba los índices de los
        // hasta 10 000 juegos en cada
        // render de su lista. Mismos
        // índices y orden.
        var indicesInformes: [Int] = []
        var hayConstruyendo = false
        for (indice, juego)
            in biblioteca.enumerated() {
            if juego.ajustes.amiiboEleccion
                == true {
                amiiboEncendido = true
            }
            if juego.estaListo { listos += 1 }
            if juego.estado == .construyendo {
                hayConstruyendo = true
            }
            segundos += juego.tiempoJugadoSegundos
            if juego.tiempoJugadoSegundos > 0 {
                juegosConTiempo += 1
            }
            if juego.ajustes
                .informeFuncionamiento != nil {
                informes += 1
                indicesInformes.append(indice)
            }
        }
        resumenBibliotecaCache = (
            generacionBiblioteca, amiiboEncendido,
            listos, segundos, juegosConTiempo,
            informes, indicesInformes,
            hayConstruyendo)
        return (amiiboEncendido, listos, segundos,
                juegosConTiempo, informes,
                indicesInformes, hayConstruyendo)
    }

    /// ¿Algún juego con amiibo encendido
    /// expresamente? (r183-07.2).
    var hayAmiiboEncendidoEnJuegos: Bool {
        resumenBiblioteca().amiiboEncendido
    }

    /// Listos, tiempo total e informes
    /// de la biblioteca (r183-07.10).
    var listosBiblioteca: Int {
        resumenBiblioteca().listos
    }
    var segundosJugadosBiblioteca: Int {
        resumenBiblioteca().segundos
    }
    var juegosConTiempoBiblioteca: Int {
        resumenBiblioteca().juegosConTiempo
    }
    var informesBiblioteca: Int {
        resumenBiblioteca().informes
    }
    /// Índices con informe (r184-07.2).
    var indicesInformesBiblioteca: [Int] {
        resumenBiblioteca().indicesInformes
    }
    /// ¿Alguno construyendo? (r185-07.1).
    var hayConstruyendoBiblioteca: Bool {
        resumenBiblioteca().hayConstruyendo
    }

    /// Listos, segundos y juegos con
    /// tiempo en una sola lectura del
    /// resumen (r186-07.2): la sección
    /// Biblioteca de Ajustes lo pedía
    /// tres veces y tiempoTotal dos, con
    /// su tupla e índices, por render.
    /// Mismos valores.
    var resumenTiempoBiblioteca: (
        listos: Int, segundos: Int,
        juegosConTiempo: Int) {
        let resumen = resumenBiblioteca()
        return (resumen.listos, resumen.segundos,
                resumen.juegosConTiempo)
    }

    /// Conteo y nombres/informes para el
    /// buscador de Ajustes (r184-07.1),
    /// cacheado por generación de
    /// biblioteca y solo si se busca.
    /// Mismo texto que se unía por tecla.
    var textoInformesBusqueda: String {
        if let cache = textoInformesCache,
           cache.generacion
               == generacionBiblioteca {
            return cache.texto
        }
        var sufijo = ""
        var cuantos = 0
        for juego in biblioteca {
            guard let informe = juego.ajustes
                .informeFuncionamiento
            else { continue }
            if cuantos > 0 { sufijo += " " }
            sufijo += juego.catalogo.nombre
            sufijo += " "
            sufijo += informe
            cuantos += 1
        }
        let texto = "(\(cuantos)) " + sufijo
        textoInformesCache = (
            generacionBiblioteca, texto)
        return texto
    }

    /// Ids válidos de amiibo «De la
    /// lista» (r184-07.3), una vez por
    /// superficie. Mismo «tuyo» por fila.
    func idsAmiiboDeLista() -> Set<String> {
        if let cache = idsAmiiboDeListaCache,
           cache.generacion
               == generacionSuperficie {
            return cache.ids
        }
        var ids: Set<String> = []
        for amiibo in superficie.amiibos
        where amiibo.origen == "De la lista" {
            if let id = amiibo.amiiboID,
               AmiiboBase.esHex(id, 16) {
                ids.insert(minusculasASCII(id))
            }
        }
        idsAmiiboDeListaCache = (
            generacionSuperficie, ids)
        return ids
    }

    /// Asignaciones amiibo por id,
    /// contadas una vez por superficie
    /// (r183-07.3): la colección las
    /// recontaba (hasta 10 000) en cada
    /// render y tecla. Sin colección no
    /// hay filas que contar y sin claves
    /// de megas, como antes. Mismos
    /// conteos por fila.
    func conteosAmiibo() -> [String: Int] {
        if let cache = conteosAmiiboCache,
           cache.generacion
               == generacionSuperficie {
            return cache.conteos
        }
        var conteos: [String: Int] = [:]
        if !superficie.amiibos.isEmpty {
            conteos.reserveCapacity(
                superficie.amiiboPorJuego.count)
            for id in superficie
                .amiiboPorJuego.values
            where id.utf8.prefix(129).count
                <= 128 {
                conteos[id, default: 0] += 1
            }
        }
        conteosAmiiboCache = (
            generacionSuperficie, conteos)
        return conteos
    }

    /// Mods añadidos por juego,
    /// contados una vez por superficie
    /// (r183-07.9): el subtítulo de
    /// Mods reducía todos los mods en
    /// cada render de la página.
    /// Mismo conteo.
    func cuentaMods(juegoID: String) -> Int {
        if let cache = conteosModsCache,
           cache.generacion
               == generacionSuperficie {
            return cache.conteos[juegoID] ?? 0
        }
        var conteos: [String: Int] = [:]
        for mod in superficie.mods {
            conteos[mod.juegoID, default: 0] += 1
        }
        conteosModsCache = (
            generacionSuperficie, conteos)
        return conteos[juegoID] ?? 0
    }

    /// Enlace de escritura a los ajustes de un juego, persistido al cambiar.
    func ajustesDeJuego(id: String) -> Binding<AjustesJuego>? {
        guard indiceJuego(id: id) != nil else { return nil }
        // Por id en cada acceso, con la posición
        // validada (r181-07.1): un reescaneo
        // puede reordenar la biblioteca con la
        // página del juego abierta, y un índice
        // sin validar apuntaría a otro juego.
        return Binding(
            get: { [weak self] in
                guard let self,
                      let i = self.indiceJuego(id: id)
                else { return AjustesJuego() }
                return self.biblioteca[i].ajustes
            },
            set: { [weak self] nuevo in
                guard let self,
                      let i = self.indiceJuego(id: id)
                else { return }
                self.biblioteca[i].ajustes = nuevo
            })
    }

    // MARK: Persistencia

    /// Tope del JSON de estado: biblioteca y ajustes de
    /// verdad ocupan KiB; un archivo de gigas en el
    /// contenedor se cargaba entero (y se decodificaba)
    /// en cada arranque y en cada guardado, OOM en bucle.
    /// Si pasa, manda el .bak y el grande queda en .roto.
    private static let maxEstado = 64 << 20

    private static var urlEstado: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("peanuts-estado.json")
    }

    private static func cargarEstado() -> EstadoGuardado? {
        guard let url = urlEstado else { return nil }
        let copia = url.appendingPathExtension("bak")
        // r253 (06-4): morir copiando el .bak dejaba su
        // temporal (.bak.tmp, hasta 64 MiB) junto al
        // estado para siempre si no volvía a guardarse:
        // nadie lo lee (el principal aún era el anterior
        // y el .bak bueno no se tocó hasta el reemplazo)
        // y solo el siguiente guardado lo retiraba. Al
        // cargar, antes de cualquier guardado de esta
        // sesión, se barre como los demás huérfanos;
        // solo archivo/enlace, nunca carpeta plantada.
        borrarSoloArchivo(copia.appendingPathExtension("tmp"))
        if let datos = url.datosSiNoPasaDe(maxEstado),
           !ValorJSON.anidamientoExcesivo(datos),
           let estado = try? JSONDecoder().decode(EstadoGuardado.self, from: datosSinBOM(datos)) {
            return estado
        }
        // Principal ausente o roto: el .bak de la escritura anterior
        // es mejor que empezar de cero y perder biblioteca y ajustes.
        if let datos = copia.datosSiNoPasaDe(maxEstado),
           !ValorJSON.anidamientoExcesivo(datos),
           let estado = try? JSONDecoder().decode(EstadoGuardado.self, from: datosSinBOM(datos)) {
            if FileManager.default.fileExists(atPath: url.path) {
                // El roto se aparta ya: si se quedara, la próxima
                // escritura lo copiaría encima del .bak bueno.
                let roto = url.appendingPathExtension("roto")
                // Solo archivo: una carpeta «.roto» plantada
                // no se borra recursiva al arrancar (r55).
                borrarSoloArchivo(roto)
                try? FileManager.default.moveItem(at: url, to: roto)
            }
            return estado
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // El JSON existe pero no decodifica: se renombra a .roto para
        // no perderlo cuando se guarde el estado nuevo encima.
        let roto = url.appendingPathExtension("roto")
        borrarSoloArchivo(roto)
        try? FileManager.default.moveItem(at: url, to: roto)
        return nil
    }

    private var tareaGuardado: Task<Void, Never>?

    private func guardarEstado() {
        guard !cargando else { return }
        // Pausa breve: mover un slider no debe escribir el JSON en cada tick.
        tareaGuardado?.cancel()
        tareaGuardado = Task { [weak self] in
            // r270 (01-2): sin tolerancia despertaba exacto
            // a los 400 ms tras cada tick de slider, como
            // los sondeos de r266 (01-4); el volcado a
            // segundo plano (guardarEstadoAhora) cancela
            // esta pausa y escribe ya, asi que 100 ms de
            // margen no retrasa ningun guardado debido.
            try? await Task.sleep(
                for: .milliseconds(400),
                tolerance: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            self.escribirEstado()
        }
    }

    /// Escritura inmediata (al pasar a segundo plano): cancela la
    /// escritura en pausa y escribe ya.
    func guardarEstadoAhora() {
        guard !cargando else { return }
        tareaGuardado?.cancel()
        escribirEstado(sincrono: true)
    }

    /// Aviso de guardado fallido ya mostrado: no se repite en
    /// cada tick de un deslizador; se rearma al guardar bien.
    private var avisoGuardadoMostrado = false
    /// Huella del último estado que esta instancia escribió
    /// bien: si el archivo en disco es exactamente eso, ya se
    /// sabe que decodifica y no hay que decodificarlo entero
    /// (hasta 64 MiB) en cada guardado solo para copiarlo al
    /// .bak — en juego se guarda cada 15 s en el hilo
    /// principal. Si difiere (otro proceso, edición a mano),
    /// se decodifica como antes.
    private let ultimaEscrituraBuena = CajaHuellaEstado()
    /// Cola serie del guardado: codificar, hashear y
    /// escribir el estado (hasta 64 MiB) iba en el hilo
    /// principal — cada 15 s en juego y tras cada pausa de
    /// deslizador — y congelaba la interfaz con bibliotecas
    /// o listas grandes. La foto del estado se toma en el
    /// hilo principal; el trabajo pesado va aquí, en orden:
    /// una escritura vieja nunca pisa a una nueva, y
    /// guardarEstadoAhora espera en la misma cola.
    private let colaGuardado = DispatchQueue(
        label: "peanuts.guardado-estado")
    /// Generación del último guardado pedido: el aviso de
    /// uno asíncrono se entrega en el hilo principal y
    /// puede llegar después de que un guardado síncrono
    /// posterior ya haya ido bien (o al revés); sin esto
    /// salía un «no se pudieron guardar» rancio con el
    /// estado ya guardado, o un éxito viejo rearmaba el
    /// aviso tras un fallo nuevo.
    private var generacionGuardado = 0

    // Hex por tabla (r187-07.9): String(format:)
    // por byte de la huella en cada guardado y
    // de la huella SINID en cada escaneo.
    private nonisolated static func huellaEstado(
        _ datos: Data) -> String {
        ModKits.hexMinusculas(SHA256.hash(data: datos))
    }

    /// r243 (01-2): huella del estado en disco por trozos,
    /// sin cargarlo entero (hasta 64 MiB) solo para saber si
    /// es la última escritura buena antes de copiarlo al
    /// .bak; en juego se guarda cada 15 s y el pico era
    /// datos nuevos + anteriores enteros a la vez. nil si no
    /// es archivo regular, pasa del tope o no se puede leer.
    private nonisolated static func huellaEstadoEnDisco(
        _ url: URL, maximo: Int) -> String? {
        guard (try? url.resourceValues(
                  forKeys: [.isRegularFileKey]))?
                  .isRegularFile == true,
              let lector = try? FileHandle(
                  forReadingFrom: url)
        else { return nil }
        defer { try? lector.close() }
        var resumen = SHA256()
        var total = 0
        do {
            while let trozo = try lector.read(
                      upToCount: 1 << 20),
                  !trozo.isEmpty {
                total += trozo.count
                guard total <= maximo else { return nil }
                resumen.update(data: trozo)
            }
        } catch {
            return nil
        }
        return ModKits.hexMinusculas(resumen.finalize())
    }

    /// Id en base64 seguro para nombre de archivo,
    /// en una pasada (r187-07.8): tres
    /// replacingOccurrences reescaneaban y
    /// copiaban el codificado en los seis sitios
    /// de carátulas/fotos. Mismo nombre.
    private static func nombreBase64Seguro(
        _ id: String) -> String {
        let codificado = Data(id.utf8)
            .base64EncodedString()
        var salida: [UInt8] = []
        salida.reserveCapacity(codificado.utf8.count)
        for byte in codificado.utf8 {
            switch byte {
            case 43: salida.append(45)  // + -> -
            case 47: salida.append(95)  // / -> _
            case 61: break              // = fuera
            default: salida.append(byte)
            }
        }
        return String(decoding: salida, as: UTF8.self)
    }

    private func escribirEstado(sincrono: Bool = false) {
        generacionGuardado += 1
        let generacion = generacionGuardado
        guard let url = Self.urlEstado else {
            avisarGuardadoFallido()
            return
        }
        let estado = EstadoGuardado(biblioteca: biblioteca,
                                    ajustes: ajustes,
                                    superficie: superficie,
                                    huerfanos: idsHuerfanos.sorted(by: antesUTF16))
        let caja = ultimaEscrituraBuena
        // nil = guardado bien; "" = fallo genérico; texto =
        // fallo con ese mensaje. Corre en colaGuardado.
        let trabajo: () -> String? = {
        // r286 (01-1): claves ordenadas. Sin sortedKeys
        // los diccionarios de superficie/ajustes salian
        // en orden de hash, distinto en cada arranque:
        // el mismo estado daba otros bytes y la huella
        // de r257/r260 nunca casaba con el principal ya
        // guardado tras reabrir (reescritura y copia
        // .bak en cada primer guardado sin cambios).
        let codificador = JSONEncoder()
        codificador.outputFormatting = [.sortedKeys]
        guard let datos = try? codificador.encode(estado) else {
            return ""
        }
        // Lo que se escribe tiene que poder leerse: un
        // estado mayor que el tope de carga se guardaba
        // «bien» y al reabrir se rechazaba entero y se
        // volvía al .bak viejo. Se conserva el anterior
        // y se avisa, en vez de pisarlo con uno ilegible.
        guard datos.count <= Self.maxEstado else {
            return "Tus ajustes y tu biblioteca ocupan demasiado "
                + "para guardarlos de forma segura, así que se "
                + "conserva la última copia buena. Reduce el "
                + "texto o las listas enormes que hayas pegado; "
                + "lo que cambies ahora puede no estar al "
                + "reabrir la app."
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Copia .bak de lo anterior antes de escribir encima, solo
        // si lo anterior decodifica: un principal roto no debe pisar
        // el último .bak bueno.
        // r217 (01-4): la escritura del .bak iba con try? y el
        // principal se pisaba igual dando el guardado por bueno:
        // la red de rollback quedaba vieja o ausente sin aviso.
        // Ahora se guarda igual (el principal manda) pero se
        // avisa una vez y el siguiente guardado reintenta la
        // copia desde el principal ya escrito.
        var bakFallo = false
        // r243 (01-2): si la huella en disco (por trozos) es
        // la última escritura buena, el .bak se copia de
        // archivo a archivo sin cargar los anteriores; solo
        // si difiere se cargan para comprobar que decodifican,
        // como antes.
        let copia = url.appendingPathExtension("bak")
        // El mismo estado otra vez (r257, 06-3):
        // guardarEstadoAhora se repite sin cambios
        // (interruptores, sincronizaciones, el
        // guardado en juego) y cada vez copiaba el
        // principal al .bak y reescribía el
        // principal idéntico; con el disco justo
        // eso salía como «no se pudieron guardar»
        // estando ya guardado tal cual. Si el
        // principal y el .bak ya son estos bytes,
        // no hay nada que rehacer. Si el .bak aún
        // es el anterior, se sigue el camino de
        // siempre y su copia se reintenta (r217).
        let huellaDatos = Self.huellaEstado(datos)
        // r260 (06-4): r257 solo saltaba si principal
        // y .bak ya eran estos bytes; con el principal
        // ya igual y el .bak viejo se copiaba el .bak
        // y se reescribía el principal idéntico, y si
        // esa reescritura fallaba salía «no se pudo
        // guardar» estando ya guardado. El principal
        // que ya casa no se rehace; el .bak se sigue
        // poniendo al día abajo.
        let principalYaEsta = Self.huellaEstadoEnDisco(
            url, maximo: Self.maxEstado) == huellaDatos
        if principalYaEsta,
           Self.huellaEstadoEnDisco(
               copia, maximo: Self.maxEstado)
               == huellaDatos {
            caja.huella = huellaDatos
            return nil
        }
        if let huella = caja.huella,
           Self.huellaEstadoEnDisco(url, maximo: Self.maxEstado)
               == huella {
            let temporal = copia.appendingPathExtension("tmp")
            do {
                try? FileManager.default.removeItem(
                    at: temporal)
                try FileManager.default.copyItem(
                    at: url, to: temporal)
                if FileManager.default.fileExists(
                       atPath: copia.path) {
                    _ = try FileManager.default
                        .replaceItemAt(
                            copia, withItemAt: temporal)
                } else {
                    try FileManager.default.moveItem(
                        at: temporal, to: copia)
                }
            } catch {
                try? FileManager.default.removeItem(
                    at: temporal)
                bakFallo = true
            }
        } else if let anteriores =
                      url.datosSiNoPasaDe(Self.maxEstado),
                  !ValorJSON.anidamientoExcesivo(anteriores),
                  (try? JSONDecoder().decode(
                      EstadoGuardado.self,
                      from: datosSinBOM(anteriores))) != nil {
            // Atómico sobre el .bak: borrarlo y copiar
            // después perdía la copia buena si la copia
            // fallaba a mitad.
            do {
                try anteriores.write(to: copia, options: .atomic)
            } catch {
                bakFallo = true
            }
        }
        if principalYaEsta {
            // r260 (06-4): solo faltaba el .bak.
            caja.huella = huellaDatos
            return bakFallo
                ? "Tus ajustes y tu biblioteca se guardaron, "
                    + "pero no se pudo dejar la copia de "
                    + "seguridad (.bak): si el archivo principal "
                    + "se daña, puede perderse el estado. "
                    + "Comprueba que queda espacio libre."
                : nil
        }
        do {
            try datos.write(to: url, options: .atomic)
            caja.huella = huellaDatos // r257 (06-3): la de arriba
            return bakFallo
                ? "Tus ajustes y tu biblioteca se guardaron, "
                    + "pero no se pudo dejar la copia de "
                    + "seguridad (.bak): si el archivo principal "
                    + "se daña, puede perderse el estado. "
                    + "Comprueba que queda espacio libre."
                : nil
        } catch {
            // Sin esto la UI enseñaba ajustes «guardados» que
            // al reabrir no estaban (disco lleno, contenedor
            // de LiveContainer sin permiso…).
            return ""
        }
        }
        if sincrono {
            terminarGuardado(colaGuardado.sync(execute: trabajo))
        } else {
            colaGuardado.async { [weak self] in
                let mensaje = trabajo()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              generacion
                                  == self.generacionGuardado
                        else { return }
                        self.terminarGuardado(mensaje)
                    }
                }
            }
        }
    }

    private func terminarGuardado(_ mensaje: String?) {
        if let mensaje {
            avisarGuardadoFallido(
                mensaje.isEmpty ? nil : mensaje)
        } else {
            avisoGuardadoMostrado = false
        }
    }

    private func avisarGuardadoFallido(_ mensaje: String? = nil) {
        // Sin exigir aviso libre: con otro aviso en
        // pantalla el fallo de guardado se descartaba y
        // solo reintentaba en el siguiente fallo (r87);
        // ahora se añade debajo del que haya (r90).
        guard !avisoGuardadoMostrado else { return }
        avisoGuardadoMostrado = true
        aviso = mensaje ?? "No se pudieron guardar tus ajustes y tu biblioteca "
            + "en el iPhone. Comprueba que queda espacio libre; "
            + "lo que cambies ahora puede no estar al reabrir la app."
    }

    private func guardarConfiguracion() {
        if let datos = try? JSONEncoder().encode(configuracion) {
            // Copia .bak de la anterior solo si decodifica:
            // un principal roto en marcha pisaba el .bak
            // bueno al primer cambio (r74).
            if let anterior = UserDefaults.standard
                .data(forKey: Self.claveConfiguracion),
               anterior.count <= Self.maxConfiguracion,
               !ValorJSON.anidamientoExcesivo(anterior),
               (try? JSONDecoder().decode(
                   ConfiguracionInicial.self,
                   from: datosSinBOM(anterior))) != nil {
                UserDefaults.standard.set(
                    anterior, forKey: Self.claveConfiguracion + ".bak")
            }
            UserDefaults.standard.set(datos, forKey: Self.claveConfiguracion)
        }
        clavesImportadas = configuracion.clavesImportadas
        firmwareImportado = configuracion.firmwareImportado
    }

    // MARK: Arranque y constructor

    /// El juego arrancó de verdad: ultimoJugado = ahora y estado a
    /// disco ya (el proceso puede no volver a la biblioteca).
    func registrarArranque(juegoID: String) {
        // Por el índice validado
        // (r185-07.3), sin escanear la
        // biblioteca (10 000) al arrancar
        // cada juego. Mismo juego.
        if let i = indiceJuego(id: juegoID) {
            biblioteca[i].ultimoJugado = Date()
        }
        guardarEstadoAhora()
    }

    /// Refleja el estado del constructor en la biblioteca: listo
    /// solo si el pack está de verdad en Documents (pack.tsv +
    /// main.patched.bin) o el constructor dice listo; en marcha o
    /// en cola = construyendo; error/cancelado vuelven a falta
    /// construir salvo que el pack ya esté. Sin cambios no se toca
    /// la biblioteca (el sondeo del constructor llama cada 500 ms).
    func sincronizarEstadoConstructor(titleID: String,
                                      estado: ConstructorJuego.Estado) {
        // Por el índice validado
        // (r185-07.2): el sondeo llama
        // cada 500 ms y firstIndex
        // escaneaba la biblioteca
        // (10 000) en cada llamada.
        // Mismo juego y mismo nil.
        guard let i = indiceJuego(id: titleID)
        else { return }
        // packListo solo donde manda
        // (r185-07.7): sondeaba dos
        // archivos del pack cada 500 ms
        // también en listo/en marcha/en
        // cola, donde el veredicto no se
        // leía. Mismo estado.
        let nuevo: EstadoJuego?
        switch estado {
        case .listo:
            nuevo = .listo
        case .enMarcha, .enCola, .esperandoPermisoKit:
            nuevo = .construyendo
        case .error:
            nuevo = RutasJuego.packListo(titleID: titleID)
                ? .listo : .error
        case .cancelado:
            nuevo = RutasJuego.packListo(titleID: titleID)
                ? .listo : .importado
        case .sinTrabajo, .noEnlazado:
            nuevo = RutasJuego.packListo(titleID: titleID)
                ? .listo : nil
        }
        if let nuevo, biblioteca[i].estado != nuevo {
            biblioteca[i].estado = nuevo
        }
    }

    /// La partida viva de una entrada SINID retirada pasa
    /// al title ID: antes solo pasaban mods/trucos/copias
    /// registrados y la viva (base antigua, por usuario y
    /// de dispositivo) quedaba en saves/SINID-…, invisible
    /// para el juego ya identificado. Solo patrones
    /// conocidos, sin enlaces y solo si el destino no
    /// existe: si ya hay partida del title ID no se mezcla
    /// ni se pisa nada, la vieja queda donde estaba.
    /// false si el listado de saves/ se truncó y alguna
    /// partida por usuario pudo quedar sin mover.
    @discardableResult
    private static func moverPartidasRetirado(
        de retirado: String, a titleID: String) -> Bool {
        guard PartidasJuegoView.componenteSeguro(retirado),
              PartidasJuegoView.componenteSeguro(titleID),
              let visible = RutasJuego.visible,
              !PartidasJuegoView.esEnlace(visible)
        else { return true }
        let fm = FileManager.default
        var completo = true
        func mover(_ origen: URL, _ destino: URL) {
            guard !PartidasJuegoView.esEnlace(origen),
                  !PartidasJuegoView.esEnlace(
                      origen.deletingLastPathComponent()),
                  fm.fileExists(atPath: origen.path),
                  !fm.fileExists(atPath: destino.path),
                  !PartidasJuegoView.esEnlace(destino),
                  !PartidasJuegoView.esEnlace(
                      destino.deletingLastPathComponent())
            else { return }
            try? fm.createDirectory(
                at: destino.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            // r230 (01-2): el traslado fallido se tragaba y
            // completo solo miraba el listado truncado: la
            // partida quedaba con el nombre viejo sin aviso.
            if (try? fm.moveItem(at: origen, to: destino)) == nil {
                completo = false
            }
        }
        let saves = visible.appendingPathComponent(
            "saves", isDirectory: true)
        mover(saves.appendingPathComponent(retirado),
              saves.appendingPathComponent(titleID))
        mover(saves.appendingPathComponent(retirado + "_device"),
              saves.appendingPathComponent(titleID + "_device"))
        if let listado = hijosSuperficiales(
            saves, maximo: 100_000) { // r230 (01-2): sin listado, abajo
            completo = completo && !listado.truncado
            let prefijo = retirado + "_user_"
            for hijo in listado.hijos {
                let nombre = hijo.lastPathComponent
                var resto: String?
                if nombre.hasPrefix(prefijo) {
                    resto = String(nombre.dropFirst(prefijo.count))
                }
                guard var resto else { continue }
                var marca = ""
                if resto.hasSuffix(".migracion-ok") {
                    marca = ".migracion-ok"
                    resto = String(resto.dropLast(marca.count))
                }
                guard resto.count == 32,
                      resto.allSatisfy({ $0.isASCII && $0.isHexDigit })
                else { continue }
                // El uid va en minúsculas, como lo crea
                // RutasJuego.saves: en APFS sensible a
                // mayúsculas la carpeta movida con el hex
                // en mayúsculas no era la que se juega.
                mover(hijo, saves.appendingPathComponent(
                    titleID + "_user_" + resto.lowercased()
                        + marca))
            }
        } else if fm.fileExists(atPath: saves.path) {
            completo = false // r230 (01-2): saves/ existe pero no se pudo listar; sin saves/ no habia nada que mover
        }
        let importadas = visible.appendingPathComponent(
            "importadas", isDirectory: true)
        mover(importadas.appendingPathComponent(retirado),
              importadas.appendingPathComponent(titleID))
        return completo
    }

    // MARK: Carátulas propias

    private static var carpetaCaratulas: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("caratulas", isDirectory: true)
    }

    private static func cargarCaratulasPropias() -> [String: Data] {
        // caratulas/ como enlace (residual r27): leer,
        // guardar o borrar a través de él tocaba la
        // carpeta apuntada; como kits/ y packs/, no se
        // sigue. Sin carátulas precargadas hasta que sea
        // una carpeta de verdad.
        guard let carpeta = carpetaCaratulas,
              !PartidasJuegoView.esEnlace(carpeta),
              let archivos = hijosSuperficiales(
                  carpeta, maximo: 10_000)?.hijos
        else { return [:] }
        var resultado: [String: Data] = [:]
        var total = 0
        // Presupuesto total: cada una ya tenía tope (5 MiB),
        // pero miles de archivos se cargaban enteros en
        // memoria en cada arranque. Lo que no cabe no se
        // precarga; el archivo no se toca. Orden
        // UTF-16 como el escaneo (r68): con «<» un
        // nombre fuera del BMP ganaba el presupuesto
        // a otro en U+E000–U+FFFF, al revés que allí.
        // Nombre una vez (r187-07.5):
        // lastPathComponent se rehacía por
        // comparación al ordenar hasta
        // 10 000 carátulas/fotos al arrancar.
        // El nombre ligado se usa
        // (r189-07.5): se desechaba y
        // pathExtension/deletingPathExtension
        // repartían la ruta por archivo al
        // arrancar (hasta 10 000 en
        // carátulas y otros tantos en
        // fotos). Con extensión «img» exacta
        // el nombre acaba en «.img» y el
        // codificado es sin esos cuatro
        // caracteres, como
        // deletingPathExtension. Mismo id.
        for (archivo, nombreArchivo) in archivos
            .map({ ($0, $0.lastPathComponent) })
            .sorted(by: {
                antesUTF16($0.1, $1.1)
            }) where nombreArchivo.hasSuffix(".img")
            && nombreArchivo != ".img"
            && !PartidasJuegoView.esEnlace(archivo) {
            guard total < 64 << 20, resultado.count < 10_000
            else { break }
            let codificado = String(
                nombreArchivo.dropLast(4))
            if let id = idDesdeNombreBase64(codificado),
               // r262 (06-2): .img de cero bytes no
               // es carátula propia: tapaba la de
               // la carpeta con un vacío.
               let datos = archivo.datosSiNoPasaDe(
                   min(5 * 1024 * 1024, (64 << 20) - total)),
               !datos.isEmpty {
                resultado[id] = datos
                total += datos.count
            }
        }
        return resultado
    }

    /// Escribe una imagen y la verifica byte a byte;
    /// si la verificación falla, repone la anterior
    /// (o retira la nueva si no había) antes de decir
    /// que no se guardó. r258 (06-3): la escritura
    /// atómica ya había sustituido el archivo cuando
    /// la verificación fallaba y el aviso decía «no
    /// se ha cambiado» con la imagen nueva en disco,
    /// que resucitaba al reabrir aunque la pantalla
    /// siguiera enseñando la anterior. La anterior
    /// se lee acotada a los 5 MiB que cargan
    /// carátulas y fotos; una mayor o ilegible ya la
    /// pisó la escritura atómica, y retirar la nueva
    /// deja al menos el «no se ha cambiado» sin una
    /// imagen que nadie aceptó.
    private func escribirImagenVerificada(
        _ datos: Data, en archivo: URL) -> Bool {
        // r262 (06-2): imagen vacía no es imagen:
        // se escribía, verificaba (0 == 0) y
        // contaba como carátula/foto/fondo
        // guardados sin serlo. No se toca disco.
        guard !datos.isEmpty else { return false }
        let anterior = PartidasJuegoView.esEnlace(archivo)
            ? nil
            : archivo.datosSiNoPasaDe(5 * 1024 * 1024)
        // r260 (06-2): la misma imagen otra vez se
        // reescribía entera (carátula/foto/fondo) y con
        // el disco justo salía «no se ha cambiado»
        // estando ya en disco tal cual, gemelo de
        // r257 (06-2/06-3). Ya verificada al leerla.
        if anterior == datos { return true }
        do {
            try datos.write(to: archivo, options: .atomic)
        } catch { return false }
        if archivo.datosSiNoPasaDe(datos.count) == datos {
            return true
        }
        if let anterior {
            try? anterior.write(to: archivo,
                                options: .atomic)
            // r273 (06-3): si reponer la anterior
            // tambien fallaba, la nueva no verificada
            // quedaba en disco y resucitaba al reabrir
            // pese al «no se ha cambiado» (gemelo
            // r268). Sin reposicion verificada, fuera
            // el archivo: ni la nueva sin aceptar ni
            // una mezcla.
            if archivo.datosSiNoPasaDe(
                    anterior.count) != anterior {
                _ = borrarSoloArchivo(archivo)
            }
        } else {
            _ = borrarSoloArchivo(archivo)
        }
        return false
    }

    @discardableResult
    func guardarCaratulaPropia(id: String, datos: Data) -> Bool {
        // Memoria solo tras verificar disco: si la escritura
        // falla, la carátula anterior sigue siendo la que se
        // ve y la que hay al reabrir, sin estado fingido.
        guard let carpeta = Self.carpetaCaratulas,
              !PartidasJuegoView.esEnlace(carpeta)
        else { return false }
        try? FileManager.default.createDirectory(
            at: carpeta, withIntermediateDirectories: true)
        guard !PartidasJuegoView.esEnlace(carpeta)
        else { return false }
        // Nombre de archivo = id en base64 seguro para URL, reversible
        // también para juegos sin title ID (su id lleva el nombre).
        let nombreSeguro = Self.nombreBase64Seguro(id)
        let archivo = carpeta.appendingPathComponent(
            nombreSeguro + ".img")
        // r258 (06-3): con vuelta atrás si la
        // verificación falla, como foto y fondo.
        guard escribirImagenVerificada(datos, en: archivo)
        else { return false }
        caratulasPropias[id] = datos
        caratulas[id] = datos
        return true
    }

    /// ¿Hay carátula elegida a mano para este juego?
    /// La de la carpeta también vive en `caratulas`,
    /// así que la pantalla no puede distinguirlas.
    func tieneCaratulaPropia(id: String) -> Bool {
        caratulasPropias[id] != nil
    }

    /// Quita la carátula propia (r93): elegirla era de
    /// ida sin vuelta y una equivocada tapaba para
    /// siempre la de la carpeta. Disco primero y
    /// verificado, como al guardar: si el archivo no
    /// se va, la memoria no finge que se fue.
    @discardableResult
    func borrarCaratulaPropia(id: String) -> Bool {
        guard caratulasPropias[id] != nil else { return true }
        guard let carpeta = Self.carpetaCaratulas,
              !PartidasJuegoView.esEnlace(carpeta)
        else { return false }
        let nombreSeguro = Self.nombreBase64Seguro(id)
        let archivo = carpeta.appendingPathComponent(
            nombreSeguro + ".img")
        guard borrarSoloArchivo(archivo) else { return false }
        caratulasPropias[id] = nil
        caratulas[id] = nil
        return true
    }

    // MARK: Fotos de usuario

    private static var carpetaFotos: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("fotos-usuarios", isDirectory: true)
    }

    private static func cargarFotosUsuarios() -> [String: Data] {
        // fotos-usuarios/ como enlace: igual que
        // caratulas/, no se lee a través de él (r28).
        guard let carpeta = carpetaFotos,
              !PartidasJuegoView.esEnlace(carpeta),
              let archivos = hijosSuperficiales(
                  carpeta, maximo: 10_000)?.hijos
        else { return [:] }
        var resultado: [String: Data] = [:]
        var total = 0
        // Claves ya cargadas en la forma nueva
        // b64- (r223-07.3): si la vieja tal cual
        // también está (estado restaurado), la
        // que ganaba la decidía el orden de
        // nombres —con un id en minúsculas que
        // empieza por «a» la vieja iba después
        // y resucitaba la foto anterior—.
        // Manda la forma nueva, como al guardar.
        var clavesB64: Set<String> = []
        // Nombre una vez (r187-07.5):
        // lastPathComponent se rehacía por
        // comparación al ordenar hasta
        // 10 000 carátulas/fotos al arrancar.
        // El nombre ligado se usa
        // (r189-07.5), como en carátulas.
        for (archivo, nombreArchivo) in archivos
            .map({ ($0, $0.lastPathComponent) })
            .sorted(by: {
                antesUTF16($0.1, $1.1)
            }) where nombreArchivo.hasSuffix(".img")
            && nombreArchivo != ".img"
            && !PartidasJuegoView.esEnlace(archivo) {
            guard total < 64 << 20, resultado.count < 10_000
            else { break }
            // Nombre nuevo: «b64-<id en base64 seguro>» (un id
            // con «../» no sale de la carpeta). El nombre viejo
            // tal cual se sigue leyendo como clave.
            let nombre = String(nombreArchivo.dropLast(4))
            var clave = nombre
            let esB64 = nombre.hasPrefix("b64-")
            if esB64 {
                // No canónico: no es la foto de nadie y
                // no carga como clave falsa (r53).
                guard let id = idDesdeNombreBase64(
                    String(nombre.dropFirst(4)))
                else { continue }
                clave = id
            } else if clavesB64.contains(clave) {
                continue   // la forma nueva ya mandó
            }
            if clave != "fondo-editor",
               // r262 (06-2): idem foto vacía: no
               // cuenta como foto que hay.
               let datos = archivo.datosSiNoPasaDe(
                   min(5 * 1024 * 1024, (64 << 20) - total)),
               !datos.isEmpty {
                // Al pisar la vieja, su tamaño sale
                // del presupuesto (r223-07.3).
                total += datos.count
                    - (resultado[clave]?.count ?? 0)
                resultado[clave] = datos
                if esB64 { clavesB64.insert(clave) }
            }
        }
        return resultado
    }

    /// Nombre de archivo de una foto: el id en base64 seguro,
    /// como las carátulas. Antes el id iba tal cual a la ruta
    /// y un id guardado con «../» escribía fuera de la carpeta.
    private static func archivoFoto(id: String) -> URL? {
        guard let carpeta = carpetaFotos else { return nil }
        let nombreSeguro = "b64-" + Self.nombreBase64Seguro(id)
        return carpeta.appendingPathComponent(nombreSeguro + ".img")
    }

    /// Renombra la foto de un id remapeado (06-9):
    /// el nombre nuevo (b64-) o el viejo tal cual, al
    /// b64- del id nuevo, sin pisar una que ya esté
    /// ahí ni seguir enlaces. Sin foto que renombrar
    /// también es verdad: no había nada que perder.
    /// Falso solo si la foto existe y no se pudo
    /// mover; entonces se intenta borrar el huérfano
    /// para que no quede para siempre.
    private static func renombrarFotoUsuario(
        de viejo: String, a nuevo: String) -> Bool {
        guard let carpeta = carpetaFotos,
              !PartidasJuegoView.esEnlace(carpeta),
              let destino = archivoFoto(id: nuevo)
        else { return false }
        var origenes: [URL] = []
        if let archivo = archivoFoto(id: viejo) {
            origenes.append(archivo)
        }
        if rutaRelativaSegura(viejo + ".img") == viejo + ".img" {
            origenes.append(
                carpeta.appendingPathComponent(viejo + ".img"))
        }
        let fm = FileManager.default
        let presentes = origenes.filter {
            fm.fileExists(atPath: $0.path)
                || PartidasJuegoView.esEnlace($0)
        }
        guard !presentes.isEmpty else { return true }
        guard !fm.fileExists(atPath: destino.path),
              !PartidasJuegoView.esEnlace(destino)
        else {
            // Ya hay foto con el id nuevo: la vieja es
            // el huérfano y se intenta quitar.
            return presentes.allSatisfy { borrarSoloArchivo($0) }
        }
        for origen in presentes {
            guard !PartidasJuegoView.esEnlace(origen),
                  (try? origen.resourceValues(
                      forKeys: [.isRegularFileKey]))?
                      .isRegularFile == true,
                  (try? fm.moveItem(at: origen, to: destino)) != nil
            else {
                _ = presentes.allSatisfy { borrarSoloArchivo($0) }
                return false
            }
            // La otra forma, si también estaba, es el
            // mismo huérfano: fuera.
            for resto in presentes where resto.path != origen.path {
                _ = borrarSoloArchivo(resto)
            }
            return true
        }
        return true
    }

    /// Guarda y verifica byte a byte; false = no quedó en
    /// disco (quien llama no marca tieneFoto).
    @discardableResult
    func guardarFotoUsuario(id: String, datos: Data) -> Bool {
        // Memoria solo tras verificar disco (ver carátula):
        // un fallo no pisa en pantalla la foto anterior.
        guard let archivo = Self.archivoFoto(id: id),
              !PartidasJuegoView.esEnlace(
                  archivo.deletingLastPathComponent())
        else {
            return false
        }
        try? FileManager.default.createDirectory(
            at: archivo.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard !PartidasJuegoView.esEnlace(
            archivo.deletingLastPathComponent())
        else { return false }
        // r258 (06-3): con vuelta atrás si la
        // verificación falla, como carátula y fondo.
        guard escribirImagenVerificada(datos, en: archivo)
        else { return false }
        // La foto vieja con el nombre tal cual se quita
        // tras escribir y verificar la nueva
        // (r242-07.1): antes se borraba primero y, si la
        // escritura nueva fallaba (disco lleno), el aviso
        // decía que nada había cambiado pero la foto
        // anterior —solo en la forma vieja— ya no estaba
        // al reabrir. Si quitarla ahora falla, la forma
        // b64- manda en cargarFotosUsuarios y
        // borrarFotoUsuario retira las dos.
        if let carpeta = Self.carpetaFotos,
           rutaRelativaSegura(id + ".img") == id + ".img" {
            let vieja = carpeta.appendingPathComponent(id + ".img")
            if vieja.path != archivo.path {
                _ = borrarSoloArchivo(vieja)
            }
        }
        fotosUsuarios[id] = datos
        return true
    }

    private static func cargarFotoFondoEditor() -> Data? {
        guard let carpeta = carpetaFotos,
              !PartidasJuegoView.esEnlace(carpeta),
              !PartidasJuegoView.esEnlace(
                  carpeta.appendingPathComponent(
                      "fondo-editor.img"))
        else { return nil }
        // Mismo tope que al elegirla: un archivo enorme en el
        // contenedor no debe tumbar cada arranque por memoria.
        // r262 (06-2): fondo vacío es sin fondo.
        return carpeta.appendingPathComponent("fondo-editor.img")
            .datosSiNoPasaDe(5 * 1024 * 1024)
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    @discardableResult
    func guardarFotoFondoEditor(datos: Data) -> Bool {
        guard let carpeta = Self.carpetaFotos,
              !PartidasJuegoView.esEnlace(carpeta)
        else { return false }
        try? FileManager.default.createDirectory(
            at: carpeta, withIntermediateDirectories: true)
        guard !PartidasJuegoView.esEnlace(carpeta)
        else { return false }
        let archivo = carpeta.appendingPathComponent(
            "fondo-editor.img")
        // r258 (06-3): con vuelta atrás si la
        // verificación falla, como carátula y foto.
        guard escribirImagenVerificada(datos, en: archivo)
        else { return false }
        fotoFondoEditor = datos
        return true
    }

    /// Borra la foto de memoria y de disco; false si en
    /// disco sigue (quien marca «sin foto» no debe
    /// fingirlo: al reabrir, cargarFotosUsuarios la
    /// resucitaba en el avatar aunque tieneFoto dijera
    /// que no).
    @discardableResult
    func borrarFotoUsuario(id: String) -> Bool {
        // Con fotos-usuarios/ enlazada no se borra a
        // través del enlace ni se finge el borrado.
        if let carpeta = Self.carpetaFotos,
           PartidasJuegoView.esEnlace(carpeta) {
            return false
        }
        var rutas: [URL] = []
        if let archivo = Self.archivoFoto(id: id) {
            rutas.append(archivo)
        }
        // Y la vieja con el nombre tal cual, si era un nombre
        // seguro (sin salir de la carpeta).
        if let carpeta = Self.carpetaFotos,
           rutaRelativaSegura(id + ".img") == id + ".img" {
            rutas.append(carpeta.appendingPathComponent(id + ".img"))
        }
        for ruta in rutas
        where FileManager.default.fileExists(atPath: ruta.path) {
            guard borrarSoloArchivo(ruta)
            else { return false }
        }
        fotosUsuarios[id] = nil
        return true
    }

    // MARK: Bookmarks (acceso a archivos en iOS)

    /// Bookmark con alcance de seguridad para un archivo/carpeta elegido en
    /// el selector de iOS; es la vía equivalente al acceso a archivos de Android.
    func bookmark(de url: URL) -> Data? {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Acotado al crear (r242-07.2), como al
        // decodificar: un bookmark de más de 1 MiB se
        // guardaba, la sesión daba la elección por
        // hecha y al reabrir bookmarkAcotado lo
        // descartaba en silencio con su nombre. Nil
        // aquí sale por el aviso de «no dejó
        // recordarlo» de quien elige, o conserva el
        // anterior al refrescar uno caducado.
        return bookmarkAcotado(
            try? url.bookmarkData(options: .minimalBookmark,
                                  includingResourceValuesForKeys: nil,
                                  relativeTo: nil))
    }

    /// Carpeta de juegos con el acceso de seguridad abierto, para
    /// lanzar: el host lee el .nup construido durante todo el proceso
    /// (un juego por proceso), así que el acceso no se cierra.
    func urlCarpetaJuegosParaJugar() -> URL? {
        guard let marca = configuracion.bookmarkCarpetaJuegos
        else { return nil }
        // r220 (01-1): cada llamada abría un acceso de
        // seguridad nuevo y nadie lo cerraba: un arranque
        // fallido y reintentado (o cambiar de carpeta)
        // sumaba un scope abierto por intento para todo el
        // proceso. El vigente se reusa si sigue siendo
        // carpeta; el anterior se cierra al sustituirlo,
        // como accesoClaves (r205 01-8).
        func esCarpeta(_ url: URL) -> Bool {
            var esCarpeta: ObjCBool = false
            return FileManager.default.fileExists(
                    atPath: url.path, isDirectory: &esCarpeta)
                && esCarpeta.boolValue
        }
        if let accesoCarpetaJuegos,
           accesoCarpetaJuegos.marca == marca {
            if esCarpeta(accesoCarpetaJuegos.url) {
                return accesoCarpetaJuegos.url
            }
            accesoCarpetaJuegos.url
                .stopAccessingSecurityScopedResource()
            self.accesoCarpetaJuegos = nil
        }
        guard let (carpeta, caducado) = resolver(marca)
        else { return nil }
        // r195 (01-6): el resultado de abrir el acceso se
        // ignoraba (gemelo de resolverClaves, r194 (01-10)):
        // sin acceso el host leía la carpeta como ausente
        // durante todo el proceso. Abrir antes de refrescar
        // el bookmark caducado y de comprobar la carpeta.
        guard carpeta.startAccessingSecurityScopedResource()
        else { return nil }
        guard esCarpeta(carpeta) else {
            carpeta.stopAccessingSecurityScopedResource()
            return nil
        }
        var marcaVigente = marca
        if caducado, let nueva = bookmark(de: carpeta) {
            configuracion.bookmarkCarpetaJuegos = nueva
            marcaVigente = nueva
        }
        // El nuevo ya está abierto; cerrar el de la carpeta
        // anterior deja uno solo (r220 01-1).
        if let anterior = accesoCarpetaJuegos {
            anterior.url.stopAccessingSecurityScopedResource()
        }
        accesoCarpetaJuegos = (marcaVigente, carpeta)
        return carpeta
    }

    /// Resuelve un bookmark guardado. Devuelve la URL y si hay que refrescarlo.
    private func resolver(_ datos: Data) -> (url: URL, caducado: Bool)? {
        var caducado = false
        guard let url = try? URL(resolvingBookmarkData: datos,
                                 options: [.withoutUI],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &caducado)
        else { return nil }
        return (url, caducado)
    }

    // MARK: Configuración inicial

    func confirmarAccesoArchivos() {
        configuracion.accesoConfirmado = true
        avanzarPaso(desde: 1)
    }

    func registrarClaves(_ url: URL) {
        // Como el original: un archivo que no es un prod.keys se
        // rechaza y no cambia nada («Not a prod.keys»).
        guard Self.esProdKeys(url) else {
            aviso = "No es un prod.keys. Nada ha cambiado."
            return
        }
        guard let marca = bookmark(de: url) else {
            aviso = "iOS no dejó recordar ese archivo de claves. Elígelo de nuevo."
            return
        }
        configuracion.bookmarkClaves = marca
        configuracion.nombreClaves = textoSeguroAcotado(
            url.lastPathComponent, maximo: 512)
        avanzarPaso(desde: 2)
    }

    func registrarFirmware(_ url: URL) {
        guard Self.esFirmware(url) else {
            aviso = "No se ha leído. Elige el firmware de tu propia consola, la misma versión que tus claves."
            return
        }
        guard let marca = bookmark(de: url) else {
            aviso = "iOS no dejó recordar ese firmware. Elígelo de nuevo."
            return
        }
        configuracion.bookmarkFirmware = marca
        configuracion.nombreFirmware = textoSeguroAcotado(
            url.lastPathComponent, maximo: 512)
        avanzarPaso(desde: 4)
    }

    func registrarCarpetaJuegos(_ url: URL) {
        // r196 (01-8): un archivo elegido como carpeta de
        // juegos se guardaba igual y el asistente terminaba
        // con carpetaElegida: el escaneo y el arranque
        // fallaban despues sin decir la causa.
        let accediendo = url.startAccessingSecurityScopedResource()
        var esCarpeta: ObjCBool = false
        let carpetaOK = FileManager.default.fileExists(
            atPath: url.path, isDirectory: &esCarpeta)
            && esCarpeta.boolValue
        if accediendo { url.stopAccessingSecurityScopedResource() }
        guard carpetaOK else {
            aviso = "Eso no es una carpeta. Elige la carpeta de tus juegos."
            return
        }
        guard let marca = bookmark(de: url) else {
            aviso = "iOS no dejó recordar esa carpeta. Elígela de nuevo."
            return
        }
        configuracion.bookmarkCarpetaJuegos = marca
        configuracion.nombreCarpetaJuegos = textoSeguroAcotado(
            url.lastPathComponent, maximo: 512)
        // Del paso 3 (carpeta de juegos) se sigue al 4
        // (firmware), en el orden del original; desde
        // Ajustes/Importar solo se guarda y se escanea.
        avanzarPaso(desde: 3)
        escanear()
    }

    /// «Más tarde» del original: solo claves y firmware se pueden
    /// dejar; harán falta antes de la primera construcción. El acceso
    /// y la carpeta de juegos no se saltan.
    // r234 (01-1): avanzar/retroceder sin paso de origen
    // no era idempotente: un doble tap en «Continuar»/
    // «Más tarde» (o una doble entrega del selector)
    // saltaba una pantalla, y en el paso 4 el segundo
    // tap completaba el asistente sin pasar por el 5
    // ni guardar su respuesta; un doble «Atrás»
    // retrocedía dos pasos. Cada botón/selector declara
    // el paso que enseñaba y solo se mueve si sigue
    // siendo el paso mostrado (el mismo recorte 1...5
    // que pinta la vista), y nunca ya completado:
    // desde Ajustes/Importar solo se guarda.
    func avanzarPaso(desde paso: Int) {
        guard !configuracion.completada,
              min(max(configuracion.pasoActual, 1), 5) == paso
        else { return }
        if configuracion.pasoActual >= 5 {
            completarConfiguracion()
        } else {
            configuracion.pasoActual += 1
        }
    }

    func retrocederPaso(desde paso: Int) {
        guard !configuracion.completada,
              min(max(configuracion.pasoActual, 1), 5) == paso
        else { return }
        configuracion.pasoActual = max(1, configuracion.pasoActual - 1)
    }

    func completarConfiguracion() {
        // Sin carpeta de juegos el setup no termina (canFinish).
        guard configuracion.carpetaElegida else {
            configuracion.pasoActual = 3
            return
        }
        configuracion.completada = true
        configuracion.reabiertaManual = false
    }

    private static func contieneASCII(
        _ bytes: [UInt8], _ aguja: String) -> Bool {
        let buscada = [UInt8](aguja.utf8)
        // r233 (01-1): aguja vacia: el rango 0...bytes.count
        // leia buscada[0] (y bytes[count]) y atrapaba; como
        // String.contains(""), la aguja vacia esta contenida.
        if buscada.isEmpty { return true }
        guard bytes.count >= buscada.count
        else { return false }
        for i in 0...(bytes.count - buscada.count)
        where bytes[i] == buscada[0] {
            if bytes[i..<(i + buscada.count)]
                .elementsEqual(buscada) {
                return true
            }
        }
        return false
    }

    /// Un prod.keys de verdad: líneas «clave = hex» con las claves
    /// maestras. Solo se mira la forma; las claves nunca salen.
    private static func esProdKeys(_ url: URL) -> Bool {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Por trozos con tope: mapeado y luego convertido
        // a String entero, un archivo de gigas elegido por
        // error tumbaba el asistente antes del rechazo.
        guard let datos = url.datosSiNoPasaDe(1 << 20),
              let texto = String(data: datos, encoding: .utf8)
        else { return false }
        // ASCII en bytes (r187-07.6):
        // lowercased() copiaba el archivo
        // entero (hasta 1 MiB) y tres
        // contains lo reescaneaban; las
        // agujas son ASCII y en un texto
        // ASCII bajar es A-Z. Con no ASCII
        // manda el lowercased de siempre.
        // Una pasada (r189-07.6):
        // allSatisfy recorría el archivo
        // entero (hasta 1 MiB) y el map lo
        // recorría otra vez bajándolo. Con
        // un byte no ASCII se descarta lo
        // bajado y manda el lowercased de
        // siempre. Mismo veredicto.
        var bajos: [UInt8] = []
        bajos.reserveCapacity(texto.utf8.count)
        var esASCII = true
        for byte in texto.utf8 {
            if byte >= 128 {
                esASCII = false
                break
            }
            bajos.append(
                (65...90).contains(byte)
                    ? byte + 32 : byte)
        }
        if esASCII {
            return Self.contieneASCII(
                    bajos, "master_key")
                || Self.contieneASCII(
                    bajos, "titlekek")
                || Self.contieneASCII(
                    bajos, "key_area_key")
        }
        let minusculas = texto.lowercased()
        return minusculas.contains("master_key")
            || minusculas.contains("titlekek")
            || minusculas.contains("key_area_key")
    }

    /// Firmware: un .zip, o una carpeta con archivos .nca dentro.
    /// Leer sus fuentes de verdad es del importador, con las claves.
    private static func esFirmware(_ url: URL) -> Bool {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // r195 (01-8): bastaba la extensión: una carpeta
        // «firmware.zip» o un archivo vacío pasaban por
        // firmware y el asistente lo daba por elegido. Un
        // .zip de verdad es archivo regular y empieza por
        // la cabecera local PK\x03\x04 de su primera entrada.
        if url.pathExtension.lowercased() == "zip" {
            guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]))?
                    .isRegularFile == true,
                  let fh = try? FileHandle(forReadingFrom: url)
            else { return false }
            defer { try? fh.close() }
            let cabecera = (try? fh.read(upToCount: 4)) ?? nil
            return cabecera == Data([0x50, 0x4B, 0x03, 0x04])
        }
        guard let contenido = hijosSuperficiales(
            url, maximo: 4096)?.hijos else { return false }
        // r196 (01-9): bastaba el nombre: una carpeta, un
        // enlace o un .nca vacio dentro pasaba por firmware
        // elegido, como el .zip carpeta de r195 (01-8).
        return contenido.contains { hijo in
            guard hijo.lastPathComponent.lowercased()
                    .hasSuffix(".nca"),
                  !PartidasJuegoView.esEnlace(hijo)
            else { return false }
            let valores = try? hijo.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey])
            return valores?.isRegularFile == true
                && (valores?.fileSize ?? 0) > 0
        }
    }

    /// Volver a abrir el asistente desde Ajustes/Importar sin perder lo elegido.
    func reabrirConfiguracion() {
        // Abrirlo cambia la raíz entera (TabView ->
        // asistente) y destruye las dos instancias de
        // Ajustes: con un kit bajando, el segundo sí de
        // uno sin firmar caía en el estado destruido,
        // «esperandoSi» quedaba encendido en el trabajo
        // compartido y ningún kit se podía bajar hasta
        // reabrir la app, con los botones apagados sin
        // motivo en pantalla (r97). Buscar kits no
        // bloquea: deja instantánea guardada (r95).
        let trabajoKits = TrabajoKitsUI.compartido
        // La importación manual también
        // (r241-08.3): su aviso de fin vive
        // en la vista que la lanzó y cambiar
        // la raíz lo perdía, como el sí.
        guard !ImportarView.hayImportacionKitEnCurso
        else {
            aviso = "Se está importando un kit a mano. "
                + "Espera a que termine antes de abrir "
                + "la configuración inicial, o su aviso "
                + "de fin se perdería."
            return
        }
        guard trabajoKits.instalando == nil,
              !trabajoKits.esperandoSi else {
            aviso = "Un kit se está descargando o espera "
                + "tu sí en Ajustes. Termina eso antes de "
                + "abrir la configuración inicial, o ese sí "
                + "se perdería."
            return
        }
        // Orden seguro (r217-07.4): cada cambio se
        // persiste al momento (didSet), y completada
        // primero dejaba un intermedio guardado sin
        // reabiertaManual —sin botón Cerrar— si la app
        // moría entre cambios. Así el intermedio sigue
        // en la app y la reapertura aún no ha pasado.
        configuracion.reabiertaManual = true
        configuracion.pasoActual = 1
        configuracion.completada = false
    }

    // MARK: Escaneo de la carpeta de juegos

    func escanearSiHaceFalta() {
        guard configuracion.completada, configuracion.carpetaElegida,
              ultimoEscaneo == nil, !escaneando else { return }
        escanear()
    }

    /// Reescanea la carpeta elegida y cruza lo encontrado con el catálogo.
    /// Conserva ajustes, tiempo jugado y fecha de añadido de cada juego.
    func escanear() {
        guard let marca = configuracion.bookmarkCarpetaJuegos else {
            errorEscaneo = nil
            return
        }
        tareaEscaneo?.cancel()
        banderaEscaneo?.cancelar()
        let bandera = BanderaCancelacionEscaneo()
        banderaEscaneo = bandera
        generacionEscaneo += 1
        let generacion = generacionEscaneo
        escaneando = true
        errorEscaneo = nil
        avisoEscaneo = nil
        tareaEscaneo = Task { [weak self] in
            guard let self else { return }
            // Un escaneo sustituido antes de arrancar su
            // tarea no toca nada: refrescaba el bookmark
            // caducado de la carpeta vieja encima del de la
            // carpeta recién elegida (nombre nuevo, marca
            // vieja) y el siguiente escaneo volvía a ella.
            guard !Task.isCancelled,
                  generacion == self.generacionEscaneo else { return }
            guard let (carpeta, caducado) = self.resolver(marca) else {
                if generacion == self.generacionEscaneo {
                    self.escaneando = false
                    self.errorEscaneo = "La carpeta de juegos ya no se puede abrir. "
                        + "Vuelve a elegirla en Importar."
                }
                return
            }
            if caducado, let nueva = self.bookmark(de: carpeta) {
                self.configuracion.bookmarkCarpetaJuegos = nueva
            }
            let trabajo = await Task.detached(priority: .userInitiated) {
                let accediendo = carpeta.startAccessingSecurityScopedResource()
                defer { if accediendo { carpeta.stopAccessingSecurityScopedResource() } }
                let resultado = EscaneoBiblioteca.escanear(
                    carpeta: carpeta,
                    cancelado: { bandera.cancelada })
                // Lo que el escaneo no dice: subcarpetas que no se
                // pudieron leer (sus juegos faltarían sin explicación)
                // y juegos con title ID 04… (programa 1 de una edición
                // Switch 2), que su regex de title ID —solo 01…— deja
                // como «sin ID». Se recogen aquí y se funden al aplicar.
                let extra = Self.revisarCarpeta(
                    carpeta, cancelado: { bandera.cancelada })
                return (resultado, extra.ilegibles, extra.detectados04)
            }.value
            let (resultado, ilegibles, detectados04) = trabajo
            guard !Task.isCancelled,
                  generacion == self.generacionEscaneo else { return }
            if let errorRaiz = resultado.errorRaiz {
                // Raíz ilegible: no se aplica nada ni se da el
                // escaneo por hecho; la biblioteca queda como estaba.
                self.errorEscaneo = errorRaiz
                self.escaneando = false
                return
            }
            self.aplicar(resultado, detectados04: detectados04)
            if resultado.truncado {
                self.avisoEscaneo = "Tu carpeta tiene más juegos "
                    + "o archivos de los que la biblioteca admite "
                    + "(10.000 juegos, 4.096 archivos por juego), "
                    + "o juegos a más de 6 carpetas de "
                    + "profundidad: se han aplicado los primeros "
                    + "y el resto no aparece. Elige una carpeta "
                    + "más concreta o acerca esos juegos."
            }
            if !ilegibles.isEmpty {
                let nombres = ilegibles.prefix(3)
                    .map { "«\($0)»" }.joined(separator: ", ")
                let resto = ilegibles.count > 3
                    ? " y \(numeroEspanol(ilegibles.count - 3)) más" : ""
                self.avisoEscaneo = (self.avisoEscaneo
                    .map { $0 + " " } ?? "")
                    + "No se pudieron leer "
                    + "\(numeroEspanol(ilegibles.count)) subcarpeta"
                    + (ilegibles.count == 1 ? "" : "s")
                    + " de tu carpeta de juegos (\(nombres)\(resto)): "
                    + "los juegos que haya dentro no aparecen, y los que "
                    + "ya estaban quedan ocultos como no encontrados. "
                    + "Revisa los permisos de esas carpetas o vuelve a "
                    + "elegir la carpeta en Importar."
            }
            self.escaneando = false
            self.ultimoEscaneo = Date()
        }
    }

    private func aplicar(_ resultado: EscaneoBiblioteca.Resultado,
                         detectados04: [Detectado04] = []) {
        // Defensa en profundidad: con error de raíz no se toca nada.
        guard resultado.errorRaiz == nil else {
            errorEscaneo = resultado.errorRaiz
            return
        }
        // Sin array de tuplas (r188-07.7):
        // Dictionary(map) materializaba las
        // parejas copiando cada juego (hasta
        // 10 000) y cada entrada del catálogo
        // antes de hashearlas. El primero gana,
        // como uniquingKeysWith.
        var anteriores: [String: JuegoBiblioteca] = [:]
        anteriores.reserveCapacity(biblioteca.count)
        for juego in biblioteca
        where anteriores[juego.id] == nil {
            anteriores[juego.id] = juego
        }
        var catalogoPorID: [String: JuegoCatalogo] = [:]
        catalogoPorID.reserveCapacity(
            catalogoCompleto.count)
        for entrada in catalogoCompleto
        where catalogoPorID[entrada.titleID] == nil {
            catalogoPorID[entrada.titleID] = entrada
        }
        // Candidatas SINID una vez (r188-07.2):
        // cada detectado sin ID recorría los
        // valores de anteriores entero (hasta
        // 10 000) filtrando por prefijo, por
        // copia sin ID y escaneo. Mismo orden
        // de diccionario y mismo desempate.
        let candidatasSinID = anteriores.values
            .filter { $0.id.hasPrefix("SINID-") }
        var nuevasCaratulas: [String: Data] = [:]
        var nueva: [JuegoBiblioteca] = []
        var indiceNueva: [String: Int] = [:]
        var idsSinIDUsados: Set<String> = []

        // Orden de archivos de una entrada: base primero
        // (la de versión con perfil antes que otra copia
        // del mismo juego sin probar: archivoBase y la
        // versión detectada salen del primero, y con dos
        // bases el orden de escaneo mandaba construir la
        // no probada y marcar «versión no probada»
        // teniendo la buena al lado), carpeta, construido,
        // actualización (la más nueva primero), DLC y el
        // resto; empates por ruta, estable entre escaneos.
        func ordenArchivos(_ archivos: [ArchivoJuego],
                           perfil: JuegoCatalogo?)
            -> [ArchivoJuego] {
            func rango(_ tipo: TipoArchivoJuego) -> Int {
                switch tipo {
                case .base: return 0
                case .carpeta: return 1
                case .construido: return 2
                case .actualizacion: return 3
                case .dlc: return 4
                case .desconocido: return 5
                }
            }
            func probada(_ archivo: ArchivoJuego) -> Bool {
                guard let perfil,
                      let version = archivo.versionDetectada
                else { return false }
                return perfil.versionConPerfil(version)
            }
            func partesVersion(_ version: String?) -> [Int] {
                // r192 (01-6): un componente enorme (la regex
                // de Escaneo acepta [0-9]+ sin cota) caía a 0
                // y la actualización más nueva ordenaba como
                // la más vieja. Solo-dígitos satura a Int.max;
                // lo demás sigue cayendo a 0 como antes.
                var partes = (version ?? "")
                    .split(separator: ".")
                    .map { parte in
                        if let n = Int(parte) { return n }
                        return !parte.isEmpty
                            && parte.allSatisfy({ $0.isASCII
                                && $0.isNumber }) ? Int.max : 0
                    }
                // Ceros finales fuera (r235-07.2):
                // [2] y [2, 0] son la misma
                // versión, pero el lexicográfico
                // ponía la larga primero y nunca
                // llegaba al desempate por ruta
                // que manda cuando el número del
                // perfil empata. Sin ellos, el
                // empate cae a la ruta.
                while partes.last == 0 {
                    partes.removeLast()
                }
                return partes
            }
            // Claves una vez (r187-07.1): el
            // comparador rehacía rango, probada
            // (con versionNormal por versión del
            // perfil), numeroDeVersion y el
            // split de partesVersion en cada
            // comparación, por juego y escaneo.
            // Mismo orden y empates (sorted es
            // estable y las claves son las que
            // el comparador calculaba).
            let claves = archivos.map { archivo in
                let numero = archivo.tipo
                    == .actualizacion
                    ? perfil?.numeroDeVersion(
                        archivo.versionDetectada)
                    : nil
                return (archivo: archivo,
                        rango: rango(archivo.tipo),
                        probada: archivo.tipo == .base
                            || archivo.tipo == .carpeta
                            ? probada(archivo) : false,
                        numero: numero,
                        partes: archivo.tipo
                            == .actualizacion
                            && numero == nil
                            ? partesVersion(
                                archivo.versionDetectada)
                            : [])
            }
            return claves.sorted { a, b in
                if a.rango != b.rango {
                    return a.rango < b.rango
                }
                if a.archivo.tipo == .base
                    || a.archivo.tipo == .carpeta,
                   a.probada != b.probada {
                    return a.probada
                }
                if a.archivo.tipo == .actualizacion {
                    // Por número de build del perfil si
                    // lo nombra: [v65536] quedaba por
                    // encima de [v2.0.0] (327680) y se
                    // construía la vieja (r71). La que el
                    // perfil conoce manda sobre la que no.
                    if a.numero != b.numero {
                        return (a.numero ?? -1)
                            > (b.numero ?? -1)
                    }
                    if a.numero == nil,
                       a.partes != b.partes {
                        return a.partes
                            .lexicographicallyPrecedes(
                                b.partes) == false
                    }
                }
                // UTF-16 como el escaneo: el «<» de Swift
                // reordenaba un nombre fuera del BMP tras
                // uno en U+E000–U+FFFF (r58).
                return antesUTF16(a.archivo.rutaRelativa,
                                  b.archivo.rutaRelativa)
            }.map { $0.archivo }
        }

        for detectado in resultado.detectados {
            // Cruce con el catálogo: exacto, o base de actualización/DLC.
            var perfil: JuegoCatalogo? = nil
            if let id = detectado.titleID {
                perfil = catalogoPorID[id]
                    ?? catalogoPorID[EscaneoBiblioteca.titleIDBase(id)]
            }
            // Sin ID, el id interno era solo el nombre
            // visible: dos copias sin ID con el mismo
            // nombre en carpetas distintas (o «Juego.nsp»/
            // «juego.nsp», que el escaneo ya separa en
            // APFS) se fundían aquí en una entrada con los
            // archivos y ajustes de ambas. La primera
            // conserva el id de siempre (su pack y su
            // partida siguen donde estaban); las siguientes
            // se desambiguan por la ruta de su primer
            // archivo, estable entre escaneos.
            var titleID = perfil?.titleID ?? detectado.titleID
                ?? "SINID-\(detectado.nombreVisible)"
            if perfil == nil, detectado.titleID == nil {
                // Identidad por ruta antes que por nombre:
                // si la primera copia sin ID desaparece, la
                // segunda (con su id desambiguado) heredaba
                // el id pelado y con él los ajustes, el
                // pack y la partida de la primera, y su
                // entrada de verdad quedaba huérfana oculta.
                // Y renombrar el archivo cambiaba el id y
                // perdía ajustes/tiempo. Si una entrada
                // SINID anterior ya tenía estos archivos,
                // es la misma copia: conserva su id.
                let rutasDetectado = Set(
                    detectado.archivos.map(\.rutaRelativa))
                // Mejor en una pasada (r187-07.2):
                // el comparador refiltraba los
                // archivos de cada candidata en
                // cada comparación. Gana la de más
                // rutas comunes y, en empate, la
                // primera por antesUTF16, como el
                // sorted estable de antes.
                var mismaCopia: JuegoBiblioteca?
                var mejorCuenta = 0
                for candidata in candidatasSinID
                where !idsSinIDUsados
                        .contains(candidata.id) {
                    var cuenta = 0
                    for archivo in candidata.archivos
                    where rutasDetectado.contains(
                        archivo.rutaRelativa) {
                        cuenta += 1
                    }
                    if cuenta > mejorCuenta
                        || (cuenta == mejorCuenta
                            && cuenta > 0
                            && mismaCopia != nil
                            && antesUTF16(
                                candidata.id,
                                mismaCopia!.id)) {
                        mismaCopia = candidata
                        mejorCuenta = cuenta
                    }
                }
                if let mismaCopia {
                    titleID = mismaCopia.id
                } else if idsSinIDUsados.contains(titleID) {
                    let ruta = detectado.archivos.first?
                        .rutaRelativa ?? detectado.nombreVisible
                    let huella = ModKits.hexMinusculas(
                        SHA256.hash(
                            data: Data(ruta.utf8))
                            .prefix(6))
                    titleID += "-\(huella)"
                    var extra = 2
                    while idsSinIDUsados.contains(titleID) {
                        titleID += "-\(extra)"
                        extra += 1
                    }
                }
                idsSinIDUsados.insert(titleID)
            }
            let catalogo = perfil ?? JuegoCatalogo(
                titleID: titleID, nombre: detectado.nombreVisible, versiones: [])
            var juego = anteriores[titleID] ?? JuegoBiblioteca(catalogo: catalogo)
            // firstSeen del original: juego nuevo (o
            // entrada sin fecha) toma la fecha de su
            // archivo si es pasada, si no hoy; importar
            // una carpeta vieja marcaba todo «Nuevo»
            // (r71).
            if anteriores[titleID] == nil
                || juego.fechaAnadido == .distantPast {
                let ahora = Date()
                if let fecha = detectado.fechaArchivo,
                   fecha.timeIntervalSince1970 > 0,
                   fecha <= ahora {
                    juego.fechaAnadido = fecha
                } else {
                    juego.fechaAnadido = ahora
                }
            }
            juego.catalogo = catalogo
            juego.tienePerfil = perfil != nil
            juego.archivos = ordenArchivos(detectado.archivos,
                                           perfil: perfil)
            juego.rutaCaratulaRelativa = detectado.rutaCaratulaRelativa
            // Versión detectada: la del base; si no hay
            // base, la de la actualización, y solo al
            // final la de un DLC (la primera en orden de
            // escaneo podía ser la de un DLC y marcaba
            // «versión no probada» un juego con perfil).
            // Los archivos ya vienen en ordenArchivos: con
            // dos bases manda la de versión con perfil.
            func versionDe(_ archivos: [ArchivoJuego])
                -> String? {
                // Una pasada (r187-07.7): cuatro
                // first(where:) y un compactMap
                // reescaneaban los archivos por
                // juego y escaneo. Primera de cada
                // tipo en el mismo orden de
                // prioridad y, si no, la primera
                // cualquiera, como antes.
                var primera: String?
                var carpeta: String?
                var actualizacion: String?
                var construido: String?
                for archivo in archivos {
                    guard let version =
                        archivo.versionDetectada
                    else { continue }
                    if primera == nil { primera = version }
                    switch archivo.tipo {
                    case .base:
                        // La primera base manda sobre
                        // todo lo demás (r188-07.6):
                        // seguir recorriendo hasta
                        // 4 096 archivos por juego no
                        // cambiaba la versión.
                        return version
                    case .carpeta:
                        if carpeta == nil {
                            carpeta = version
                        }
                    case .actualizacion:
                        if actualizacion == nil {
                            actualizacion = version
                        }
                    case .construido:
                        if construido == nil {
                            construido = version
                        }
                    case .dlc, .desconocido:
                        break
                    }
                }
                return carpeta ?? actualizacion
                    ?? construido ?? primera
            }
            juego.versionDetectada = versionDe(juego.archivos)
            // Estado veraz: listo si el pack construido está en
            // Documents/Peanuts/packs/<titleID> (pack.tsv +
            // main.patched.bin, lo que deja el constructor) o si hay
            // un .nup construido en la carpeta; versión detectada
            // fuera del perfil = versión no probada (como el diálogo
            // «Construir igualmente» del original).
            if RutasJuego.packListo(titleID: titleID)
                || detectado.archivos.contains(where: { $0.tipo == .construido }) {
                juego.estado = .listo
            } else if juego.estado == .construyendo,
                      ConstructorJuego.compartido.motivoSiYaEnCola(
                          titleID: titleID,
                          nombre: catalogo.nombre) != nil {
                // Encolado de verdad (r28): el escaneo lo
                // devolvía a «Falta construir» (o a
                // «Versión no probada» en un «Construir
                // igualmente» en marcha) y solo el trabajo
                // actual se restauraba al final; los demás
                // de la cola parecían libres y se podían
                // quitar o reencolar a ciegas.
                juego.estado = .construyendo
            } else if let version = juego.versionDetectada, perfil != nil,
                      !catalogo.versionConPerfil(version) {
                juego.estado = .versionNoProbada
            } else if juego.estado == .listo || juego.estado == .construyendo
                        || juego.estado == .error || juego.estado == .versionNoProbada {
                juego.estado = .importado
            }
            if let i = indiceNueva[juego.id] {
                // Base, actualización y DLC del mismo juego: una sola entrada.
                var rutas = Set(nueva[i].archivos.map(\.rutaRelativa))
                for archivo in juego.archivos
                where rutas.insert(archivo.rutaRelativa).inserted {
                    nueva[i].archivos.append(archivo)
                }
                nueva[i].archivos = ordenArchivos(
                    nueva[i].archivos, perfil: perfil)
                // Carátula: la del base manda; la de un DLC
                // no pisa la ya puesta (antes los datos se
                // sobrescribían antes de fundir y la ruta
                // quedaba apuntando a otra imagen).
                if juego.archivoBase != nil,
                   let datos = detectado.datosCaratula {
                    nueva[i].rutaCaratulaRelativa =
                        juego.rutaCaratulaRelativa
                    nuevasCaratulas[titleID] = datos
                } else if nueva[i].rutaCaratulaRelativa == nil {
                    nueva[i].rutaCaratulaRelativa =
                        juego.rutaCaratulaRelativa
                    if let datos = detectado.datosCaratula {
                        nuevasCaratulas[titleID] = datos
                    }
                }
                nueva[i].versionDetectada =
                    versionDe(nueva[i].archivos)
                    ?? nueva[i].versionDetectada
                if juego.estado == .listo
                    || nueva[i].estado == .listo {
                    nueva[i].estado = .listo
                } else if (juego.estado == .construyendo
                           || nueva[i].estado == .construyendo),
                          ConstructorJuego.compartido
                              .motivoSiYaEnCola(
                                  titleID: titleID,
                                  nombre: catalogo.nombre)
                              != nil {
                    // Residual de r28: la primera entrada
                    // conservaba «construyendo» por estar
                    // encolada y la fusión con el DLC la
                    // pasaba a «versión no probada», como
                    // si estuviera libre para quitarla.
                    nueva[i].estado = .construyendo
                } else if let version = nueva[i].versionDetectada,
                          perfil != nil,
                          !catalogo.versionConPerfil(version) {
                    nueva[i].estado = .versionNoProbada
                } else if nueva[i].estado == .versionNoProbada
                            || nueva[i].estado == .construyendo {
                    nueva[i].estado = .importado
                }
            } else {
                if let datos = detectado.datosCaratula {
                    nuevasCaratulas[titleID] = datos
                }
                indiceNueva[juego.id] = nueva.count
                nueva.append(juego)
            }
        }
        // Juegos 04… que el escaneo dejó sin ID: entran con su title
        // ID de verdad. La entrada «SINID-…» que el escaneo hubiera
        // creado para el mismo archivo se retira y le pasa sus
        // ajustes, tiempo jugado y fecha de añadido.
        var idsRetirados04: Set<String> = []
        for detectado in detectados04 {
            let rutas = Set(detectado.archivos.map(\.rutaRelativa))
            var heredada: JuegoBiblioteca? = anteriores[detectado.titleID]
            var retirados: [String] = []
            var retiradasEntradas: [JuegoBiblioteca] = []
            let antes = nueva.count
            nueva.removeAll { entrada in
                guard entrada.id.hasPrefix("SINID-"),
                      entrada.archivos.contains(
                        where: { rutas.contains($0.rutaRelativa) })
                else { return false }
                if heredada == nil { heredada = anteriores[entrada.id] ?? entrada }
                retiradasEntradas.append(
                    anteriores[entrada.id] ?? entrada)
                retirados.append(entrada.id)
                return true
            }
            // Lo asociado al SINID (copias hechas desde su
            // página sin perfil, carátula propia, y si los
            // hubiera mods/trucos/disposición/asignaciones)
            // pasa al title ID de verdad: antes quedaba
            // colgando del SINID, que además volvía como
            // huérfano oculto con las copias dentro y el
            // juego 04… sin ellas.
            for retirado in retirados
            where retirado != detectado.titleID {
                idsRetirados04.insert(retirado)
                for i in superficie.mods.indices
                where superficie.mods[i].juegoID == retirado {
                    superficie.mods[i].juegoID = detectado.titleID
                }
                for i in superficie.trucos.indices
                where superficie.trucos[i].juegoID == retirado {
                    superficie.trucos[i].juegoID = detectado.titleID
                }
                for i in superficie.copiasPartida.indices
                where superficie.copiasPartida[i].juegoID
                    == retirado {
                    superficie.copiasPartida[i].juegoID =
                        detectado.titleID
                }
                if superficie.disposicionesPorJuego[
                    detectado.titleID] == nil {
                    superficie.disposicionesPorJuego[
                        detectado.titleID] =
                        superficie.disposicionesPorJuego[retirado]
                }
                superficie.disposicionesPorJuego[retirado] = nil
                if superficie.amiiboPorJuego[
                    detectado.titleID] == nil {
                    superficie.amiiboPorJuego[detectado.titleID] =
                        superficie.amiiboPorJuego[retirado]
                }
                superficie.amiiboPorJuego[retirado] = nil
                if superficie.usuarioPorJuego[
                    detectado.titleID] == nil {
                    superficie.usuarioPorJuego[detectado.titleID] =
                        superficie.usuarioPorJuego[retirado]
                }
                superficie.usuarioPorJuego[retirado] = nil
                if !Self.moverPartidasRetirado(
                    de: retirado, a: detectado.titleID) {
                    avisoEscaneo = "No se pudieron mover todas "
                        + "las partidas de «\(retirado)» a su title "
                        + "ID; alguna puede seguir en Archivos "
                        + "› Peanuts › saves con el nombre viejo."
                }
                // La carátula de la carpeta también: quedaba
                // bajo el SINID retirado y el juego 04…
                // entraba sin ella hasta el próximo escaneo
                // que la volviera a leer como SINID.
                if nuevasCaratulas[detectado.titleID] == nil,
                   let datos = nuevasCaratulas[retirado] {
                    nuevasCaratulas[detectado.titleID] = datos
                }
                nuevasCaratulas[retirado] = nil
                if caratulasPropias[retirado] != nil,
                   caratulasPropias[detectado.titleID] != nil {
                    // El destino ya tiene carátula propia:
                    // la del SINID retirado quedaba en
                    // memoria y el bucle final la resucitaba
                    // en caratulas bajo un id ya fuera de
                    // la biblioteca (r30). Gana la del
                    // destino y la retirada se borra.
                    caratulasPropias[retirado] = nil
                    if let carpeta = Self.carpetaCaratulas,
                       !PartidasJuegoView.esEnlace(carpeta) {
                        let nombreSeguro = Self.nombreBase64Seguro(retirado)
                        borrarSoloArchivo(
                            carpeta.appendingPathComponent(
                                nombreSeguro + ".img"))
                    }
                } else if let datos = caratulasPropias[retirado],
                   caratulasPropias[detectado.titleID] == nil,
                   guardarCaratulaPropia(
                       id: detectado.titleID, datos: datos) {
                    caratulasPropias[retirado] = nil
                    if let carpeta = Self.carpetaCaratulas,
                       !PartidasJuegoView.esEnlace(carpeta) {
                        let nombreSeguro = Self.nombreBase64Seguro(retirado)
                        borrarSoloArchivo(
                            carpeta.appendingPathComponent(
                                nombreSeguro + ".img"))
                    }
                }
            }
            if nueva.count != antes {
                indiceNueva = Dictionary(
                    uniqueKeysWithValues: nueva.enumerated().map {
                        ($0.element.id, $0.offset)
                    })
            }
            // Si ya había entrada con el title ID, la
            // SINID retirada no le pasaba sus ajustes ni
            // su tiempo: desaparecía sin quedar huérfana
            // y se perdían (r30). Se funden: tiempo
            // sumado, fechas extremas y ajustes del SINID
            // solo si el destino nunca los tocó.
            func fundirRetiradas(en destino: inout JuegoBiblioteca) {
                for retirada in retiradasEntradas {
                    // Tope de 100 años también al
                    // fundir (r238-07.8), como en el
                    // decode y al guardar la sesión:
                    // la suma sin acotar pasaba el
                    // tope en memoria y se enseñaba
                    // tal cual hasta el próximo
                    // decode. Sumandos acotados a
                    // 0–tope: ni negativo ni desborde
                    // aunque un valor en memoria ya
                    // viniera fuera.
                    destino.tiempoJugadoSegundos = min(
                        3_155_760_000,
                        min(3_155_760_000, max(
                            0, destino.tiempoJugadoSegundos))
                        + min(3_155_760_000, max(
                            0, retirada.tiempoJugadoSegundos)))
                    if retirada.ultimaSesionSegundos > 0,
                       destino.ultimaSesionSegundos == 0 {
                        destino.ultimaSesionSegundos =
                            retirada.ultimaSesionSegundos
                    }
                    if let ultimo = retirada.ultimoJugado,
                       destino.ultimoJugado == nil
                           || ultimo > destino.ultimoJugado! {
                        destino.ultimoJugado = ultimo
                    }
                    if retirada.fechaAnadido != .distantPast,
                       destino.fechaAnadido == .distantPast
                        || retirada.fechaAnadido
                            < destino.fechaAnadido {
                        destino.fechaAnadido =
                            retirada.fechaAnadido
                    }
                    if destino.ajustes == AjustesJuego(),
                       retirada.ajustes != AjustesJuego() {
                        destino.ajustes = retirada.ajustes
                    }
                }
            }
            if let i = indiceNueva[detectado.titleID] {
                fundirRetiradas(en: &nueva[i])
                var rutasYa = Set(nueva[i].archivos.map(\.rutaRelativa))
                for archivo in detectado.archivos
                where rutasYa.insert(archivo.rutaRelativa).inserted {
                    nueva[i].archivos.append(archivo)
                }
                // Fundir sin reordenar dejaba archivoBase y
                // la versión en la copia que el escaneo
                // principal hubiera puesto primero.
                nueva[i].archivos = ordenArchivos(
                    nueva[i].archivos,
                    perfil: catalogoPorID[detectado.titleID])
                if let version = nueva[i].archivoBase?
                    .versionDetectada {
                    nueva[i].versionDetectada = version
                }
                // El estado también se recalcula con lo
                // fundido: la versión del base 04… podía
                // ser no probada y la entrada seguía
                // «Falta construir» sin aviso, o un
                // encolado perdía su «construyendo».
                let perfil04 = catalogoPorID[detectado.titleID]
                if RutasJuego.packListo(
                       titleID: detectado.titleID)
                    || nueva[i].archivos.contains(
                        where: { $0.tipo == .construido }) {
                    nueva[i].estado = .listo
                } else if nueva[i].estado == .construyendo,
                          ConstructorJuego.compartido
                              .motivoSiYaEnCola(
                                  titleID: detectado.titleID,
                                  nombre: nueva[i].catalogo
                                      .nombre) != nil {
                    nueva[i].estado = .construyendo
                } else if let version = nueva[i].versionDetectada,
                          let perfil04,
                          !perfil04.versionConPerfil(version) {
                    nueva[i].estado = .versionNoProbada
                } else if nueva[i].estado == .listo
                            || nueva[i].estado == .construyendo
                            || nueva[i].estado == .error
                            || nueva[i].estado
                                == .versionNoProbada {
                    nueva[i].estado = .importado
                }
                continue
            }
            let perfil = catalogoPorID[detectado.titleID]
            let catalogo = perfil ?? JuegoCatalogo(
                titleID: detectado.titleID, nombre: detectado.nombre,
                versiones: [])
            var juego = heredada ?? JuegoBiblioteca(catalogo: catalogo)
            // firstSeen, como la vía 01… (r71).
            if heredada == nil
                || juego.fechaAnadido == .distantPast {
                let ahora = Date()
                if let fecha = detectado.fechaArchivo,
                   fecha.timeIntervalSince1970 > 0,
                   fecha <= ahora {
                    juego.fechaAnadido = fecha
                } else {
                    juego.fechaAnadido = ahora
                }
            }
            if heredada?.id == detectado.titleID {
                fundirRetiradas(en: &juego)
            }
            juego.catalogo = catalogo
            juego.tienePerfil = perfil != nil
            juego.archivos = ordenArchivos(detectado.archivos,
                                           perfil: perfil)
            juego.versionDetectada = juego.archivoBase?
                .versionDetectada
                ?? detectado.archivos
                    .compactMap(\.versionDetectada).first
            if RutasJuego.packListo(titleID: detectado.titleID)
                || detectado.archivos.contains(where: { $0.tipo == .construido }) {
                juego.estado = .listo
            } else if juego.estado == .construyendo,
                      ConstructorJuego.compartido
                          .motivoSiYaEnCola(
                              titleID: detectado.titleID,
                              nombre: catalogo.nombre) != nil {
                // Igual que la vía 01… (r28): encolado de
                // verdad no vuelve a «Falta construir» ni
                // a «Versión no probada» por un escaneo.
                juego.estado = .construyendo
            } else if let version = juego.versionDetectada,
                      perfil != nil,
                      !catalogo.versionConPerfil(version) {
                // Igual que la vía 01…: la vía 04… no marcaba
                // la versión no probada y el juego parecía
                // listo para construir sin el aviso.
                juego.estado = .versionNoProbada
            } else if juego.estado == .listo || juego.estado == .construyendo
                        || juego.estado == .error
                        || juego.estado == .versionNoProbada {
                juego.estado = .importado
            }
            indiceNueva[juego.id] = nueva.count
            nueva.append(juego)
        }
        // Huérfanas: entradas que este escaneo no detectó (carpeta
        // movida, disco fuera, archivo renombrado) se conservan con
        // sus ajustes, tiempo jugado y carátula en vez de borrarse;
        // si su pack sigue en Documents, quedan listas para jugar.
        // Quedan ocultas tras su interruptor (los «hidden» del
        // original) y solo desaparecen si el jugador las quita a mano.
        var detectadas = Set(nueva.map(\.id))
        // Huérfanos en la misma pasada
        // (r186-07.9): Set(biblioteca.map)
        // y dos subtracting montaban tres
        // conjuntos de hasta 10 000 por
        // escaneo para lo que el bucle de
        // abajo ya juzga juego a juego.
        // Mismo conjunto y mismas
        // huérfanas en orden.
        var huerfanosAhora: Set<String> = []
        for anterior in biblioteca
        where !detectadas.contains(anterior.id)
            && !idsRetirados04.contains(anterior.id) {
            huerfanosAhora.insert(anterior.id)
            detectadas.insert(anterior.id)
            var huerfana = anterior
            if RutasJuego.packListo(titleID: huerfana.id) {
                huerfana.estado = .listo
            }
            nueva.append(huerfana)
            if let datos = caratulas[huerfana.id] {
                nuevasCaratulas[huerfana.id] = datos
            }
        }
        idsHuerfanos = huerfanosAhora
        // Solo ids que siguen en la biblioteca: una
        // carátula propia de un id retirado no resucita.
        // Detectadas más huérfanas en el mismo
        // conjunto (r188-07.10): union copiaba
        // hasta 10 000 ids por escaneo para
        // añadir las huérfanas que el bucle de
        // arriba ya insertaba una a una.
        let idsNueva = detectadas
        for (id, datos) in caratulasPropias
        where idsNueva.contains(id) {
            nuevasCaratulas[id] = datos
        }
        caratulas = nuevasCaratulas
        // Clave una vez por juego (r188-07.1):
        // antesNombreJava transformaba unidad
        // a unidad (con cerrojo en las no
        // ASCII) en cada comparación al
        // ordenar hasta 10 000 juegos por
        // escaneo; la clave de Vistas da el
        // mismo orden y empates (sorted es
        // estable).
        biblioteca = nueva
            .map { (clave: claveNombreJava(
                        $0.catalogo.nombre),
                    juego: $0) }
            .sorted {
                // Empate de nombre por title ID
                // (r256-07.1): sin desempate
                // mandaba el orden de llegada
                // (escaneo y huérfanos al final)
                // y dos juegos con la misma
                // clave se cambiaban entre
                // escaneos.
                if $0.clave != $1.clave {
                    return $0.clave
                        .lexicographicallyPrecedes(
                            $1.clave)
                }
                return antesUTF16($0.juego.id,
                                  $1.juego.id)
            }
            .map { $0.juego }
        // Si el constructor tiene un trabajo en curso o recién
        // terminado, su estado manda sobre lo que el escaneo dedujo.
        let constructor = ConstructorJuego.compartido
        if !constructor.titleIDActual.isEmpty {
            sincronizarEstadoConstructor(titleID: constructor.titleIDActual,
                                         estado: constructor.estado)
        }
    }

    // MARK: Subcarpetas ilegibles y title ID 04…

    /// Un juego con title ID 04… encontrado en la carpeta (ver
    /// `revisarCarpeta`): entra en la biblioteca con su ID de verdad.
    struct Detectado04 {
        var titleID: String
        var nombre: String
        var archivos: [ArchivoJuego] = []
        var fechaArchivo: Date? = nil
    }

    /// Recorre la carpeta como el escaneo (6 niveles, sin ocultos) y
    /// recoge lo que este no dice: las subcarpetas que no se pueden
    /// leer —sin esto sus juegos faltarían sin explicación— y los
    /// archivos y carpetas de juego cuyo nombre trae un title ID
    /// 04… de 16 hex, que la regex del escaneo (solo 01…) no acepta.
    /// La raíz no se cuenta: si ella es ilegible manda `errorRaiz`.
    nonisolated private static func revisarCarpeta(
        _ raiz: URL,
        cancelado: @escaping () -> Bool = { false })
        -> (ilegibles: [String], detectados04: [Detectado04]) {
        var ilegibles: [String] = []
        var porID: [String: Int] = [:]
        // Carpetas canónicas ya recorridas, como el escaneo:
        // enlaces simbólicos ramificados repetían subárboles
        // hasta colgar la revisión (profundidad 6 no basta).
        var visitadas: Set<String> = []
        var detectados: [Detectado04] = []
        var entradasVisitadas = 0
        var archivosVistos: Set<String> = []
        let extensionesJuego: Set<String> = ["nsp", "xci", "nsz", "xcz", "nup"]

        func registrar(titleID: String, nombre: String,
                       archivo: ArchivoJuego,
                       fecha: Date? = nil) {
            // Mismos topes que el escaneo principal.
            if let i = porID[titleID] {
                guard detectados[i].archivos.count < 4096
                else { return }
            } else {
                guard detectados.count < 10_000 else { return }
            }
            if let i = porID[titleID] {
                if archivosVistos.insert(
                    titleID + "\u{1}" + archivo.rutaRelativa).inserted {
                    detectados[i].archivos.append(archivo)
                }
                if let fecha,
                   detectados[i].fechaArchivo == nil
                    || fecha < detectados[i].fechaArchivo! {
                    detectados[i].fechaArchivo = fecha
                }
            } else {
                archivosVistos.insert(
                    titleID + "\u{1}" + archivo.rutaRelativa)
                porID[titleID] = detectados.count
                detectados.append(Detectado04(
                    titleID: titleID,
                    nombre: EscaneoBiblioteca.nombreLimpio(nombre),
                    archivos: [archivo],
                    fechaArchivo: fecha))
            }
        }

        // La misma ruta relativa que el escaneo principal:
        // con otra cuenta (/var frente a /private/var,
        // subcarpeta enlazada) la entrada SINID del mismo
        // archivo no casaba y no se retiraba, y el juego
        // 04… duplicaba al sin ID.
        func relativa(_ url: URL) -> String {
            EscaneoBiblioteca.rutaRelativa(url, desde: raiz)
        }

        /// Title ID 04… de 16 hex en el nombre, sin pegarse a más hex.
        func titleID04(en nombre: String) -> String? {
            // Sin regex (r187-07.3): el patrón
            // se compilaba por entrada de la
            // revisión (hasta 200 000). Mismo
            // primer «04» + 14 hex sin hex
            // pegado a ningún lado; un byte no
            // ASCII nunca es hex, como el
            // carácter que lo lleva.
            let bytes = [UInt8](nombre.utf8)
            guard bytes.count >= 16 else { return nil }
            func esHex(_ byte: UInt8) -> Bool {
                (48...57).contains(byte)
                    || (65...70).contains(byte)
                    || (97...102).contains(byte)
            }
            for i in 0...(bytes.count - 16)
            where bytes[i] == 48 && bytes[i + 1] == 52 {
                if i > 0, esHex(bytes[i - 1]) { continue }
                if i + 16 < bytes.count,
                   esHex(bytes[i + 16]) { continue }
                if bytes[(i + 2)..<(i + 16)]
                    .allSatisfy(esHex) {
                    return String(decoding: bytes[
                        i..<(i + 16)].map {
                            (97...102).contains($0)
                                ? $0 - 32 : $0
                        }, as: UTF8.self)
                }
            }
            return nil
        }

        func esCarpetaDeJuego(_ url: URL) -> Bool {
            let fm = FileManager.default
            if fm.fileExists(atPath: url.appendingPathComponent(
                "nsp-direct.tsv").path) { return true }
            for marca in ["romfs", "exefs", "base", "updates"] {
                var esCarpeta: ObjCBool = false
                if fm.fileExists(
                    atPath: url.appendingPathComponent(marca).path,
                    isDirectory: &esCarpeta), esCarpeta.boolValue {
                    return true
                }
            }
            return false
        }

        // Marcador de parte en una pasada
        // (r188-07.5): uppercased() copiaba el
        // nombre entero y cinco contains lo
        // reescaneaban por archivo de la
        // revisión (hasta 200 000 entradas).
        // En ASCII, plegar a-z y buscar los
        // cinco marcadores dice lo mismo, con
        // actualización mandando sobre DLC
        // esté donde esté; con no ASCII manda
        // el uppercased() de siempre.
        func tipoMarcador(_ nombre: String)
            -> TipoArchivoJuego {
            let bytes = [UInt8](nombre.utf8)
            if bytes.contains(where: { $0 >= 128 }) {
                let mayusculas = nombre.uppercased()
                return mayusculas.contains("[UPD]")
                    || mayusculas.contains("(UPD)")
                    || mayusculas.contains("[UPDATE]")
                    ? .actualizacion
                    : mayusculas.contains("[DLC]")
                        || mayusculas.contains("(DLC)")
                        ? .dlc : .base
            }
            func casa(_ inicio: Int,
                      _ marcador: [UInt8]) -> Bool {
                guard inicio + marcador.count
                    <= bytes.count else { return false }
                for k in marcador.indices {
                    var byte = bytes[inicio + k]
                    if (97...122).contains(byte) {
                        byte -= 32
                    }
                    if byte != marcador[k] {
                        return false
                    }
                }
                return true
            }
            var esDLC = false
            for i in bytes.indices
            where bytes[i] == 91 || bytes[i] == 40 {
                if casa(i, [91, 85, 80, 68, 93])
                    || casa(i, [40, 85, 80, 68, 41])
                    || casa(i, [91, 85, 80, 68, 65,
                                84, 69, 93]) {
                    return .actualizacion
                }
                if casa(i, [91, 68, 76, 67, 93])
                    || casa(i, [40, 68, 76, 67, 41]) {
                    esDLC = true
                }
            }
            return esDLC ? .dlc : .base
        }

        func recorrer(_ directorio: URL, profundidad: Int,
                      titleIDPadre: String?) {
            guard !cancelado(), profundidad <= 6 else { return }
            let canonica = directorio.resolvingSymlinksInPath()
                .standardizedFileURL.path
            guard visitadas.insert(canonica).inserted else { return }
            guard let listado = hijosSuperficiales(
                directorio,
                maximo: max(0, 200_001 - entradasVisitadas),
                saltarOcultos: true) else {
                if profundidad > 0, ilegibles.count < 50 {
                    ilegibles.append(relativa(directorio))
                }
                return
            }
            let entradas = listado.hijos
            // Mismo presupuesto que el escaneo: esta revisión
            // corre también cuando aquel aborta.
            entradasVisitadas += entradas.count
            guard !listado.truncado,
                  entradasVisitadas <= 200_000 else { return }
            // Nombre una vez (r187-07.4):
            // lastPathComponent por comparación
            // al ordenar cada carpeta de la
            // revisión (hasta 200 000 entradas).
            // Y el nombre ligado se usa
            // (r188-07.4): se desechaba y
            // lastPathComponent se rehacía por
            // entrada tras ordenar.
            for (entrada, nombre) in entradas
                .map({ ($0, $0.lastPathComponent) })
                .sorted(by: {
                    antesUTF16($0.1, $1.1)
                }) {
                let esCarpeta = (try? entrada.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if esCarpeta {
                    let id = titleID04(en: nombre) ?? titleIDPadre
                    if let id, esCarpetaDeJuego(entrada) {
                        registrar(
                            titleID: id, nombre: nombre,
                            archivo: ArchivoJuego(
                                nombre: nombre,
                                rutaRelativa: relativa(entrada),
                                formato: "carpeta", tipo: .carpeta,
                                versionDetectada:
                                    EscaneoBiblioteca.version(en: nombre)),
                            fecha: (try? entrada.resourceValues(
                                forKeys: [.contentModificationDateKey]))?
                                .contentModificationDate)
                    } else {
                        recorrer(entrada, profundidad: profundidad + 1,
                                 titleIDPadre: id)
                    }
                    continue
                }
                // Extensión desde el nombre ya
                // ligado (r189-07.4):
                // pathExtension repartía la ruta
                // y lowercased() copiaba la
                // extensión por entrada de la
                // revisión (hasta 200 000), y el
                // nombre sin extensión y el
                // formato se rehacían con
                // deletingPathExtension y
                // uppercased() por juego. La
                // extensión que casa es una de
                // cinco ASCII de tres letras:
                // ningún carácter no ASCII baja
                // a n/s/p/x/c/z/u (solo K baja a
                // k e İ a i+marca), así que
                // bajar en ASCII tras el último
                // punto —que no abra el nombre,
                // como pathExtension— da el
                // mismo veredicto, el mismo
                // nombre sin los últimos cuatro
                // caracteres y el mismo formato.
                let ext: String
                if let punto = nombre.lastIndex(of: "."),
                   punto > nombre.startIndex {
                    ext = minusculasASCII(
                        String(nombre[nombre.index(
                            after: punto)...]))
                } else {
                    ext = ""
                }
                guard extensionesJuego.contains(ext),
                      let id = titleID04(en: nombre) ?? titleIDPadre
                else { continue }
                // Mismo marcador de parte que el escaneo
                // principal: un [UPD]/[DLC] con el ID 04…
                // del base no es otro base.
                let tipo: TipoArchivoJuego = ext == "nup"
                    ? .construido
                    : tipoMarcador(nombre)
                registrar(
                    titleID: id,
                    nombre: String(nombre.dropLast(4)),
                    archivo: ArchivoJuego(
                        nombre: nombre, rutaRelativa: relativa(entrada),
                        formato: mayusculasASCII(ext),
                        tipo: tipo,
                        versionDetectada:
                            EscaneoBiblioteca.version(en: nombre)),
                    fecha: (try? entrada.resourceValues(
                        forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate)
            }
        }

        recorrer(raiz, profundidad: 0, titleIDPadre: nil)
        return (ilegibles, detectados)
    }
}

import Combine // r133 (06-2): ObservableObject/@Published abajo, no vía SwiftUI
import Darwin // r152-07.1: lstat abajo
import Foundation // r133 (06-2): URL/DateFormatter/Calendar abajo
import SwiftUI
import UniformTypeIdentifiers

/// Ajustes globales completos, fieles al original 0.2.3: 10 secciones con
/// barra lateral, un buscador para todo, explicación bajo las filas y
/// diálogos con «Predeterminado (…)» primero donde el original hereda.
/// Adaptaciones forzadas: GPU = fila informativa Metal (sin Turnip),
/// MetalFX en vez de SGSR/FSR, Online (Apagado también en Android: Nextendo cerró sus servidores), actualización
/// = comprobar + descargar IPA (sin autoactualización fingida).
/// Trabajo de kits del feed compartido entre las dos
/// instancias de Ajustes (pestaña y hoja desde
/// Biblioteca, r96): con el estado por instancia, bajar
/// un kit en la pestaña y abrir la hoja dejaba bajar el
/// mismo kit otra vez en paralelo —dos descargas, dos
/// segundos sí y dos instalaciones pisándose— y buscar
/// en una enseñaba «Buscando…» solo ahí. El kit sin
/// firmar pendiente sigue en su instancia (su diálogo
/// la atrapa si es hoja); aquí solo va que hay trabajo
/// y que un sí está esperando, para que la otra
/// instancia no arranque otro.
final class TrabajoKitsUI: ObservableObject {
    static let compartido = TrabajoKitsUI()
    @Published var buscando = false
    @Published var instalando: String?
    @Published var esperandoSi = false
    /// Fase de descarga del kit en curso (r105): solo
    /// ahí hay progreso que enseñar y cancelación que
    /// ofrecer; instalando, el trabajo ya no se para.
    @Published var descargandoKit = false
    var tareaDescargaKit: Task<Void, Never>?
    /// Búsqueda manual en curso (r106): con reintentos
    /// podía durar minutos sin forma de pararla.
    var tareaBusqueda: Task<Void, Never>?
    /// La instantánea enseñada también es compartida
    /// (r109-07.4): por instancia, buscar en la hoja
    /// dejaba la pestaña con la versión/acción vieja
    /// y abrir las dos hasheaba la guardada dos veces.
    @Published var feedKits: FeedKits.Instantanea?
    @Published var cargandoFeedGuardado = false
    /// UltimaBusqueda de cuando se cargó/buscó lo
    /// enseñado (r218-07.2); nil = aún no se cargó.
    var marcaFeedCargado: TimeInterval?
}

struct AjustesView: View {
    @EnvironmentObject var tienda: Tienda
    // Dynamic Type (r248-07.3/08.1): las filas
    // hechas a mano (deslizadores, kit del feed)
    // pasan a columna en tamanos accesibles;
    // en el resto, la fila de siempre.
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto
    @Environment(\.horizontalSizeClass)
    private var claseHorizontal // r258-08.2
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    /// La fila del kit se ve (r258-08.2):
    /// detalle en App y, en compacto, con
    /// el detalle empujado; si no, devolver
    /// el foco a su botón/progreso era
    /// mandarlo a un elemento que no está
    /// en pantalla y se perdía.
    private var filaKitVisible: Bool {
        seccion == "App"
            && (claseHorizontal != .compact
                || columnaCompacta == .detail)
    }
    @Environment(\.dismiss) private var cerrar
    var esHoja: Bool = false
    /// nil al abrir: en ancho compacto (iPhone en vertical)
    /// la barra lateral manda y tocar una sección empuja su
    /// detalle; con una sección ya elegida al abrir, el
    /// detalle tapaba la lista. En ancho regular el detalle
    /// enseña Biblioteca hasta que se elige otra.
    @State private var seccion: String?
    /// Columna en compacto (r240-07.1): tocar un
    /// resultado de búsqueda fijaba la sección sin
    /// empujar el detalle en iPhone vertical; la
    /// barra volvía a las secciones y había que
    /// tocarla otra vez. El resultado pide el
    /// detalle; volver atrás devuelve la barra.
    @State private var columnaCompacta:
        NavigationSplitViewColumn = .sidebar
    /// Foco VoiceOver de kits (r240-08.1/08.2):
    /// «Buscar kits ahora» se oculta a VoiceOver
    /// mientras busca y el botón del feed igual
    /// mientras baja; sin traspaso el foco caía
    /// al principio de la pantalla justo al
    /// empezar el trabajo que se acababa de pedir.
    @AccessibilityFocusState private var focoKits: String?
    @State private var busqueda = ""
    @State private var aviso: String?
    @State private var mostrandoAyuda = false
    @State private var resultadoSonda: PuenteMotor.Sonda?
    @ObservedObject private var trabajoKits =
        TrabajoKitsUI.compartido
    /// Esta instancia arrancó la instalación en curso:
    /// solo ella queda atrapada si es hoja; la otra
    /// instancia enseña «Descargando…» pero se puede
    /// cerrar (r96, como buscar en r95).
    @State private var instalandoAqui = false
    /// Reabrir el asistente destruye esta vista y el
    /// segundo sí de un kit sin firmar se perdería
    /// (r97): sus botones se apagan con el motivo en
    /// pantalla, porque el aviso global de la guarda
    /// quedaría retenido bajo esta hoja si es hoja.
    private var reabrirBloqueado: Bool {
        trabajoKits.instalando != nil
            || trabajoKits.esperandoSi
            // También la importación manual
            // (r241-08.3): r240-08.3 apagó
            // este botón en Importar, pero
            // los de Ajustes seguían
            // encendidos y abrir el
            // asistente destruía la vista
            // que espera su aviso de fin.
            || ImportarView.hayImportacionKitEnCurso
    }
    /// Motivo del bloqueo, para etiqueta/nota/
    /// buscador: el del feed y el manual no son
    /// el mismo trabajo ni esperan en el mismo
    /// sitio (r241-08.3).
    private var motivoReabrirBloqueado: String {
        trabajoKits.instalando != nil
            || trabajoKits.esperandoSi
            ? "un kit se está descargando o espera "
                + "tu sí en App"
            : "se está importando un kit a mano"
    }
    /// Espejo de la compartida (r109-07.4).
    private var feedKits: FeedKits.Instantanea? {
        get { trabajoKits.feedKits }
        nonmutating set { trabajoKits.feedKits = newValue }
    }
    /// Kit del feed a la espera del sí del diálogo de descarga, kit
    /// tier 2 ya bajado a la espera de su sí, y el que se está
    /// bajando/instalando ahora (uno cada vez, como KitWork).
    @State private var kitPendiente: FeedKits.Entrada?
    @State private var kitSinFirmarPendiente: FeedKits.KitPreparado?
    @State private var mostrandoCatalogo = false
    @State private var mostrandoCambios = false
    @State private var importandoTema = false
    @State private var leyendoTema = false
    @State private var muestraAvisos = false
    @State private var exportandoRegistro = false
    /// Registro ya leído al abrir su hoja
    /// (r133-07.1): la hoja leía textoRegistro en
    /// cada render y PuenteMotor.registro() copia
    /// y redacta hasta 4 MB; con la hoja abierta,
    /// cualquier cambio de la tienda lo releía.
    @State private var registroCompartido: String?
    /// `kits_next` (encendido por defecto) y
    /// `companions_auto` (apagado) del original: se guardan
    /// con las mismas claves que usa el feed; el motor de
    /// descarga de iOS aún no los lee y la fila lo declara.
    // Booleanos estrictos como permitido/datosMoviles
    // (r108-07.3): «true»/1 de una preferencia restaurada
    // encendía companions y con él la fila de datos
    // móviles sin haber encendido nada. El defecto solo
    // vale si la clave falta.
    @State private var kitsSiguientes =
        FeedKits.boolEstricto("pnk_feed.kits_next",
                              defecto: true)
    @State private var companionsAutomaticos =
        FeedKits.boolEstricto("pnk_feed.companions_auto")
    private var cargandoFeedGuardado: Bool {
        get { trabajoKits.cargandoFeedGuardado }
        nonmutating set {
            trabajoKits.cargandoFeedGuardado = newValue
        }
    }
    /// Espejos del permiso del feed, como fotos amiibo y
    /// kits de mods: ligados directos a UserDefaults, el
    /// interruptor cambiaba el valor guardado pero la
    /// vista no se enteraba y «Kits por adelantado» /
    /// «Usar datos móviles» no aparecían (o no se iban)
    /// hasta salir y volver a Ajustes.
    @State private var buscarKitsFeed = FeedKits.permitido
    @State private var modoKitsFeed = FeedKits.modo
    @State private var datosMovilesFeed = FeedKits.datosMoviles

    static let secciones = ["Biblioteca", "Consola", "Gráficos", "Controles",
                            "Pantallas", "Usuarios", "App", "Ayuda",
                            "Desarrollador", "Acerca de"]
    private static let iconos = ["books.vertical", "gamecontroller", "display",
                                 "hand.tap", "rectangle.on.rectangle", "person.2",
                                 "app", "questionmark.circle", "hammer", "info.circle"]
    // Opciones fijas de los selectores una
    // vez (r155-07.10): los literales y
    // allCases se reconstruían en cada
    // render de su sección. Mismos valores
    // y orden; «Pequeño/Normal/Grande» lo
    // comparten tres selectores.
    private static let modosConsola =
        AjustesJuego.ModoConsola.allCases
    private static let reescaladores = Reescalador.allCases
    private static let limitesFpsGlobal = [60, 30, 20, 15]
    private static let botonesMenuRapido = [
        "Inicio del mando", "− y + mantenidos",
        "Ambos (como el original)", "Apagado"]
    private static let tamanosMenu = [
        "Pequeño", "Normal", "Grande"]
    private static let aperturasMenu = [
        "Dos menús", "Un menú a la derecha"]
    private static let sinCompanion = [
        "Estadísticas en vivo", "Carátula", "Nada"]
    private static let formasPantalla = ["Ajustar", "Estirar"]
    private static let posicionesPantalla = [
        "Centro", "Arriba", "Abajo"]
    private static let rotacionesPantalla = [
        "Horizontal", "Horizontal fija",
        "Horizontal invertida fija", "Automática"]
    private static let vistasInicio = [
        "Cuadrícula", "Fila", "Compacta", "Carrusel",
        "Carátulas"]
    private static let posicionesAvisos = [
        "Centro arriba", "Arriba a la izquierda",
        "Arriba a la derecha", "Abajo a la izquierda",
        "Centro abajo", "Abajo a la derecha"]
    private static let segundosAvisos = [2.0, 3.0, 5.0, 8.0]
    private static let destinosReabrir = [
        "Biblioteca", "Importar"]

    // Formateadores una vez (r137-07.3): se creaba
    // un DateFormatter por render de App/Acerca de
    // y por tecla al buscar «Fecha y hora». Con
    // cerrojo, como AmiiboBase: DateFormatter no
    // es seguro entre hilos. La zona se relee en
    // cada uso: cacheada al nacer, viajar con la
    // app abierta enseñaba la hora de antes.
    private static let cerrojoFormatoFecha = NSLock()
    // Plegado del índice cacheado (r138-07.2):
    // plano() hace un folding por llamada
    // (r144-07.1 quitó los 46 reemplazos) y
    // resultados lo llamaba
    // sobre título/sección/grupo/claves de las
    // ~165 filas en cada tecla, aunque ese texto
    // estático nunca cambia. Solo se cachea lo
    // estático (tope 1024); lo dinámico
    // (consulta, conteo, feed) sigue sin cachear.
    private static let cerrojoPlano = NSLock()
    nonisolated(unsafe) private static var cachePlano:
        [String: String] = [:]
    // Planos por fila del indice, una vez
    // (r172-07.5): cada tecla pagaba cuatro
    // busquedas en cachePlano con su cerrojo
    // y hash por fila (~165), la clave
    // titulo|seccion concatenada dos veces
    // (grupo y claves) y grupoDeFila, aunque
    // titulo/seccion/grupo/claves son
    // estaticos. Alineados con indice; se
    // llenan en la primera busqueda con el
    // mismo planoEstatico de siempre.
    private static let cerrojoPlanosIndice = NSLock()
    nonisolated(unsafe) private static var
        planosIndice: [(String, String, String,
                        String)]?
    // Filas con conteo dinamico (r172-07.6):
    // el switch por titulo comparaba la fila
    // contra sus 30 casos en cada tecla,
    // tambien las ~135 sin conteo que caen
    // en default. Un hash dice si hay conteo
    // y el switch solo corre entonces, con
    // el mismo texto.
    private static let titulosConConteo: Set<String> = [
        "Juegos con perfil",
        "Usuarios",
        "Miis",
        "Colección amiibo",
        "Mis informes",
        "Almacenamiento",
        "Kits de construcción",
        "Juegos encontrados",
        "Carpeta de juegos",
        "Claves",
        "Firmware",
        "Jugado",
        "Tamaño de la imagen",
        "Atenuación",
        "JIT ejecutable",
        "Arena del loader",
        "Resellado tras ejecutar",
        "Alias escribible (vm_remap)",
        "Alias de página RX",
        "Memoria disponible",
        "Huella física",
        "Techo aproximado",
        "Versión",
        "Buscar kits ahora",
        "Fecha y hora",
        "Volver a escanear",
        "Idioma de la consola",
        "Tema",
        "Experiencia suave",
        "Sonda JIT y memoria",
    ]
    // Una sola entrada para el conteo dinámico
    // grande (r145-07.3): el de «Mis informes» une
    // nombre e informe de hasta 10 000 juegos
    // (~2,6 MB) y plano() lo plegaba entero en
    // cada tecla. Una entrada, no el diccionario:
    // cada cambio de informes dejaría otra copia
    // de megas retenida hasta el tope de 1024.
    nonisolated(unsafe) private static var
        cachePlanoDinamico: (String, String)?
    // Plegado de nombre/title ID del feed
    // cacheado (r151-07.8): el buscador
    // repliega las 5 000 entradas en cada
    // tecla y un nombre no ASCII paga el
    // folding ICU entero; el título es
    // función pura del texto. Caché propia
    // (no la estática, que el feed llenaría
    // y dejaría fuera el índice), acotada en
    // entradas y bytes de clave.
    private static let cerrojoPlanoFeed = NSLock()
    nonisolated(unsafe) private static var
        cachePlanoFeed: [String: String] = [:]
    // Veredicto de direccionKitValida cacheado
    // (r148-07.1): es función pura de la URL y de
    // la base del jugador, pero el buscador lo
    // pagaba por entrada (5 000: URL(string:) +
    // urlValida con su host en minúsculas y sus
    // etiquetas) en cada tecla, y la fila visible
    // dos veces por render entre detalle y
    // puede-descargar. Tope de entradas y de
    // bytes de clave retenidos, con cerrojo.
    private static let cerrojoDireccion = NSLock()
    /// Clave de la caché de dirección como
    /// struct (r181-07.9): era un [String?]
    /// nuevo por entrada y render/tecla,
    /// con el puerto convertido a String,
    /// hasheado entero también en acierto
    /// (5 000 entradas en el buscador).
    /// Mismo veredicto cacheado; nil no
    /// es «» en anfitrión ni puerto.
    private struct ClaveDireccion: Hashable {
        let url: String
        let anfitrion: String?
        let puerto: Int?
        // Hash acotado (r191-08.10): el
        // sintetizado hasheaba la URL
        // entera (hasta 2 048 bytes) y el
        // anfitrión en cada fila y tecla,
        // también en acierto de caché
        // (5 000 entradas). Se hashean
        // largo y extremos; la igualdad
        // sigue siendo la entera, así que
        // una colisión de extremos solo
        // paga la comparación completa.
        // Mismo veredicto cacheado.
        func hash(into hasher: inout Hasher) {
            // Sin largos (r199-07.9):
            // utf8.count recorría la URL y
            // el anfitrión enteros por fila
            // y tecla (5 000) solo para el
            // hash; extremos y puerto ya
            // reparten y la igualdad sigue
            // siendo la entera.
            for byte in url.utf8.prefix(64) {
                hasher.combine(byte)
            }
            for byte in url.utf8.suffix(64) {
                hasher.combine(byte)
            }
            if let anfitrion {
                for byte in anfitrion.utf8.prefix(64) {
                    hasher.combine(byte)
                }
            }
            hasher.combine(puerto)
        }
    }
    nonisolated(unsafe) private static var
        cacheDireccion: [ClaveDireccion: Bool] = [:]
    nonisolated(unsafe) private static var
        bytesCacheDireccion = 0

    /// Presión de memoria (r243-07.1): el aviso
    /// de iOS solo soltaba el asignador del
    /// motor; estas cachés puras retenían el
    /// conteo dinámico (~2,6 MB y su plegado),
    /// hasta 4 MiB de direcciones y los
    /// plegados del feed/índice hasta morir el
    /// proceso. Se sueltan y se recalculan
    /// igual al volver a buscar; ningún texto
    /// ni veredicto cambia.
    static func soltarCachesPresion() {
        cerrojoPlano.lock()
        cachePlano = [:]
        cachePlanoDinamico = nil
        cerrojoPlano.unlock()
        cerrojoPlanosIndice.lock()
        planosIndice = nil
        cerrojoPlanosIndice.unlock()
        cerrojoPlanoFeed.lock()
        cachePlanoFeed = [:]
        cerrojoPlanoFeed.unlock()
        cerrojoDireccion.lock()
        cacheDireccion = [:]
        bytesCacheDireccion = 0
        cerrojoDireccion.unlock()
    }

    /// Application Support/kits, una vez
    /// (r152-07.1): fm.urls por kit pelado
    /// que no existía, en cada render/tecla.
    private static let soporteKits: String? =
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first?
            .appendingPathComponent("kits").path
    private static let formateadorFechaHora: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "es_ES")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
    // Locale/calendario del DatePicker una
    // vez (r154-07.10): se construían en
    // cada render de Consola con fecha
    // concreta.
    private static let localeEspanol =
        Locale(identifier: "es_ES")
    // r230 (07-3): copia con la zona de ahora, no la
    // de cuando nació el estático: viajar con la app
    // viva dejaba el DatePicker en la zona de antes.
    private static var calendarioGregoriano: Calendar {
        var calendario = Calendar(identifier: .gregorian)
        calendario.timeZone = TimeZone.autoupdatingCurrent
        // Semana en lunes (r257-07.2): el gregoriano
        // a secas nace en domingo y el DatePicker
        // en español abría la semana en domingo,
        // contra el resto de fechas es_ES.
        calendario.locale = Locale(identifier: "es_ES")
        calendario.firstWeekday = 2
        calendario.minimumDaysInFirstWeek = 4
        return calendario
    }
    private static let formateadorFecha: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "es_ES")
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private static func fechaLegible(_ fecha: Date,
                                     conHora: Bool) -> String {
        cerrojoFormatoFecha.lock()
        defer { cerrojoFormatoFecha.unlock() }
        let formato = conHora
            ? formateadorFechaHora : formateadorFecha
        formato.timeZone = TimeZone.autoupdatingCurrent
        return formato.string(from: fecha)
    }

    /// Índice del buscador global: fila → sección, como SettingsSearch.
    private static let indice: [(String, String)] = [
        ("Carpeta de juegos", "Biblioteca"), ("Carpeta de partidas", "Biblioteca"),
        ("Volver a escanear", "Biblioteca"),
        ("Solo mientras carga", "Biblioteca"), ("Construir de noche", "Biblioteca"),
        ("Ignorar PC", "Biblioteca"), ("Cargar NSP/XCI directamente", "Biblioteca"),
        ("Almacenamiento", "Biblioteca"),
        ("Tiempo jugado", "Biblioteca"),
        ("Claves", "Consola"), ("Firmware", "Consola"),
        ("Idioma de la consola", "Consola"), ("Hora del día", "Consola"),
        ("Driver de GPU", "Gráficos"), ("Modo consola", "Gráficos"),
        ("Escala de resolución", "Gráficos"),
        ("Reescalador", "Gráficos"), ("Nitidez", "Gráficos"),
        ("Filtro CRT", "Gráficos"), ("Resolución dinámica", "Gráficos"),
        ("Límite de fps", "Gráficos"), ("Generación de fotogramas", "Gráficos"),
        ("Usar núcleos rápidos", "Gráficos"), ("Aprender shaders jugando", "Gráficos"),
        ("Superposición", "Gráficos"),
        ("Mandos", "Controles"), ("Mando en pantalla", "Controles"),
        ("Panel en el juego", "Controles"), ("Botón de menú rápido", "Controles"),
        ("Juegos sin companion", "Pantallas"),
        ("Companion junto al juego", "Pantallas"), ("Rotación de pantalla", "Pantallas"),
        ("Mantener pantalla encendida preparando", "Pantallas"),
        ("Usuarios", "Usuarios"), ("Miis", "Usuarios"), ("amiibo", "Usuarios"),
        ("Editor táctil", "Controles"), ("Disposición táctil", "Controles"),
        ("Kits de construcción", "App"), ("Companions", "App"),
        ("Kits para la próxima versión", "App"),
        ("Companions automáticos", "App"),
        ("Usar datos móviles", "App"),
        ("Tamaño de la imagen", "Pantallas"),
        ("Tamaño del menú", "Controles"),
        ("Texto del menú", "Controles"),
        ("Se abre como", "Controles"),
        ("Empezar en pausa", "Controles"),
        ("Cuando un juego busca un amiibo", "Usuarios"),
        ("Vista de inicio", "App"), ("Tema", "App"), ("Vibración", "App"),
        ("Movimiento reducido", "App"), ("Sonidos de menú", "App"),
        ("Avisos emergentes", "App"), ("Pestaña de mods", "App"),
        ("Comprobar actualizaciones", "App"),
        ("Novedades", "App"), ("Actualizaciones beta", "App"),
        ("Experiencia suave", "App"), ("Pantalla de inicio", "App"),
        ("Comprobación de preparación", "Ayuda"), ("Autoprueba de gráficos", "Ayuda"),
        ("Sonda JIT y memoria", "Ayuda"), ("Buscar kits nuevos", "App"),
        ("Preguntas y respuestas", "Ayuda"), ("Compartir registro", "Ayuda"),
        ("Avanzado", "Desarrollador"),  // r121-07.9: sin alias duplicado
        ("Vista de desarrollador", "Desarrollador"),
        ("Mostrar fps", "Gráficos"), ("Filtro CRT en el panel companion", "Gráficos"),
        ("Gráfico de fotogramas", "Gráficos"),
        ("1 % más bajo", "Gráficos"),
        ("Estado térmico", "Gráficos"), ("Batería", "Gráficos"),
        ("RAM", "Gráficos"),
        ("Sonido del aviso", "App"), ("Lugar en los juegos", "App"),
        ("Tiempo del aviso", "App"), ("Tamaño del aviso", "App"),
        ("Avisos a la vez", "App"), ("Importar tema", "App"),
        ("Color de fondo", "App"), ("Atenuación", "App"),
        ("Jugar con el sonido de otras apps", "App"),
        ("Cuenta", "App"), ("Mandos conectados", "Controles"),
        ("Juegos con perfil", "Acerca de"), ("Versión", "Acerca de"),
        ("Créditos", "Acerca de"), ("Licencias", "Acerca de"),
        ("Buscar kits ahora", "App"), ("Kits por adelantado", "App"),
        ("Acento", "App"), ("Fondo", "App"),
        ("Mostrar opciones de desarrollador", "Desarrollador"),
        // Filas reales que el buscador no encontraba:
        // avisos de Experiencia suave, colección amiibo,
        // configuración inicial y packs (r62).
        ("Aviso de preparación de gráficos", "App"),
        ("Aviso del driver de gráficos", "App"),
        ("Colección amiibo", "Usuarios"),
        ("Cambiar en la configuración inicial", "Consola"),
        ("Packs construidos", "Biblioteca"),
        ("Fecha y hora", "Consola"),
        // Censo resto de r63: la fila de Usuarios, la
        // de Biblioteca y las de la sonda no salían
        // buscando su título (r64).
        ("Preguntar «¿Quién juega?» al abrir", "Usuarios"),
        ("Juegos encontrados", "Biblioteca"),
        ("JIT ejecutable", "Ayuda"),
        ("Alias escribible (vm_remap)", "Ayuda"),
        ("Memoria disponible", "Ayuda"),
        ("Huella física", "Ayuda"),
        // Censo resto r65: títulos reales que buscar
        // por sus palabras no encontraba.
        ("Compartir resultado de la sonda", "Ayuda"),
        ("Configuración inicial (carpetas, claves, firmware)",
         "Biblioteca"),
        // Grupos reales que buscar por su nombre no
        // encontraba: SettingsSearch busca el grupo
        // (r66).
        ("Carpetas", "Biblioteca"), ("Construcción", "Biblioteca"),
        ("Claves y firmware", "Consola"),
        ("Imagen", "Gráficos"), ("Velocidad", "Gráficos"),
        ("Táctil", "Controles"), ("Menú en el juego", "Controles"),
        ("Imagen", "Pantallas"),
        ("Para tus juegos", "App"),
        ("Aspecto", "App"), ("Sensación", "App"),
        ("Extras", "App"),
        ("Comprobaciones", "Ayuda"),
        ("Preguntas y registros", "Ayuda"),
        ("Pruebas", "Desarrollador"),
        ("Créditos y licencias", "Acerca de"),
        // Grupo Acerca de y títulos con paréntesis
        // exactos no salían (r67).
        ("Peanuts Native", "Acerca de"),
        // Grupos que faltaban y «Para tus juegos»
        // mandaba a Usuarios estando en App (r68).
        ("PC", "Biblioteca"), ("Espacio", "Biblioteca"),
        ("Idioma", "Consola"), ("Reloj", "Consola"),
        ("Driver", "Gráficos"),
        ("En el juego", "Controles"),
        ("Companion", "Pantallas"),
        ("Pantalla", "Pantallas"),
        ("Panel en el juego", "App"),
        ("Actualizaciones", "App"),
        // Censo r69: filas reales sin título en el
        // índice («Forma»/«Posición» de Pantallas solo
        // salían por su alias «…de la imagen», y
        // «Jugado» por el grupo «Tiempo jugado»).
        ("Forma", "Pantallas"), ("Posición", "Pantallas"),
        ("Jugado", "Biblioteca"),
        // Filas del original que faltaban y ahora se
        // declaran (r102-07): buscarlas por su nombre
        // tiene que llevar a su sección.
        ("Carpeta de actualizaciones y DLC", "Biblioteca"),
        ("Carpeta de construcción", "Biblioteca"),
        ("Carpeta de imágenes del frontend", "Biblioteca"),
        ("Carpeta del frontend", "Biblioteca"),
        ("Liberar espacio", "Biblioteca"),
        ("Resolución", "Gráficos"),
        ("Opciones de generación de fotogramas", "Gráficos"),
        ("Pantalla inferior", "Pantallas"),
        ("Intercambiar pantallas", "Pantallas"),
        ("Igualar brillo de la pantalla principal", "Pantallas"),
        ("Companion en una TV", "Pantallas"),
        ("TV y monitores", "Pantallas"),
        ("Organizar pantallas", "Pantallas"),
        ("Mis informes", "App"),
        ("Avisos de informes", "App"),
        ("Enviar informes", "App"),
        ("Enviar registro", "Ayuda"),
        // Censo r105: filas reales de la sonda y de
        // Acerca de que buscar por su título no
        // encontraba.
        ("Arena del loader", "Ayuda"),
        ("Resellado tras ejecutar", "Ayuda"),
        ("Alias de página RX", "Ayuda"),
        ("Techo aproximado", "Ayuda"),
        ("Licencia de la fuente (OFL)", "Acerca de"),
        ("Peanuts cracked", "Acerca de"),
        // Censo r110: filas de la búsqueda de kits
        // que buscar por su título no encontraba.
        ("Cancelar búsqueda", "App"),
        ("Buscando kits…", "App"),
    ]
    // Con conteo alineado con indice
    // (r195-07.7): contains hasheaba el
    // título de cada fila que no casaba
    // antes, en cada tecla. Mismo corte.
    private static let conConteoPorFila: [Bool] =
        indice.map { titulosConConteo.contains($0.0) }

    /// Palabras de la ayuda/valor de cada fila, como el
    /// texto que SettingsSearch del original también
    /// busca (título, sección, grupo, valor y ayuda):
    /// «prod.keys», «metal», «jit» o «invierno» no
    /// encontraban su fila buscando solo el título (r30).
    private static let clavesBusqueda: [String: String] = [
        // Términos de notas que faltaban
        // (r117-07.3): DM_PRESENT_UPSCALE/
        // DM_UPSCALER, GPL-3.0/nxnative/DmIOS,
        // Switch, Exportar y Display/Relación
        // de aspecto son visibles en pantalla.
        "Driver de GPU": "metal turnip vulkan graficos drivers descargables directos sin fingir drivers no hay",  // r122-07.8
        "Reescalador": "metalfx sgsr fsr bilineal vecino mas cercano nativo dm_present_upscale dm_upscaler present upscale equivalente original unico lector propio deja hacen mismo arranque bilineal interno vecino efecto",
        "Límite de fps": "fps fotogramas limite velocidad predeterminado (el de cada juego) el del juego 60 30 20 15 ritmo de presentacion modos concretos objetivo de su perfil 40 45 90 120 manda defecto",  // r122-07.8
        "Generación de fotogramas": "framegen fotogramas lossless lossless.dll dm_framegen viaja arranque metodo sobre metal apagarlo pagina sin como",  // r122-07.8
        "Superposición": "overlay pildora fps temperatura bateria ram apagado minimo normal completo personalizado consumo tabla tiempo por fotograma calidad original",
        "Mostrar fps": "fps pildora overlay",
        "Companion junto al juego": "companion segunda pantalla panel deslizable una sola pantalla segunda pantalla fingida tamano del panel efecto iphone ajuste pero manda vista previa real nada lee",
        "Rotación de pantalla": "rotacion airplay tv espejo pantalla horizontal horizontal fija horizontal invertida fija automatica",
        "Juegos sin companion": "companion estadisticas caratula estadisticas en vivo caratula nada frame companion ensena elegido original",
        // Términos de las notas que aún no llevaban
        // a su fila (r116-07.4), gemelo de
        // r115-07.4: BGTask/peanuts-kits/Wi-Fi/
        // datos reducidos/pestaña Importar son
        // visibles en la nota de Buscar kits.
        "Buscar kits nuevos": "pnk kit feed github descargar bgtask peanuts-kits wi-fi wifi datos reducidos pestana importar red sin coste punto de acceso personal una vez al dia segundo plano otro si permite correr comprueba peticion tuya importan",
        "Companions": "companion pantalla companera panel juego archivo automaticos se instalan desde archivo pagina de cada juego el panel ya esta en cada juego",
        "Companions automáticos": "companion automatico descargar se instalan actualizan solos una vez al dia descarga aun no los lee",
        // El título real lleva «…» («Importar tema…»,
        // «Elegir fecha y hora…»): buscarlo tal cual
        // partía la última palabra con los puntos y
        // no casaba con el título sin ellos.
        "Importar tema": "tema tema… invierno desbloquear exportar archivo tema limitado personalizado aun no estan toma desbloquea",
        "Novedades": "novedades kits construccion firmados pnk menu juego nuevo generacion fotogramas archivo extra android v0.2.3-1 ultima version",
        "Licencias": "licencias gpl gpl-3.0 peanuts native nxnative dmios license mit amiiboapi notice",
        "Créditos": "creditos gpl gpl-3.0 peanuts native nxnative dmios notice igawa6 davdxpx amiiboapi mit mismos menus y comportamiento textos en espanol traduccion a ios sobre",
        "Fecha y hora": "elegir fecha y hora… reloj el reloj del telefono proximo juego arranca sigue corriendo desde ahi no se toca con su en esa",  // r122-07.7
        // Valores de picker que SettingsSearch busca
        // como valor de la fila y aquí no salían.
        "Kits por adelantado": "para mis juegos para todos los juegos solo al construir",
        "Avisos a la vez": "hasta cuatro hasta dos de uno en uno",
        "Tamaño del aviso": "pequeno normal grande",
        // Los segundos concretos del picker
        // (r113-07.3): «5 segundos» no salía.
        "Tiempo del aviso": "segundos 2 3 5 8",
        "Sonda JIT y memoria": "jit memoria livecontainer sonda codigo reescrito sin matar la app cuanta memoria hay",
        "Compartir registro": "registro log informe registro de cada juego pagina ayuda hoja de compartir rutas ocultos id de jugador",
        // El título real lleva el conteo entre
        // paréntesis («Juegos con perfil (282)»):
        // buscar el paréntesis no lo encontraba (r69,
        // gemelo de los de r67/r68).
        "Juegos con perfil": "catalogo juegos perfil companion switch (282) switch 1 reescritos nativos iphone metal no es un emulador no contiene ni descarga claves firmware ni juegos que ya tienes correr solo tus propios archivos",
        "Mandos": "mando bluetooth usb gamepad",
        "Mando en pantalla": "tactil controles pantalla disposicion (disposicion global) hereda por juego suya pagina controles se",  // r122-07.9
        // Muestra de avisos buscable
        // (r118-07.3), gemelo de
        // r117-07.8: sus textos se ven
        // al cambiar un ajuste y
        // buscarlos no llevaba aquí.
        "Avisos emergentes": "avisos popups notificaciones los avisos se ven asi algo salio bien un aviso se queda mas tiempo un aviso puede tener segunda linea mas tranquila debajo este espero su turno muestra ningun aviso se dibuja juego en marcha sin efecto sobre cambiar ajuste encendidos aqui abajo original sonido tampoco suena todo guarda",  // r123-07.10
        "Experiencia suave": "suave pantalla de inicio carga biblioteca importar manda abrir sonido otras apps efecto guardan aplicaran arranque audio motor apagada enciendela tranquilo registros avisos elegidas partes debajo",  // r123-07.10
        "Comprobar actualizaciones": "actualizar version ipa apk livecontainer reinstala sin perder tus datos autoactualiza",
        "Avanzado": "dm interruptores entorno env (interruptores dm_)",
        // Términos de las notas que no llevaban a su
        // fila (r115-07.4): «Lossless» (Generación),
        // «SideStore» (Versión) y «Nextendo»/«ADB»
        // (Vista de desarrollador) son visibles en
        // pantalla y SettingsSearch busca la ayuda.
        "Vista de desarrollador": "desarrollador nextendo adb online control red local cerro sus servidores peanuts online apagado enciende opciones de cada juego nada mas la lee sera control",
        "Carpeta de juegos": "carpeta juegos archivos escanear sin elegir",
        "amiibo": "amiibo nfc figura virtual por juego sin nfc fingido apagado por defecto como el original",  // r122-07.9
        "Usuarios": "usuarios quien juega partida (usuarios)",
        "Miis": "mii avatar usuario (miis)",
        "Colección amiibo": "amiibo coleccion (coleccion amiibo)",
        // Filas r102 sin sinónimos (r103-07.9): buscar
        // «borrar», «píxeles» o «informe» no las hallaba.
        "Liberar espacio": "liberar espacio borrar cache almacenamiento disco aun no en ios tamano real packs partidas nada se borra desde aqui",
        "Resolución": "resolucion pixeles ventana claridad fsr nitidez aun no en ios",
        "Mis informes": "informes cuenta registro enviar comprobacion diaria permiso nada se envia sin tu permiso se guardan en tu iphone envio apagado por defecto todavia no has informado ningun juego",
        "Enviar registro": "registro log informe compartir correo hoja de compartir elijas destino por ejemplo correo nada se envia sin tu permiso",
        "Enviar informes": "informes cuenta enviar avisos original guardas pagina juego ayuda efecto envio apagado defecto guardan pieza nada comprueba enviara permiso",
        "Avisos de informes": "informes avisos cuenta",
        "Opciones de generación de fotogramas": "fotogramas framegen interpolacion aun no en ios",
        "Pantalla inferior": "pantalla inferior companion panel panel en el juego no existen como tales una sola pantalla",
        "Intercambiar pantallas": "intercambiar pantallas swap companion no existe en ios no existen como tales airplay espejo",
        "Igualar brillo de la pantalla principal": "brillo pantalla principal companion iguala su brillo panel",
        "Companion en una TV": "companion tv television monitor airplay aun no en ios",
        "Organizar pantallas": "organizar pantallas disposicion companion no existe en ios no existen como tales una sola pantalla el iphone",  // r122-07.9
        // Valores de picker (r111-07.1): SettingsSearch
        // busca también el valor de la fila y estos no
        // salían («Cuadrícula», «Horizontal fija»,
        // «Estadísticas en vivo» daban sin resultados).
        "Modo consola": "el de cada juego portatil sobremesa",
        "Forma": "ajustar estirar rellenar (guardado, sin efecto en ios) display relacion de aspecto forma de la pantalla pasos 50 100 de 5 en 5 front 60 plan o camara de la imagen",
        "Lugar en los juegos": "centro arriba arriba a la izquierda arriba a la derecha abajo a la izquierda centro abajo abajo a la derecha",
        "Vista de inicio": "cuadricula fila compacta carrusel caratulas",
        "Se abre como": "dos menus un menu a la derecha sesion a la izquierda rapido a la derecha siempre dos menus lector se guarda sin cambiar nada ancho paso texto mandan original tiene",
        "Botón de menú rápido": "inicio del mando \u{2212} y + mantenidos ambos (como el original) apagado panel se abre ningun mando lo lee vista previa juego real defecto efecto guarda pero manda",
        "Pantalla de inicio": "biblioteca importar caratula cacahuete lineas de registro hasta que el juego se ve",
        "Fondo": "carbon medianoche bosque claro",
        "Acento": "amarillo naranja coral rosa violeta azul cian verde lima plata",
        // Valores de filas informativas (r111-07.2):
        // buscar lo que la fila enseña («Sin elegir»,
        // «Aún no en iOS», «saves») no la encontraba.
        "Carpeta de partidas": "archivos peanuts saves partidas subcarpeta por id del juego carpeta externa selector ruta del motor visibles en elegir otra",  // r122-07.7
        "Packs construidos": "archivos peanuts packs construidos",
        "TV y monitores": "tv monitores airplay es espejo espeja la pantalla entera",
        "Mandos conectados": "mandos conectados ajustes de ios bluetooth usb asignacion de botones por juego menu de sesion menu rapido al momento boton a boton se gestionan",
        "Cuenta": "cuenta peanuts-native.dev informes sin cuenta obligatoria pieza de cuenta comprobacion diaria opcional",
        "Versión": "version peanuts-native-0.2.3-1 sidestore livecontainer firma caducidad renueva perfil embebido caduca caduco",
        "Peanuts cracked": "peanuts cracked aun no en ios",
        // Valores de picker que faltaban (r112-07.1):
        // idioma, nitidez, CRT, resolución dinámica,
        // escala, menú, posición, color y temas se
        // buscaban por su valor y daban sin resultados.
        "Idioma de la consola": "idioma lenguaje consola idioma del telefono ingles (ee. uu.) estados unidos (reino unido) japones frances (canada) aleman italiano espanol (espana) (latinoamerica) neerlandes portugues brasil ruso coreano chino simplificado tradicional polaco tailandes env.txt entorno entorno extra valores predeterminado de cada juego arrancar mandan fija suyos pongas gana",
        "Nitidez": "fsr nitidez reescalador apagada mas suave suave predeterminada maxima fsr 1 vulkan present metal pagina graficos efecto original sale puede fijar suya",
        // Valores enteros (r113-07.2): sin el
        // «y»/«una»/«como» de dentro, buscar el
        // valor tal cual daba sin resultados.
        "Filtro CRT": "crt pantalla antigua apagado lineas de escaneo mascara y vineta curvo como con pantalla curva matriz de puntos de una lcd portatil lcd3x subpixeles rgb de una lcd",
        "Resolución dinámica": "drs resolucion dinamica apagada (tamano nativo) tamano nativo 80 % a 100 % 70 % 60 % 50 % 40 % 30 % tamano de render mas bajo actua filas perfil solo los juegos con",  // r122-07.8
        "Escala de resolución": "1x (el del juego) escala 0,5x 0,75x 1,25x 1,5x 2x dm_render_scale bajar manda arranque subir lector se guarda",
        "Tamaño del menú": "menu pequeno normal grande ancho paso de texto",
        "Texto del menú": "menu texto pequeno normal grande ancho paso de texto",
        "Posición": "posicion centro arriba abajo valores predeterminado juego pagina graficos puede fijar forma tamano posicion propios display original mandan vivo arrancar debajo front deja lector estirar guarda rellenar relacion aspecto plan camara de la imagen",
        "Color de fondo": "color fondo pizarra verde azulado pino bronce ladrillo ciruela iris grafito niebla arena salvia rosa",
        "Tema": "tema invierno personalizado aspecto clasico negro aurora contornos horizonte papel monocromo escarcha iridiscente cristal arte del juego",
        "Hora del día": "reloj hora fecha dm_time elegir fecha y hora el reloj del telefono",
        // Valores informativos que faltaban
        // (r112-07.2): «Faltan»/«Falta», el «Sin
        // elegir» de las demás carpetas y los
        // conteos con su sustantivo.
        "Claves": "prod.keys title.keys (prod.keys) claves de tu consola faltan volcados nunca salen del iphone solo tus propios archivos",
        "Firmware": "firmware de tu consola falta volcados nunca salen del iphone solo tus propios archivos",
        "Carpeta de actualizaciones y DLC": "carpeta dlc actualizaciones contenido sin elegir varias carpetas de juegos selectores escaneo de varias carpetas mete actualizaciones dlc carpeta juegos efecto original deberian elegirse aqui selector admitir estan",
        "Carpeta de construcción": "carpeta construir construccion sin elegir",
        "Carpeta de imágenes del frontend": "carpeta imagenes caratulas frontend sin elegir",
        "Carpeta del frontend": "carpeta frontend interfaz sin elegir",
        "Almacenamiento": "espacio disco almacenamiento listos listo tamano real packs partidas cuantos juegos estan listos",
        "Kits de construcción": "pnk (.pnk) kit construir importados importado nivel confianza firmado verificacion instalar instalacion descargar feed catalogo titulo juego version minima tamano",  // r124-07.9; coma fuera del comentario (r125-07.1)
        // Términos de notas que faltaban
        // (r118-07.7..9), gemelo de r117-07.3
        // en las secciones que quedaban:
        // reanudable/segunda copia, núcleos/
        // caché Metal, autobloqueo, cacahuete,
        // memoria ampliada y NOTICE/OFL son
        // visibles y daban sin resultados.
        "Solo mientras carga": "construccion primer plano reanudable motor de construccion efecto estos ajustes guardan aplicaran",
        "Construir de noche": "construccion primer plano reanudable motor de construccion efecto estos ajustes guardan aplicaran",
        "Ignorar PC": "pc construccion lea los pc de cada juego efecto guarda aplicara",
        "Cargar NSP/XCI directamente": "nsp xci directamente sin segunda copia construir jugar efecto guarda pero leen",
        "Cambiar en la configuración inicial": "claves firmware volcados nunca salen del iphone configuracion inicial solo tus propios archivos",  // r122-07.7
        "Usar núcleos rápidos": "nucleos rapidos prioridad del motor valores predeterminado de cada juego",
        "Aprender shaders jugando": "shaders cache metal aprendizaje de shaders android valores predeterminado",
        "Panel en el juego": "panel vista previa juego real menu rapido",
        "Empezar en pausa": "pausa vista previa juego real al abrir un juego empieza",  // r121-07.1: clave única, sin duplicar
        "Tamaño de la imagen": "tamano pasos 50 100 de 5 en 5 front 60 forma posicion valores predeterminado juego pagina graficos puede fijar propios display original mandan vivo arrancar debajo deja lector estirar guarda rellenar relacion aspecto plan camara",  // r123-07.10
        "Mantener pantalla encendida preparando": "pantalla encendida construir escanear autobloqueo de ios manda al y apagado sigue puesto rotacion lector guarda intercambiar tv airplay espejo",  // r123-07.10
        "Vibración": "vibracion app no apaga la del juego o el mando pagina controles",
        "Movimiento reducido": "movimiento reducido manda en la app",
        "Sonidos de menú": "sonidos de menu sin efecto en ios todavia no hay sonidos que reproducir ya mandan aqui guardan",
        "Pestaña de mods": "mods vista previa menu rapido juego real",
        "Actualizaciones beta": "beta livecontainer autoactualizacion sin efecto en ios guarda pueda usarlo",
        "Aviso de preparación de gráficos": "sin aviso graficos segundo plano primera partida faltar parte de la imagen mientras hace puede momento",
        "Aviso del driver de gráficos": "sin aviso driver dejo fuera parte de la imagen",
        "Comprobación de preparación": "claves firmware carpeta juegos motor memoria ampliada jit livecontainer al jugar",
        "Autoprueba de gráficos": "autoprueba graficos motor original no se finge un resultado",
        "Preguntas y respuestas": "preguntas respuestas ayuda",
        "Mostrar opciones de desarrollador": "opciones de desarrollador de cada juego vista de desarrollador enciende",
        "Licencia de la fuente (OFL)": "ofl fuente sil open font license noto ofl.txt",
        // Términos de notas que faltaban
        // (r119-07.3..6), gemelo de
        // r118-07.7..9: subcarpeta/varias
        // carpetas, ritmo de presentación,
        // botón a botón, plan o cámara,
        // segunda pantalla fingida, cuenta
        // obligatoria, esquinas/foco, hoja
        // de compartir, código reescrito y
        // servidores cerrados son visibles
        // y daban sin resultados.
        "Atenuación": "atenuacion color fondo texto necesita leerse imagen de fondo paneles esquinas foco personalizado atenua hacia menos solo puede subir original estan deslizador minimo minima tope porcentaje",  // r124-07.9; coma fuera del comentario (r125-07.1)
        "Usar datos móviles": "datos moviles red sin coste datos reducidos punto de acceso personal puerta de ambos kits esperan proxima version bajan adelantado encendido defecto companions instalan actualizan solos una vez dia sin efecto guardan descarga aun no lee apagado automatico solo cuenta wifi efectos tambien encendido va con",  // r123-07.10
        // Notas del feed/companion
        // (r119-07.7): el feed vacío, el
        // «solo archivos de kit» y dónde
        // se instalan los companions se
        // ven y no se encontraban.
        "Buscar kits ahora": "buscar kits ahora feed no trae kits para esta app todavia solo se bajan archivos de kit ningun juego cambia hasta que lo actualizas o lo construyes nada se descarga sin tu si en cada kit",
        // Notas condicionales
        // (r119-07.8): el kit en curso que
        // bloquea reabrir y el «elige
        // primero tu carpeta» se ven
        // cuando salen y no llevaban a
        // su fila.
        "Configuración inicial (carpetas, claves, firmware)": "configuracion inicial carpetas claves firmware un kit se esta descargando o espera tu si termina eso antes ese si se perderia descargando espera termina antes abrir perderia",  // r121-07.9
        "Volver a escanear": "volver a escanear elige primero tu carpeta de juegos para poder escanearla ya se esta escaneando",
        // Filas sin claves y términos de
        // notas que faltaban
        // (r120-07.4..8), gemelo de
        // r119-07.3..6: tamaño real de
        // packs, drivers descargables,
        // empieza en pausa, kits que
        // esperan, sonido que no suena y
        // ejemplo Correo se ven y daban
        // sin resultados.
        "Kits para la próxima versión": "kits esperan proxima version app bajan por adelantado encendido por defecto guardan descarga aun no los lee",
        "Sonido del aviso": "sonido aviso tampoco suena sin efecto en ios se guarda",
        // Filas sin claves y términos que
        // faltaban (r121-07.6..8): el
        // interruptor CRT del panel, el
        // sonido de otras apps y el
        // cancelar/buscando se ven y no
        // llevaban a su fila.
        "Filtro CRT en el panel companion": "filtro crt panel companion android imagen principal cambia juego dibuja interruptor arriba encendido puede fijar suyo pagina graficos",
        "Jugar con el sonido de otras apps": "jugar sonido otras apps pantalla inicio biblioteca importar manda abrir experiencia suave efecto guardan aplicaran arranque audio motor",
        "Cancelar búsqueda": "cancelar busqueda kits feed",
        "Buscando kits…": "buscando kits feed",
        // Filas sin claves (r125-07.10): los
        // subtoggles de la superposición y las
        // filas de usuarios/amiibo se buscaban
        // por su nota y no salían.
        "Gráfico de fotogramas": "grafico fotogramas pildora superposicion personalizado tiempo por fotograma tabla",
        "1 % más bajo": "1 % mas bajo pildora superposicion personalizado fps minimo",
        "Estado térmico": "estado termico temperatura pildora superposicion personalizado calor",
        "Batería": "bateria pildora superposicion personalizado consumo carga",
        "RAM": "ram memoria pildora superposicion personalizado consumo",
        "Preguntar «¿Quién juega?» al abrir": "quien juega preguntar abrir usuario perfil elegir",
        "Cuando un juego busca un amiibo": "amiibo busca juego virtual figura nfc coleccion elegir",
        // Filas de la sonda sin claves (r126-07.6):
        // su valor sí/no y tamaños ya salían por el
        // conteo dinámico, pero «livecontainer»,
        // «vm_remap» o «megabytes» no llevaban a la
        // fila que los enseña.
        "JIT ejecutable": "jit ejecutable codigo reescrito livecontainer si no",
        "Arena del loader": "arena loader cargador jit si no",
        "Resellado tras ejecutar": "resellado ejecutar jit si no",
        "Alias escribible (vm_remap)": "alias escribible vm_remap memoria rx si no",
        "Alias de página RX": "alias pagina rx memoria escribible si no",
        "Memoria disponible": "memoria disponible megabytes mb gb sonda",
        "Huella física": "huella fisica memoria megabytes mb sonda",
        "Techo aproximado": "techo aproximado memoria maxima megabytes mb sonda",
        "Compartir resultado de la sonda": "compartir resultado sonda jit memoria hoja compartir",
        // Filas sin claves (r126-07.7): el tiempo
        // jugado, el editor/disposición táctil y los
        // juegos encontrados no salían por su nota.
        "Tiempo jugado": "tiempo jugado horas juegos jugados total",
        "Jugado": "jugado tiempo horas juegos total",
        "Editor táctil": "editor tactil mando pantalla disposicion botones",
        "Disposición táctil": "disposicion tactil mando pantalla botones hereda juego",
        "Juegos encontrados": "juegos encontrados escaneo carpeta biblioteca cuantos",
        // Grupos sin claves (r127-07.10): los 26
        // títulos de grupo eran los únicos sin
        // entrada («Imagen» vale para Gráficos y
        // Pantallas, misma clave) y buscar
        // «apariencia», «háptica» o «diagnóstico»
        // no llevaba a su grupo.
        "Carpetas": "carpetas directorios rutas archivos ubicacion",
        "Construcción": "construccion construir compilacion packs",
        "PC": "pc ordenador computadora",
        "Espacio": "espacio almacenamiento disco capacidad liberar",
        "Claves y firmware": "claves firmware prod.keys title.keys volcados consola",
        "Idioma": "idioma lenguaje lengua region",
        "Reloj": "reloj hora fecha calendario",
        "Driver": "driver controlador gpu graficos turnip vulkan metal",
        "Imagen": "imagen pantalla resolucion nitidez forma tamano posicion aspecto visual",
        "Velocidad": "velocidad fps fotogramas rendimiento fluidez",
        "Táctil": "tactil pantalla botones controles disposicion editor",
        "En el juego": "en el juego panel menu rapido pausa sesion",
        "Menú en el juego": "menu en el juego tamano texto sesion rapido",
        "Companion": "companion pantalla companera segunda pantalla panel tv",
        "Pantalla": "pantalla rotacion orientacion encendida brillo",
        "Para tus juegos": "para tus juegos kits companions feed descargar actualizaciones mods",
        "Aspecto": "aspecto apariencia tema fondo color acento visual estilo",
        "Sensación": "sensacion haptica vibracion movimiento sonido tacto",
        "Actualizaciones": "actualizaciones actualizar version novedades beta",
        "Extras": "extras experiencia suave avisos graficos sonido",
        "Comprobaciones": "comprobaciones diagnostico comprobacion autoprueba verificar estado",
        "Preguntas y registros": "preguntas registros ayuda respuestas log informe compartir",
        "Pruebas": "pruebas diagnostico desarrollador avanzado interruptores dm",
        "Peanuts Native": "peanuts native version acerca de juegos con perfil",
        "Créditos y licencias": "creditos licencias gpl mit ofl autores legal",
    ]

    // Títulos repetidos en dos secciones
    // (r139-07.1): clavesBusqueda va por título
    // y «Imagen» de Pantallas salía buscando
    // «nitidez»/«resolución» (de Gráficos) y
    // «Panel en el juego» de App heredaba las
    // del interruptor de Controles. La clave
    // con sección manda sobre la genérica.
    private static let clavesBusquedaPorSeccion:
        [String: String] = [
        "Imagen|Gráficos":
            "imagen resolucion escala reescalador nitidez crt dinamica aspecto visual",
        "Imagen|Pantallas":
            "imagen pantalla forma tamano posicion aspecto visual",
        "Panel en el juego|Controles":
            "panel vista previa juego real menu rapido",
        "Panel en el juego|App":
            "panel juego pestana mods menu rapido vista previa",
    ]

    // Romanizaciones de plano() demasiado
    // largas para array literal (r127-07.1,
    // r127-07.2, r127-07.3): una cadena por
    // tabla, «-» donde no hay romanización,
    // en el orden del bloque Unicode.
    // Yi U+A000–U+A4CF (r127-07.1).
    private static let romanizacionYi: [String] = """
        it ix i ip iet iex ie iep at ax a ap uox uo uop ot ox o op ex e wu bit bix bi bip
        biet biex bie biep bat bax ba bap buox buo buop bot box bo bop bex be bep but bux bu
        bup burx bur byt byx by byp byrx byr pit pix pi pip piex pie piep pat pax pa pap
        puox puo puop pot pox po pop put pux pu pup purx pur pyt pyx py pyp pyrx pyr bbit
        bbix bbi bbip bbiet bbiex bbie bbiep bbat bbax bba bbap bbuox bbuo bbuop bbot bbox
        bbo bbop bbex bbe bbep bbut bbux bbu bbup bburx bbur bbyt bbyx bby bbyp nbit nbix
        nbi nbip nbiex nbie nbiep nbat nbax nba nbap nbot nbox nbo nbop nbut nbux nbu nbup
        nburx nbur nbyt nbyx nby nbyp nbyrx nbyr hmit hmix hmi hmip hmiex hmie hmiep hmat
        hmax hma hmap hmuox hmuo hmuop hmot hmox hmo hmop hmut hmux hmu hmup hmurx hmur hmyx
        hmy hmyp hmyrx hmyr mit mix mi mip miex mie miep mat max ma map muot muox muo muop
        mot mox mo mop mex me mut mux mu mup murx mur myt myx my myp fit fix fi fip fat fax
        fa fap fox fo fop fut fux fu fup furx fur fyt fyx fy fyp vit vix vi vip viet viex
        vie viep vat vax va vap vot vox vo vop vex vep vut vux vu vup vurx vur vyt vyx vy
        vyp vyrx vyr dit dix di dip diex die diep dat dax da dap duox duo dot dox do dop dex
        de dep dut dux du dup durx dur tit tix ti tip tiex tie tiep tat tax ta tap tuot tuox
        tuo tuop tot tox to top tex te tep tut tux tu tup turx tur ddit ddix ddi ddip ddiex
        ddie ddiep ddat ddax dda ddap dduox dduo dduop ddot ddox ddo ddop ddex dde ddep ddut
        ddux ddu ddup ddurx ddur ndit ndix ndi ndip ndiex ndie ndat ndax nda ndap ndot ndox
        ndo ndop ndex nde ndep ndut ndux ndu ndup ndurx ndur hnit hnix hni hnip hniet hniex
        hnie hniep hnat hnax hna hnap hnuox hnuo hnot hnox hnop hnex hne hnep hnut nit nix
        ni nip niex nie niep nax na nap nuox nuo nuop not nox no nop nex ne nep nut nux nu
        nup nurx nur hlit hlix hli hlip hliex hlie hliep hlat hlax hla hlap hluox hluo hluop
        hlox hlo hlop hlex hle hlep hlut hlux hlu hlup hlurx hlur hlyt hlyx hly hlyp hlyrx
        hlyr lit lix li lip liet liex lie liep lat lax la lap luot luox luo luop lot lox lo
        lop lex le lep lut lux lu lup lurx lur lyt lyx ly lyp lyrx lyr git gix gi gip giet
        giex gie giep gat gax ga gap guot guox guo guop got gox go gop get gex ge gep gut
        gux gu gup gurx gur kit kix ki kip kiex kie kiep kat kax ka kap kuox kuo kuop kot
        kox ko kop ket kex ke kep kut kux ku kup kurx kur ggit ggix ggi ggiex ggie ggiep
        ggat ggax gga ggap gguot gguox gguo gguop ggot ggox ggo ggop gget ggex gge ggep ggut
        ggux ggu ggup ggurx ggur mgiex mgie mgat mgax mga mgap mguox mguo mguop mgot mgox
        mgo mgop mgex mge mgep mgut mgux mgu mgup mgurx mgur hxit hxix hxi hxip hxiet hxiex
        hxie hxiep hxat hxax hxa hxap hxuot hxuox hxuo hxuop hxot hxox hxo hxop hxex hxe
        hxep ngiex ngie ngiep ngat ngax nga ngap nguot nguox nguo ngot ngox ngo ngop ngex
        nge ngep hit hiex hie hat hax ha hap huot huox huo huop hot hox ho hop hex he hep
        wat wax wa wap wuox wuo wuop wox wo wop wex we wep zit zix zi zip ziex zie ziep zat
        zax za zap zuox zuo zuop zot zox zo zop zex ze zep zut zux zu zup zurx zur zyt zyx
        zy zyp zyrx zyr cit cix ci cip ciet ciex cie ciep cat cax ca cap cuox cuo cuop cot
        cox co cop cex ce cep cut cux cu cup curx cur cyt cyx cy cyp cyrx cyr zzit zzix zzi
        zzip zziet zziex zzie zziep zzat zzax zza zzap zzox zzo zzop zzex zze zzep zzux zzu
        zzup zzurx zzur zzyt zzyx zzy zzyp zzyrx zzyr nzit nzix nzi nzip nziex nzie nziep
        nzat nzax nza nzap nzuox nzuo nzox nzop nzex nze nzux nzu nzup nzurx nzur nzyt nzyx
        nzy nzyp nzyrx nzyr sit six si sip siex sie siep sat sax sa sap suox suo suop sot
        sox so sop sex se sep sut sux su sup surx sur syt syx sy syp syrx syr ssit ssix ssi
        ssip ssiex ssie ssiep ssat ssax ssa ssap ssot ssox sso ssop ssex sse ssep ssut ssux
        ssu ssup ssyt ssyx ssy ssyp ssyrx ssyr zhat zhax zha zhap zhuox zhuo zhuop zhot zhox
        zho zhop zhet zhex zhe zhep zhut zhux zhu zhup zhurx zhur zhyt zhyx zhy zhyp zhyrx
        zhyr chat chax cha chap chuot chuox chuo chuop chot chox cho chop chet chex che chep
        chux chu chup churx chur chyt chyx chy chyp chyrx chyr rrax rra rruox rruo rrot rrox
        rro rrop rret rrex rre rrep rrut rrux rru rrup rrurx rrur rryt rryx rry rryp rryrx
        rryr nrat nrax nra nrap nrox nro nrop nret nrex nre nrep nrut nrux nru nrup nrurx
        nrur nryt nryx nry nryp nryrx nryr shat shax sha shap shuox shuo shuop shot shox sho
        shop shet shex she shep shut shux shu shup shurx shur shyt shyx shy shyp shyrx shyr
        rat rax ra rap ruox ruo ruop rot rox ro rop rex re rep rut rux ru rup rurx rur ryt
        ryx ry ryp ryrx ryr jit jix ji jip jiet jiex jie jiep juot juox juo juop jot jox jo
        jop jut jux ju jup jurx jur jyt jyx jy jyp jyrx jyr qit qix qi qip qiet qiex qie
        qiep quot quox quo quop qot qox qo qop qut qux qu qup qurx qur qyt qyx qy qyp qyrx
        qyr jjit jjix jji jjip jjiet jjiex jjie jjiep jjuox jjuo jjuop jjot jjox jjo jjop
        jjut jjux jju jjup jjurx jjur jjyt jjyx jjy jjyp njit njix nji njip njiet njiex njie
        njiep njuox njuo njot njox njo njop njux nju njup njurx njur njyt njyx njy njyp
        njyrx njyr nyit nyix nyi nyip nyiet nyiex nyie nyiep nyuox nyuo nyuop nyot nyox nyo
        nyop nyut nyux nyu nyup xit xix xi xip xiet xiex xie xiep xuox xuo xot xox xo xop
        xyt xyx xy xyp xyrx xyr yit yix yi yip yiet yiex yie yiep yuot yuox yuo yuop yot yox
        yo yop yut yux yu yup yurx yur yyt yyx yy yyp yyrx yyr - - - qot li kit nyip cyp ssi
        ggop gep mi hxit lyr bbut mop yo put hxuo tat ga zup cyt ddur bur gguo nyop tu op
        jjut zot pyt hmo yit vur shy vep za jo nzup jjy got jjie wo du shur lie cy cuop cip
        hxop shat zur shop che zziet nbie ke - - - - - - - - -
        """.split(whereSeparator: {
            $0 == " " || $0 == "\n"
        }).map(String.init)
    // Silabario canadiense U+1400–U+167F (r127-07.2).
    private static let romanizacionCanadiense: [String] = """
        - e aai i ii o oo oo ee i a aa we we wi wi wii wii wo wo woo woo woo wa wa waa waa
        waa ai w - - - - - - - - - - stroke plus tack en in on an pe paai pi pii po poo poo
        hee hi pa paa pwe pwe pwi pwi pwii pwii pwo pwo pwoo pwoo pwa pwa pwaa pwaa pwaa p p
        h te taai ti tii to too too dee di ta taa twe twe twi twi twii twii two two twoo
        twoo twa twa twaa twaa twaa t tte tti tto tta ke kaai ki kii ko koo koo ka kaa kwe
        kwe kwi kwi kwii kwii kwo kwo kwoo kwoo kwa kwa kwaa kwaa kwaa k kw keh kih koh kah
        ce caai ci cii co coo coo ca caa cwe cwe cwi cwi cwii cwii cwo cwo cwoo cwoo cwa cwa
        cwaa cwaa cwaa c th me maai mi mii mo moo moo ma maa mwe mwe mwi mwi mwii mwii mwo
        mwo mwoo mwoo mwa mwa mwaa mwaa mwaa m m mh m m ne naai ni nii no noo noo na naa nwe
        nwe nwa nwa nwaa nwaa nwaa n ng nh le laai li lii lo loo loo la laa lwe lwe lwi lwi
        lwii lwii lwo lwo lwoo lwoo lwa lwa lwaa lwaa l l l se saai si sii so soo soo sa saa
        swe swe swi swi swii swii swo swo swoo swoo swa swa swaa swaa swaa s s sw s sk skw
        sw spwa stwa skwa scwa she shi shii sho shoo sha shaa shwe shwe shwi shwi shwii
        shwii shwo shwo shwoo shwoo shwa shwa shwaa shwaa sh ye yaai yi yii yo yoo yoo ya
        yaa ywe ywe ywi ywi ywii ywii ywo ywo ywoo ywoo ywa ywa ywaa ywaa ywaa y y y yi re
        re le raai ri rii ro roo lo ra raa la rwaa rwaa r r r fe faai fi fii fo foo fa faa
        fwaa fwaa f the the thi thi thii thii tho thoo tha thaa thwaa thwaa th tthe tthi
        ttho ttha tth tye tyi tyo tya he hi hii ho hoo ha haa h h hk qaai qi qii qo qoo qa
        qaa q tlhe tlhi tlho tlha re ri ro ra ngaai ngi ngii ngo ngoo nga ngaa ng nng she
        shi sho sha the thi tho tha th lhi lhii lho lhoo lha lhaa lh the thi thii tho thoo
        tha thaa th b e i o a we wi wo wa ne ni no na ke ki ko ka he hi ho ha ghu gho ghe
        ghee ghi gha ru ro re ree ri ra wu wo we wee wi wa hwu hwo hwe hwee hwi hwa thu tho
        the thee thi tha ttu tto tte ttee tti tta pu po pe pee pi pa p gu go ge gee gi ga
        khu kho khe khee khi kha kku kko kke kkee kki kka kk nu no ne nee ni na mu mo me mee
        mi ma yu yo ye yee yi ya ju ju jo je jee ji ji ja jju jjo jje jjee jji jja lu lo le
        lee li la dlu dlo dle dlee dli dla lhu lho lhe lhee lhi lha tlhu tlho tlhe tlhee
        tlhi tlha tlu tlo tle tlee tli tla zu zo ze zee zi za z z dzu dzo dze dzee dzi dza
        su so se see si sa shu sho she shee shi sha sh tsu tso tse tsee tsi tsa chu cho che
        chee chi cha ttsu ttso ttse ttsee ttsi ttsa sign - qai ngai nngi nngii nngo nngoo
        nnga nngaa thwee thwi thwii thwo thwoo thwa thwaa th w
        """.split(whereSeparator: {
            $0 == " " || $0 == "\n"
        }).map(String.init)
    // Vai U+A500–U+A63F (r127-07.3).
    private static let romanizacionVai: [String] = """
        ee een hee wee ween pee bhee bee mbee kpee mgbee gbee fee vee tee thee dhee dhhee
        lee ree dee ndee see shee zee zhee cee jee njee yee kee nggee gee mee nee nyee i in
        hi hin wi win pi bhi bi mbi kpi mgbi gbi fi vi ti thi dhi dhhi li ri di ndi si shi
        zi zhi ci ji nji yi ki nggi gi mi ni nyi a an ngan ha han wa wan pa bha ba mba kpa
        kpan mgba gba fa va ta tha dha dhha la ra da nda sa sha za zha ca ja nja ya ka kan
        ngga ga ma na nya oo oon hoo woo woon poo bhoo boo mboo kpoo mgboo gboo foo voo too
        thoo dhoo dhhoo loo roo doo ndoo soo shoo zoo zhoo coo joo njoo yoo koo nggoo goo
        moo noo nyoo u un hu hun wu wun pu bhu bu mbu kpu mgbu gbu fu vu tu thu dhu dhhu lu
        ru du ndu su shu zu zhu cu ju nju yu ku nggu gu mu nu nyu o on ngon ho hon wo won po
        bho bo mbo kpo mgbo gbo gbon fo vo to tho dho dhho lo ro do ndo so sho zo zho co jo
        njo yo ko nggo go mo no nyo e en ngen he hen we wen pe bhe be mbe kpe kpen mgbe gbe
        gben fe ve te the dhe dhhe le re de nde se she ze zhe ce je nje ye ke ngge nggen ge
        gen me ne nye ng - - - - fa ka soo feeng keeng ting nii bang faa taa dang doong kung
        tong doo jong 0 1 2 3 4 5 6 7 8 9 ma do - - - - - - - - - - - - - - - - - - - -
        """.split(whereSeparator: {
            $0 == " " || $0 == "\n"
        }).map(String.init)

    /// Grupo de cada fila (r115-07.2): SettingsSearch
    /// busca también el grupo, pero el índice solo
    /// guardaba título+sección y los grupos como
    /// entradas sueltas, así que «Imagen Nitidez»,
    /// «Sensación Vibración» o «Carpetas Volver a
    /// escanear» daban sin resultados estando la fila
    /// en ese grupo. (grupo, sección, filas); la fila
    /// del propio grupo va incluida.
    private static let gruposPorFila:
        [(String, String, [String])] = [
        ("Carpetas", "Biblioteca",
         ["Carpetas", "Carpeta de juegos",
          "Carpeta de partidas", "Volver a escanear",
          "Packs construidos", "Configuración inicial",
          "Configuración inicial (carpetas, claves, firmware)",
          "Carpeta de actualizaciones y DLC",
          "Carpeta de construcción",
          "Carpeta de imágenes del frontend",
          "Carpeta del frontend"]),
        ("Construcción", "Biblioteca",
         ["Construcción", "Solo mientras carga",
          "Construir de noche"]),
        ("PC", "Biblioteca", ["PC", "Ignorar PC"]),
        ("Espacio", "Biblioteca",
         ["Espacio", "Cargar NSP/XCI directamente",
          "Almacenamiento", "Juegos encontrados",
          "Liberar espacio"]),
        ("Tiempo jugado", "Biblioteca",
         ["Tiempo jugado", "Jugado"]),
        ("Claves y firmware", "Consola",
         ["Claves y firmware", "Claves", "Firmware",
          "Cambiar en la configuración inicial"]),
        ("Idioma", "Consola",
         ["Idioma", "Idioma de la consola"]),
        ("Reloj", "Consola",
         ["Reloj", "Hora del día", "Fecha y hora"]),
        ("Driver", "Gráficos", ["Driver", "Driver de GPU"]),
        ("Imagen", "Gráficos",
         ["Imagen", "Resolución", "Modo consola",
          "Escala de resolución", "Reescalador",
          "Nitidez", "Filtro CRT",
          "Filtro CRT en el panel companion",
          "Resolución dinámica"]),
        ("Velocidad", "Gráficos",
         ["Velocidad", "Límite de fps",
          "Generación de fotogramas",
          "Opciones de generación de fotogramas",
          "Usar núcleos rápidos",
          "Aprender shaders jugando", "Superposición",
          "Mostrar fps", "Gráfico de fotogramas",
          "1 % más bajo", "Estado térmico", "Batería",
          "RAM"]),
        ("Mandos", "Controles",
         ["Mandos", "Mandos conectados"]),
        ("Táctil", "Controles",
         ["Táctil", "Mando en pantalla",
          "Editor táctil", "Disposición táctil"]),
        ("En el juego", "Controles",
         ["En el juego", "Panel en el juego",
          "Botón de menú rápido", "Empezar en pausa"]),
        ("Menú en el juego", "Controles",
         ["Menú en el juego", "Tamaño del menú",
          "Texto del menú", "Se abre como"]),
        ("Companion", "Pantallas",
         ["Companion", "Companion junto al juego",
          "Juegos sin companion", "Pantalla inferior",
          "Intercambiar pantallas",
          "Igualar brillo de la pantalla principal",
          "Companion en una TV", "TV y monitores",
          "Organizar pantallas"]),
        ("Imagen", "Pantallas",
         ["Imagen", "Forma", "Forma de la imagen",
          "Tamaño de la imagen", "Posición",
          "Posición de la imagen"]),
        ("Pantalla", "Pantallas",
         ["Pantalla", "Rotación de pantalla",
          "Mantener pantalla encendida preparando"]),
        ("Usuarios", "Usuarios",
         ["Usuarios", "Miis", "¿Quién juega?",
          "Preguntar «¿Quién juega?» al abrir"]),
        ("amiibo", "Usuarios",
         ["amiibo", "Colección amiibo",
          "Cuando un juego busca un amiibo"]),
        ("Para tus juegos", "App",
         ["Para tus juegos", "Kits de construcción",
          "Companions", "Buscar kits nuevos",
          "Buscar kits ahora", "Kits por adelantado",
          "Kits para la próxima versión",
          "Companions automáticos",
          "Usar datos móviles", "Cancelar búsqueda",
          "Buscando kits…"]),
        ("Aspecto", "App",
         ["Aspecto", "Vista de inicio", "Tema",
          "Importar tema", "Fondo", "Color de fondo",
          "Atenuación", "Acento"]),
        ("Sensación", "App",
         ["Sensación", "Vibración",
          "Movimiento reducido", "Sonidos de menú"]),
        ("Avisos emergentes", "App",
         ["Avisos emergentes", "Lugar en los juegos",
          "Tiempo del aviso", "Tamaño del aviso",
          "Avisos a la vez", "Sonido del aviso"]),
        ("Panel en el juego", "App",
         ["Panel en el juego", "Pestaña de mods"]),
        ("Actualizaciones", "App",
         ["Actualizaciones",
          "Comprobar actualizaciones", "Novedades",
          "Actualizaciones beta"]),
        ("Cuenta", "App",
         ["Cuenta", "Mis informes",
          "Avisos de informes", "Enviar informes"]),
        ("Extras", "App",
         ["Extras", "Experiencia suave",
          "Pantalla de inicio",
          "Aviso de preparación de gráficos",
          "Aviso del driver de gráficos",
          "Jugar con el sonido de otras apps"]),
        ("Comprobaciones", "Ayuda",
         ["Comprobaciones",
          "Comprobación de preparación",
          "Autoprueba de gráficos"]),
        ("Sonda JIT y memoria", "Ayuda",
         ["Sonda JIT y memoria", "JIT ejecutable",
          "Arena del loader",
          "Resellado tras ejecutar",
          "Alias escribible (vm_remap)",
          "Alias de página RX", "Memoria disponible",
          "Huella física", "Techo aproximado",
          "Compartir resultado de la sonda"]),
        ("Preguntas y registros", "Ayuda",
         ["Preguntas y registros",
          "Preguntas y respuestas",
          "Compartir registro", "Enviar registro"]),
        ("Pruebas", "Desarrollador",
         ["Pruebas", "Avanzado", "Interruptores DM_",
          "Vista de desarrollador",
          "Mostrar opciones de desarrollador"]),
        ("Peanuts Native", "Acerca de",
         ["Peanuts Native", "Versión",
          "Juegos con perfil"]),
        ("Créditos y licencias", "Acerca de",
         ["Créditos y licencias", "Créditos",
          "Licencias", "Licencia de la fuente (OFL)",
          "Peanuts cracked"]),
    ]

    // Índice título|sección → grupo una vez
    // (r152-07.2): grupoDeFila recorría los
    // grupos y sus filas por cada fila del
    // índice (165) en cada tecla. El primero
    // que casa manda, como el bucle.
    private static let grupoPorFila: [String: String] = {
        var salida: [String: String] = [:]
        // Por índices y clave una vez
        // (r201-07.10): el for copiaba la
        // tupla y cada fila, y la clave
        // concatenada se montaba dos veces
        // por fila (mirar y guardar).
        for indiceGrupo in gruposPorFila.indices {
            for indiceFila in gruposPorFila[indiceGrupo]
                .2.indices {
                let clave = gruposPorFila[indiceGrupo]
                    .2[indiceFila] + "|"
                    + gruposPorFila[indiceGrupo].1
                if salida[clave] == nil {
                    salida[clave] =
                        gruposPorFila[indiceGrupo].0
                }
            }
        }
        return salida
    }()

    private static func grupoDeFila(
        _ titulo: String, seccion: String) -> String {
        grupoPorFila[titulo + "|" + seccion] ?? ""
    }

    var body: some View {
        // Sin NavigationStack envolviendo: el split ya navega, y
        // sin selección ligada las filas-botón no empujaban el
        // detalle en ancho compacto — en el iPhone en vertical
        // tocar una sección solo la pintaba y Ajustes quedaba
        // en la lista, sin llegar a ninguna sección. El
        // buscador va en la barra lateral y sus resultados
        // ocupan la propia barra: en el detalle no se veían
        // en compacto hasta empujarlo, que es justo lo que
        // no pasaba.
            // Una sola pasada por render (r131-07.1):
            // `resultados` repliega las 163 filas del
            // índice y las del feed en cada acceso, y
            // el cuerpo lo leía dos veces (vacío y
            // lista) por cada tecla.
            // Tema una vez (r158-07.10): se
            // leía por sección y por fila de
            // resultado (miles con el feed)
            // en cada render/tecla.
            let tema = self.tema
            // Sin búsqueda no hay resultados
            // que calcular (r158-07.10):
            // `resultados` plegaba y partía
            // la consulta vacía en cada
            // render para devolver [].
            // Vacío sin copiar (r192-07.1):
            // recortarJava copiaba entera una
            // búsqueda pegada de megas con
            // blanco en un extremo, por
            // render, solo para isEmpty.
            // Sobre la acotada, como Catálogo
            // (r219-07.4): pegar megas de espacios
            // escaneaba el pegado entero por render
            // antes del onChange que acota, y con
            // texto tras los espacios «buscando»
            // era sí aunque la consulta que manda
            // (256 bytes) quedaba vacía.
            let buscandoAjustes =
                !ModKits.recorteJavaVacio(
                    consultaAcotada(busqueda))
            let resultadosBusqueda = buscandoAjustes
                ? resultados : []
            return NavigationSplitView(
                preferredCompactColumn:
                    $columnaCompacta) {
                List(selection: $seccion) {
                    // Solo blancos ASCII no es búsqueda
                    // (trim() de Java, r68): salía «Sin
                    // resultados para « »» sin secciones.
                    if !buscandoAjustes {
                        // Por índices (r154-07.1/07.8):
                        // Array(enumerated()) copiaba
                        // las tuplas en cada render.
                        ForEach(Self.secciones.indices,
                                id: \.self) { i in
                            let nombre = Self.secciones[i]
                            Label(nombre,
                                  systemImage: Self.iconos[i])
                                // Texto del tema, no
                                // .primary del sistema
                                // (r138-07.1), como los
                                // captions de r137-07.1:
                                // la fila va sobre
                                // tema.tarjeta y el
                                // negro/blanco del
                                // sistema no es el texto
                                // del tema elegido.
                                .foregroundStyle(
                                    seccion == nombre
                                        ? tema.acento : tema.texto)
                                .tag(nombre)
                                .accessibilityFocused(
                                    $focoKits,
                                    equals: "seccion-"
                                        + nombre)
                        }
                    } else if resultadosBusqueda.isEmpty {
                        Text("Sin resultados para «\(consultaAcotada(busqueda))»")
                            .foregroundStyle(tema.texto2)
                        // Salida en pantalla (r93): sin
                        // esto había que reenfocar el
                        // campo para que saliera su
                        // «Cancelar».
                        Button("Limpiar búsqueda") {
                            busqueda = ""
                            // Desaparece al tocarlo
                            // (r251-07.4): el foco va
                            // a la primera sección,
                            // sin abrir el teclado
                            // del buscador del
                            // sistema (residual de
                            // r241-07.9 aquí).
                            focoKits =
                                "seccion-Biblioteca"
                        }
                        .accessibilityHint("Borra el texto buscado y vuelve a enseñar las secciones.")  // r127-07.7
                    } else {
                        // Por índices (r154-07.1): con
                        // el feed casando entero eran
                        // ~5 165 tuplas copiadas por
                        // render/tecla. Id = posición.
                        ForEach(resultadosBusqueda.indices,
                                id: \.self) { indice in
                            let fila = resultadosBusqueda[indice]
                            // Una sola pasada por fila
                            // (r136-07.2): subtítulo y
                            // pista llamaban a
                            // condicionFila y la de
                            // Atenuación recorre hasta
                            // 96 pasos de contraste.
                            // r139-07.2: la condición
                            // es del índice, no del
                            // kit homónimo del feed.
                            let condicion = fila.2
                                ? nil
                                : condicionFila(fila.0)
                            Button {
                                seccion = fila.1; busqueda = ""
                                columnaCompacta = .detail
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(fila.0)
                                        // r138-07.1: como la
                                        // barra lateral.
                                        .foregroundStyle(tema.texto)
                                    // Fila condicional
                                    // (r114-07.6): el
                                    // resultado llevaba a
                                    // la sección y la fila
                                    // no estaba, sin decir
                                    // qué encender para
                                    // verla.
                                    Text(fila.1
                                         + (condicion
                                            .map { " · " + $0 }
                                            ?? ""))
                                        .font(.caption)
                                        .foregroundStyle(tema.texto2)
                                }
                                // Objetivo 44 pt (r91).
                                .frame(minHeight: 44,
                                       alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            // Pista con destino y
                            // condición (r128-07.6),
                            // gemelo de r127-07.6: sin
                            // ella no decía que lleva
                            // a su sección, borra la
                            // búsqueda ni qué encender
                            // para ver la fila.
                            .accessibilityHint(
                                "Abre la sección "
                                    + fila.1
                                    + " y borra la búsqueda."
                                    + (condicion
                                        .map { " " + $0 + "." }
                                        ?? ""))
                        }
                    }
                }.temaFormulario()
                .navigationTitle("Ajustes")
                .searchable(text: $busqueda,
                            prompt: "Buscar en todos los ajustes")
                // Sin autocorrección ni mayúscula
                // inicial (r252-07.5), como el
                // buscador propio de Biblioteca:
                // lo tecleado se busca tal cual,
                // sin que el diccionario lo cambie.
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            } detail: {
                Form { contenido(seccion ?? "Biblioteca") }
                    .temaFormulario()
                    .navigationTitle(seccion ?? "Biblioteca")
            }
            // Fin de búsqueda/descarga (r240-08.1/
            // 08.2): el botón de cancelar que tenía
            // el foco desaparece; se devuelve al
            // botón que lo empezó, solo si el foco
            // seguía ahí (no se roba a quien ya
            // recorrió otra parte de la pantalla).
            .onChange(of: trabajoKits.buscando) {
                _, buscando in
                if !buscando, filaKitVisible,
                   focoKits == "cancelar-busqueda" {
                    focoKits = "buscar-kits"
                }
            }
            .onChange(of: trabajoKits.instalando) {
                antes, nuevo in
                if nuevo == nil, filaKitVisible,
                   let antes,
                   focoKits == "cancelar-kit-" + antes
                    || focoKits
                        == "progreso-kit-" + antes {
                    focoKits = "kit-" + antes
                }
            }
            .onChange(of: trabajoKits.descargandoKit) {
                _, descargando in
                // De descargar a instalar el
                // «Cancelar» desaparece y queda el
                // progreso con el kit.
                if !descargando, filaKitVisible,
                   let enCurso = trabajoKits.instalando,
                   focoKits == "cancelar-kit-" + enCurso {
                    focoKits = "progreso-kit-" + enCurso
                }
            }
            .onChange(of: busqueda) { _, nuevo in
                // Tope por prefijo (r175-07.2):
                // pegar megas en el buscador se
                // contaba entero antes de acotar;
                // igual en Biblioteca/Juegos y
                // Avanzado/editor. Mismo recorte.
                if nuevo.utf8.prefix(257).count > 256 {
                    busqueda = textoAcotado(nuevo, maximo: 256)
                }
            }
            .onAppear {
                // Espejos del feed releídos al aparecer: esta
                // vista vive dos veces (pestaña y hoja desde
                // Biblioteca) y el espejo de la que quedó
                // detrás enseñaba el permiso de antes —p. ej.
                // «Buscar kits» encendido ya apagado en la
                // hoja, o apagado mientras el feed bajaba—.
                // Reescribir el mismo valor no cambia nada.
                buscarKitsFeed = FeedKits.permitido
                modoKitsFeed = FeedKits.modo
                datosMovilesFeed = FeedKits.datosMoviles
                kitsSiguientes = FeedKits.boolEstricto(
                    "pnk_feed.kits_next", defecto: true)
                companionsAutomaticos = FeedKits
                    .boolEstricto("pnk_feed.companions_auto")
            }
            .toolbar {
                if esHoja {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") { cerrar() }
                            .disabled((instalandoAqui
                                       && trabajoKits.instalando != nil)
                                      || kitSinFirmarPendiente != nil)
                            // Apagado con su motivo
                            // (r113-07.8): en otra sección
                            // que App no se veía el kit en
                            // curso y «Cerrar» en gris no
                            // decía por qué ni qué esperar.
                            .accessibilityLabel(
                                (instalandoAqui
                                    && trabajoKits.instalando != nil)
                                    || kitSinFirmarPendiente != nil
                                    ? "Cerrar: hay un kit en curso o esperando tu sí"
                                    : "Cerrar")
                    }
                }
            }
            // Cerrar la hoja con un kit del feed bajando
            // destruía el estado: el aviso de fin se
            // perdía y un kit tier 2 quedaba preparado
            // esperando un segundo sí que ya no se podía
            // enseñar (r35). En pestaña no aplica.
            // Buscar kits no atrapa la hoja (r95): solo
            // deja una instantánea guardada que al volver
            // se relee, y con reintentos y timeouts la
            // búsqueda podía encerrar al jugador minutos
            // sin cancelar ni salir.
            .interactiveDismissDisabled(
                esHoja && ((instalandoAqui
                            && trabajoKits.instalando != nil)
                           || kitSinFirmarPendiente != nil))
            .sheet(isPresented: $mostrandoAyuda) { AyudaBibliotecaView() }
            .sheet(isPresented: $mostrandoCatalogo) { CatalogoView() }
            .sheet(isPresented: $mostrandoCambios) { novedades }
            .sheet(isPresented: $exportandoRegistro) {
                NavigationStack {
                    Form {
                        ShareLink(item: registroCompartido ?? "") {
                            Label("Compartir registro",
                                  systemImage: "square.and.arrow.up")
                        }
                        // Pista (r128-07.10), gemelo
                        // de r127-07.7.
                        .accessibilityHint("Abre la hoja de compartir del sistema con el registro; nada se envía sin tu permiso.")
                        Text("Incluye el registro del motor. Las rutas de tu "
                             + "iPhone y tu ID de jugador van ocultos; "
                             + "compártelo solo con quien quieras que "
                             + "lo vea.")
                            .font(.caption).foregroundStyle(tema.texto2)
                    }.temaFormulario()
                    .navigationTitle("Compartir registro")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Cerrar") {
                                exportandoRegistro = false
                            }
                            .accessibilityHint("Cierra la hoja de compartir registro.")  // r128-07.10
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .alert("Ajustes", isPresented: Binding(
                        get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
                Button("Vale", role: .cancel) {}
            } message: { Text(aviso ?? "") }
            // Los dos diálogos de kit cuelgan de la raíz, no
            // de la sección App (r91): la descarga puede
            // terminar con el jugador en otra sección (o
            // buscando en la barra lateral) y el anfitrión
            // ya no estaba en pantalla; con «Cerrar»
            // deshabilitado y el gesto de cierre bloqueado
            // mientras kitSinFirmarPendiente espera, la hoja
            // quedaba atrapada sin diálogo visible. Antes se
            // forzaba seccion = "App" al terminar, que
            // arrancaba al jugador de donde estaba.
            // Permiso antes de descargar: sin este sí no se toca la red
            // para este kit, esté el feed permitido o no.
            .confirmationDialog("¿Descargar e instalar este kit?",
                                isPresented: Binding(
                                    get: { kitPendiente != nil },
                                    set: { if !$0 { kitPendiente = nil } }),
                                titleVisibility: .visible) {
                Button("Descargar e instalar") {
                    if let entrada = kitPendiente {
                        kitPendiente = nil
                        descargarKitDelFeed(entrada)
                    }
                }
                Button("Cancelar", role: .cancel) { kitPendiente = nil }
            } message: {
                Text(textoPermisoKit(kitPendiente))
            }
            // Tier 2: el kit bajado no está firmado; solo se instala con
            // este sí explícito, como el «Confío en este archivo» del
            // original. Decir no descarta la descarga.
            .confirmationDialog("Este kit no está firmado",
                                isPresented: Binding(
                                    get: { kitSinFirmarPendiente != nil },
                                    set: {
                                        // Cerrar sin responder también es
                                        // un no: la descarga se descarta.
                                        if !$0, let preparado = kitSinFirmarPendiente {
                                            FeedKits.descartarKitPreparado(preparado)
                                            kitSinFirmarPendiente = nil
                                            trabajoKits.esperandoSi = false
                                        }
                                    }),
                                titleVisibility: .visible) {
                Button("Confío en este archivo: instalar") {
                    if let preparado = kitSinFirmarPendiente {
                        kitSinFirmarPendiente = nil
                        // esperandoSi se apaga al pasar a
                        // instalando: apagarlo aquí dejaba
                        // un hueco para arrancar otra
                        // descarga desde la otra instancia.
                        Task {
                            await instalarKitDelFeed(preparado,
                                                     permitirSinFirmar: true)
                        }
                    }
                }
                Button("No instalar", role: .cancel) {
                    if let preparado = kitSinFirmarPendiente {
                        FeedKits.descartarKitPreparado(preparado)
                        // Sin «» del nombre
                        // (r117-07.9), como en los
                        // diálogos de r112-07.6.
                        aviso = "No se ha instalado el kit de "
                            + "\(Self.sinComillasAngulares(preparado.entrada.nombre)) y la descarga "
                            + "se ha descartado."
                    }
                    kitSinFirmarPendiente = nil
                    trabajoKits.esperandoSi = false
                }
            } message: {
                Text("«\(Self.sinComillasAngulares(kitSinFirmarPendiente?.entrada.nombre ?? ""))»"
                     + (Self.versionVisibleKit(
                            kitSinFirmarPendiente?
                                .versionKit ?? "").isEmpty
                        ? ""
                        : ", kit \(Self.sinComillasAngulares(Self.versionVisibleKit(kitSinFirmarPendiente?.versionKit ?? "")))") // r255-08.1
                     // El tamaño otra vez en este sí
                     // (r111-07.10), como en el de
                     // descargar: era el único diálogo
                     // que no decía qué archivo es.
                     + ((kitSinFirmarPendiente?.entrada
                            .tamano ?? 0) > 0
                        ? " (" + textoTamanoArchivo(
                            kitSinFirmarPendiente?
                                .entrada.tamano ?? 0) + ")"
                        : "")
                     // La sustitución también en este
                     // sí (r116-07.10), el que instala:
                     // el primero la decía y este no.
                     + ((kitSinFirmarPendiente.map {
                            hayKitRegistrado($0.entrada)
                        } ?? false)
                        ? ". Al instalarlo sustituye al "
                            + "kit ya registrado de este "
                            + "juego: su archivo queda, "
                            + "pero deja de ser el que "
                            + "manda al construir"
                        : "")
                     // También sin kit del feed
                     // registrado (r256-08.4): un
                     // kit manual renombrado no
                     // casa por el prefijo y el
                     // diálogo callaba que puede
                     // seguir mandando él.
                     + ". Si tienes otro kit "
                     + "importado a mano de este "
                     + "juego con mejor nivel o "
                     + "versión, ese sigue mandando "
                     + "al construir"
                     + ". Puede "
                     + "cambiar los ajustes y las listas de shaders de este "
                     + "juego. No puede cambiar el código del juego: la app "
                     + "lo rechaza sin firma. Solo este archivo; la app "
                     + "pregunta por cada uno.")
            }
            .onChange(of: tienda.ajustes.avisosEmergentes) { _, _ in
                muestraAvisos = true
            }
            .onChange(of: tienda.ajustes.avisosEnJuegos) { _, _ in
                muestraAvisos = true
            }
            .onChange(of: tienda.ajustes.tiempoAviso) { _, _ in
                muestraAvisos = true
            }
            .onChange(of: tienda.ajustes.tamanoAviso) { _, _ in
                muestraAvisos = true
            }
            .onChange(of: tienda.ajustes.avisosALaVez) { _, _ in
                muestraAvisos = true
            }
            .onChange(of: tienda.ajustes.sonidoAviso) { _, nuevo in
                // El toggle del original solo muestra la
                // muestra al encender (r60).
                if nuevo { muestraAvisos = true }
            }
            .fileImporter(isPresented: $importandoTema,
                          allowedContentTypes: [.zip, .item],
                          allowsMultipleSelection: false) { resultado in
                let url: URL
                switch resultado {
                case .failure(let error):
                    aviso = mensajeErrorSelector(
                        error, que: "el archivo del tema")
                    return
                case .success(let urls):
                    guard let primera = urls.first else {
                        aviso = "El selector no devolvió ningún "
                            + "archivo. Inténtalo de nuevo."
                        return
                    }
                    url = primera
                }
                // Fuera del hilo principal
                // (r243-07.2): leer hasta 16 MiB
                // y copiarlos a [UInt8] al juzgar
                // el zip congelaba Ajustes con
                // un archivo lento/de iCloud.
                // Una lectura cada vez, como
                // cuando el hilo principal la
                // serializaba; mismos avisos.
                // Segunda elección mientras la
                // primera aún se lee (r244-07.1):
                // se descartaba en silencio y el
                // archivo elegido parecía no
                // hacer nada. Se dice, como el
                // kit que ya se importa.
                guard !leyendoTema else {
                    aviso = "Ya se está leyendo un "
                        + "archivo de tema; espera a "
                        + "que termine antes de "
                        + "importar otro."
                    return
                }
                leyendoTema = true
                Task { @MainActor in
                    let resultado = await Task.detached(
                        priority: .userInitiated) {
                        () -> (leido: Bool, nombre: String?) in
                        let accediendo = url
                            .startAccessingSecurityScopedResource()
                        defer {
                            if accediendo {
                                url.stopAccessingSecurityScopedResource()
                            }
                        }
                        // La entrada de desbloqueo son
                        // 4 KB; un archivo de gigas no
                        // es un tema y no se carga entero.
                        guard let datos = url.datosSiNoPasaDe(
                            16 * 1024 * 1024) else {
                            return (false, nil)
                        }
                        return (true, TemaPeanuts
                            .temaDesbloqueado(porArchivo: datos))
                    }.value
                    leyendoTema = false
                    // Ilegible o enorme no es «no
                    // desbloquea» (r114-07.9).
                    guard resultado.leido else {
                        aviso = "No se pudo leer ese archivo "
                            + "o pasa de 16 MB: no se ha "
                            + "importado nada."
                        return
                    }
                    if let nombre = resultado.nombre {
                        tienda.ajustes
                            .temaInviernoDesbloqueado = true
                        tienda.ajustes.tema = nombre
                        aviso = "\(nombre) está desbloqueado. ¡Felices fiestas!"
                    } else {
                        aviso = "Ese archivo no desbloquea ningún tema."
                    }
                }
            }
    }

    /// Códigos de consola del original (`GameLanguage.CODES`,
    /// en su orden) con su nombre en español.
    private static let idiomasConsola = IdiomasConsola.lista

    // Inicios de dígitos de plano() una vez
    // (r160-07.8): los arrays literales (46 y
    // 8 inicios) se construían por cada escalar
    // dígito, y plano() corre 4 veces por
    // entrada del feed (5 000) en cada tecla
    // del buscador de Ajustes.
    private static let iniciosDigitosPlano: [UInt32] = [
        0x0660, 0x06F0, 0x07C0, 0x0966, 0x09E6,
        0x0A66, 0x0AE6, 0x0B66, 0x0BE6, 0x0C66,
        0x0CE6, 0x0D66, 0x0DE6, 0x0E50, 0x0ED0,
        0x0F20, 0x1040, 0x1090, 0x17E0, 0x1810,
        0x1946, 0x19D0, 0x1A80, 0x1A90, 0x1B50,
        0x1BB0, 0x1C40, 0x1C50, 0xA620, 0xA8D0,
        0xA900, 0xA9D0, 0xA9F0, 0xAA50, 0xABF0,
        0x104A0, 0x11066, 0x110F0, 0x11136,
        0x111D0, 0x112F0, 0x11450, 0x114D0,
        0x11650, 0x116C0, 0x11730, 0x118E0,
        0x11C50, 0x11D50, 0x11DA0, 0x16A60,
        0x16AC0, 0x16B50]
    // Ordenada (r172-07.2): iba en el orden
    // de los case y first(where:) la
    // recorria entera por escalar; los
    // rangos son disjuntos, el orden no
    // manda en el inicio que casa.
    private static let iniciosDigitosPlano2: [UInt32] = [
        0x10D30, 0x11950, 0x11F50, 0x1E140,
        0x1E2F0, 0x1E4F0, 0x1E950, 0x1FBF0]

    /// Inicio del bloque de digitos de un
    /// escalar por biseccion (r172-07.1):
    /// first(where:) recorria los 53 inicios
    /// en orden por cada escalar digito, y
    /// plano() corre 4 veces por entrada del
    /// feed (5 000) en cada tecla. Las dos
    /// tablas van ordenadas y sus rangos de
    /// diez son disjuntos: el mayor inicio
    /// que no pasa del valor es el unico
    /// que puede casar, como el first.
    private static func inicioDigitoPlano(
        _ valor: UInt32,
        en inicios: [UInt32]) -> UInt32? {
        var bajo = 0
        var alto = inicios.count
        while bajo < alto {
            let medio = (bajo + alto) / 2
            if inicios[medio] <= valor {
                bajo = medio + 1
            } else {
                alto = medio
            }
        }
        guard bajo > 0 else { return nil }
        let inicio = inicios[bajo - 1]
        return valor - inicio <= 9 ? inicio : nil
    }

    // Tablas de transliteración de plano() una vez
    // (r161-07.1): 86 literales (arrays y diccionarios
    // de hasta ~140 entradas) se construían por cada
    // escalar que casaba, y plano() corre 4 veces por
    // entrada del feed (5 000) en cada tecla del
    // buscador. Mismas tablas, mismo orden y valores.
    private static let tablaPlano1: [String] = [
                        "1 7", "1 9", "1 10",
                        "1 3", "2 3", "1 5",
                        "2 5", "3 5", "4 5",
                        "1 6", "5 6", "1 8",
                        "3 8", "5 8", "7 8",
                        "1"]
    private static let tablaPlano2: [String] = [
                        "i", "ii", "iii", "iv",
                        "v", "vi", "vii",
                        "viii", "ix", "x",
                        "xi", "xii"]
    private static let tablaPlano3: [String] = [
                        "a", "b", "g", "d",
                        "e", "z", "e", "th",
                        "i", "k", "l", "m",
                        "n", "x", "o", "p",
                        "r", "", "s", "t",
                        "y", "ph", "ch",
                        "ps", "o", "i", "y",
                        "a", "e", "i", "y",
                        "y",
                        "a", "b", "g", "d",
                        "e", "z", "e", "th",
                        "i", "k", "l", "m",
                        "n", "x", "o", "p",
                        "r", "s", "s", "t",
                        "y", "ph", "ch",
                        "ps", "o"]
    private static let tablaPlano4: [UInt32: String] = [
                        0x1D00: "a", 0x1D03: "b",
                        0x1D04: "c", 0x1D05: "d",
                        0x1D07: "e", 0x1D0B: "k",
                        0x1D0C: "l", 0x1D0D: "m",
                        0x1D0E: "n", 0x1D0F: "o",
                        0x1D18: "p", 0x1D19: "r",
                        0x1D1B: "t", 0x1D1C: "u",
                        0x1D20: "v", 0x1D21: "w",
                        0x1D22: "z", 0xA730: "f",
                        0xA731: "s", 0x1D2C: "a",
                        0x1D2D: "b", 0x1D2E: "d",
                        0x1D2F: "e", 0x1D30: "g",
                        0x1D31: "h", 0x1D32: "i",
                        0x1D33: "j", 0x1D34: "k",
                        0x1D35: "l", 0x1D36: "m",
                        0x1D37: "n", 0x1D38: "o",
                        0x1D39: "p", 0x1D3A: "r",
                        0x1D3B: "t", 0x1D3C: "u",
                        0x1D3D: "v", 0x1D3E: "w",
                        0x1D43: "a", 0x1D47: "b",
                        0x1D48: "d", 0x1D49: "e",
                        0x1D4D: "g", 0x1D4F: "k",
                        0x1D50: "m", 0x1D52: "o",
                        0x1D56: "p", 0x1D57: "t",
                        0x1D58: "u", 0x1D5B: "v",
                        0x1D9C: "c", 0x1DA0: "f",
                        0x1DA2: "i", 0x1DA6: "r",
                        0x1DA8: "s", 0x1DA9: "t",
                        0x1DAB: "u", 0x1DBB: "z",
                        0x02B0: "h", 0x02B2: "j",
                        0x02B3: "r", 0x02B7: "w",
                        0x02B8: "y", 0x02E0: "l",
                        0x02E1: "s", 0x02E2: "x",
                        0x02E3: "x",
                    ]
    private static let tablaPlano5: [String] = [
                        "a", "b", "v", "g",
                        "d", "e", "zh", "z",
                        "i", "y", "k", "l",
                        "m", "n", "o", "p",
                        "r", "s", "t", "u",
                        "f", "kh", "ts", "ch",
                        "sh", "shch", "", "y",
                        "", "e", "yu", "ya"]
    private static let tablaPlano6: [UInt32: String] = [
                        0x0400: "e", 0x0450: "e",
                        0x0401: "yo", 0x0451: "yo",
                        0x0402: "dj", 0x0452: "dj",
                        0x0403: "gj", 0x0453: "gj",
                        0x0404: "ye", 0x0454: "ye",
                        0x0405: "dz", 0x0455: "dz",
                        0x0406: "i", 0x0456: "i",
                        0x0407: "yi", 0x0457: "yi",
                        0x0408: "j", 0x0458: "j",
                        0x0409: "lj", 0x0459: "lj",
                        0x040A: "nj", 0x045A: "nj",
                        0x040B: "c", 0x045B: "c",
                        0x040C: "kj", 0x045C: "kj",
                        0x040D: "i", 0x045D: "i",
                        0x040E: "u", 0x045E: "u",
                        0x040F: "dzh",
                        0x045F: "dzh",
                        0x0490: "g", 0x0491: "g",
                    ]
    private static let tablaPlano7: [UInt32: String] = [
                        0x2102: "c", 0x210D: "h",
                        0x2115: "n", 0x2119: "p",
                        0x211A: "q", 0x211D: "r",
                        0x2124: "z", 0x212C: "b",
                        0x212D: "c", 0x212F: "e",
                        0x2130: "e", 0x2131: "f",
                        0x2133: "m", 0x2134: "o",
                        0x210A: "g", 0x210B: "h",
                        0x210C: "h", 0x210F: "h",
                        0x2110: "i", 0x2111: "i",
                        0x2112: "l", 0x2113: "l",
                        0x2118: "p", 0x211B: "r",
                        0x211C: "r", 0x0262: "g",
                        0x029C: "h", 0x0280: "r",
                        0x026A: "i", 0x028F: "y",
                        0x0299: "b", 0x0274: "n",
                        0x029F: "l", 0x029B: "g",
                        0x2071: "i", 0x207F: "n",
                        0x2090: "a", 0x2091: "e",
                        0x2092: "o", 0x2093: "x",
                        0x2094: "e", 0x2095: "h",
                        0x2096: "k", 0x2097: "l",
                        0x2098: "m", 0x2099: "n",
                        0x209A: "p", 0x209B: "s",
                        0x209C: "t", 0xA732: "aa",
                        0xA733: "aa", 0xA734: "ao",
                        0xA735: "ao", 0xA736: "au",
                        0xA737: "au", 0xA738: "av",
                        0xA739: "av", 0xA73A: "av",
                        0xA73B: "av", 0xA73C: "ay",
                        0xA73D: "ay", 0xA728: "tz",
                        0xA729: "tz", 0xA74E: "oo",
                        0xA74F: "oo", 0xA760: "vy",
                        0xA761: "vy", 0xA764: "th",
                        0xA765: "th", 0xA766: "th",
                        0xA767: "th",
                        0xA768: "vend",
                        0xA769: "vend",
                        0xA76A: "et", 0xA76B: "et",
                        0xA76C: "is", 0xA76D: "is",
                        0xA76E: "con",
                        0xA76F: "con",
                        0xA770: "us", 0xA771: "us",
                        0xA788: "um", 0x0587: "ev",
                        0xFB13: "mn", 0xFB14: "me",
                        0xFB15: "mi", 0xFB16: "wn",
                        0xFB17: "mkh",
                    ]
    private static let tablaPlano8: [String] = [
                        "a", "b", "g", "d", "e",
                        "z", "e", "y", "t", "zh",
                        "i", "l", "kh", "ts",
                        "k", "h", "dz", "gh",
                        "ch", "m", "y", "n",
                        "sh", "o", "ch", "p",
                        "j", "r", "s", "v", "t",
                        "r", "ts", "v", "ph",
                        "q", "o", "f"]
    private static let tablaPlano9: [String] = [
                        "a", "b", "g", "d", "e",
                        "v", "z", "t", "i", "k",
                        "l", "m", "n", "o", "p",
                        "zh", "r", "s", "t", "u",
                        "ph", "kh", "gh", "q",
                        "sh", "ch", "ts", "dz",
                        "ts", "ch", "kh", "j",
                        "h"]
    private static let tablaPlano10: [UInt32: String] = [
                        0x1F12A: "s", 0x1F12B: "c",
                        0x1F12C: "r", 0x1F12D: "cd",
                        0x1F12E: "wz",
                        0x1F18A: "p", 0x1F18B: "ic",
                        0x1F18C: "pa", 0x1F18D: "sa",
                        0x1F18E: "ab", 0x1F18F: "wc",
                    ]
    private static let tablaPlano11: [UInt32: String] = [
                        0x0180: "b", 0x0181: "b",
                        0x0182: "b", 0x0183: "b",
                        0x0184: "b", 0x0185: "b",
                        0x0186: "o", 0x0187: "c",
                        0x0188: "c", 0x0189: "d",
                        0x018A: "d", 0x018B: "d",
                        0x018C: "d", 0x018D: "d",
                        0x018E: "e", 0x018F: "e",
                        0x0190: "e", 0x0191: "f",
                        0x0192: "f", 0x0193: "g",
                        0x0194: "g", 0x0195: "hv",
                        0x0196: "i", 0x0197: "i",
                        0x0198: "k", 0x0199: "k",
                        0x019A: "l", 0x019B: "l",
                        0x019C: "m", 0x019D: "n",
                        0x019E: "n", 0x019F: "o",
                        0x01A0: "o", 0x01A1: "o",
                        0x01A2: "oi", 0x01A3: "oi",
                        0x01A4: "p", 0x01A5: "p",
                        0x01A6: "yr", 0x01A7: "s",
                        0x01A8: "s", 0x01A9: "sh",
                        0x01AA: "sh", 0x01AB: "t",
                        0x01AC: "t", 0x01AD: "t",
                        0x01AE: "t", 0x01AF: "u",
                        0x01B0: "u", 0x01B1: "u",
                        0x01B2: "v", 0x01B3: "y",
                        0x01B4: "y", 0x01B5: "z",
                        0x01B6: "z", 0x01B7: "zh",
                        0x01B8: "zh", 0x01B9: "zh",
                        0x01BA: "zh", 0x01BB: "z",
                        0x01BC: "z", 0x01BD: "z",
                        0x01BE: "z", 0x01BF: "w",
                        0x0250: "a", 0x0251: "a",
                        0x0252: "o", 0x0253: "b",
                        0x0254: "o", 0x0255: "c",
                        0x0256: "d", 0x0257: "d",
                        0x0258: "e", 0x0259: "e",
                        0x025A: "e", 0x025B: "e",
                        0x025C: "e", 0x025D: "e",
                        0x025E: "e", 0x025F: "j",
                        0x0260: "g", 0x0261: "g",
                        0x0262: "g", 0x0263: "g",
                        0x0264: "o", 0x0265: "h",
                        0x0266: "h", 0x0267: "h",
                        0x0268: "i", 0x0269: "i",
                        0x026A: "i", 0x026B: "l",
                        0x026C: "l", 0x026D: "l",
                        0x026E: "l", 0x026F: "m",
                        0x0270: "m", 0x0271: "m",
                        0x0272: "n", 0x0273: "n",
                        0x0274: "n", 0x0275: "o",
                        0x0276: "oe", 0x0277: "o",
                        0x0278: "ph", 0x0279: "r",
                        0x027A: "r", 0x027B: "r",
                        0x027C: "r", 0x027D: "r",
                        0x027E: "r", 0x027F: "r",
                        0x0280: "r", 0x0281: "r",
                        0x0282: "s", 0x0283: "sh",
                        0x0284: "j", 0x0285: "sh",
                        0x0286: "sh", 0x0287: "t",
                        0x0288: "t", 0x0289: "u",
                        0x028A: "u", 0x028B: "v",
                        0x028C: "v", 0x028D: "w",
                        0x028E: "y", 0x028F: "y",
                        0x0290: "z", 0x0291: "z",
                        0x0292: "zh", 0x0293: "zh",
                        0x0299: "b", 0x029A: "e",
                        0x029B: "g", 0x029C: "h",
                        0x029D: "j", 0x029E: "k",
                        0x029F: "l", 0x02A0: "q",
                        0x02A3: "dz", 0x02A4: "dzh",
                        0x02A5: "dz", 0x02A6: "ts",
                        0x02A7: "tsh", 0x02A8: "tch",
                        0x02A9: "f", 0x02AA: "ls",
                        0x02AB: "lz",
                    ]
    private static let tablaPlano12: [String] = [
                        "a", "b", "g", "d", "h",
                        "v", "z", "kh", "t", "y",
                        "k", "k", "l", "m", "m",
                        "n", "n", "s", "a", "p",
                        "p", "ts", "ts", "q",
                        "r", "sh", "t"]
    private static let tablaPlano13: [String] = [
                        "a", "b", "g", "d", "e",
                        "v", "z", "t", "i", "k",
                        "l", "m", "n", "o", "p",
                        "zh", "r", "s", "t", "u",
                        "ph", "kh", "gh", "q",
                        "sh", "ch", "ts", "dz",
                        "ts", "ch", "kh", "j",
                        "e", "e", "i", "v", "h",
                        "o"]
    private static let tablaPlano14: [UInt32: String] = [
                        0xA640: "z", 0xA641: "z",
                        0xA642: "dz", 0xA643: "dz",
                        0xA644: "dz", 0xA645: "dz",
                        0xA646: "i", 0xA647: "i",
                        0xA648: "dj", 0xA649: "dj",
                        0xA64A: "u", 0xA64B: "u",
                        0xA64C: "o", 0xA64D: "o",
                        0xA64E: "", 0xA64F: "",
                        0xA650: "y", 0xA651: "y",
                        0xA652: "ye", 0xA653: "ye",
                        0xA654: "yu", 0xA655: "yu",
                        0xA656: "ya", 0xA657: "ya",
                        0xA658: "e", 0xA659: "e",
                        0xA65A: "e", 0xA65B: "e",
                        0xA65C: "ye", 0xA65D: "ye",
                        0xA65E: "y", 0xA65F: "y",
                        0xA660: "ts", 0xA661: "ts",
                        0xA662: "d", 0xA663: "d",
                        0xA664: "l", 0xA665: "l",
                        0xA666: "m", 0xA667: "m",
                        0xA668: "o", 0xA669: "o",
                        0xA66A: "o", 0xA66B: "o",
                        0xA66C: "o", 0xA66D: "o",
                        0xA66E: "o",
                        0xA680: "dv", 0xA681: "dv",
                        0xA682: "dzv", 0xA683: "dzv",
                        0xA684: "zhv", 0xA685: "zhv",
                        0xA686: "ch", 0xA687: "ch",
                        0xA688: "dz", 0xA689: "dz",
                        0xA68A: "t", 0xA68B: "t",
                        0xA68C: "tv", 0xA68D: "tv",
                        0xA68E: "tsv", 0xA68F: "tsv",
                        0xA690: "ts", 0xA691: "ts",
                        0xA692: "tch", 0xA693: "tch",
                        0xA694: "hv", 0xA695: "hv",
                        0xA696: "shv", 0xA697: "shv",
                        0xA698: "o", 0xA699: "o",
                        0xA69A: "o", 0xA69B: "o",
                    ]
    private static let tablaPlano15: [String] = [
                        "v", "d", "o", "s", "t",
                        "t", "", "e", "u"]
    private static let tablaPlano16: [String] = [
                        "a", "e", "i", "o", "u",
                        "v", "ga", "ka", "ge",
                        "gi", "go", "gu", "gv",
                        "ha", "he", "hi", "ho",
                        "hu", "hv", "la", "le",
                        "li", "lo", "lu", "lv",
                        "ma", "me", "mi", "mo",
                        "mu", "na", "hna", "nah",
                        "ne", "ni", "no", "nu",
                        "nv", "qua", "que", "qui",
                        "quo", "quu", "quv", "sa",
                        "s", "se", "si", "so",
                        "su", "sv", "da", "ta",
                        "de", "te", "di", "ti",
                        "do", "du", "dv", "dla",
                        "tla", "tle", "tli",
                        "tlo", "tlu", "tlv",
                        "tsa", "tse", "tsi",
                        "tso", "tsu", "tsv", "wa",
                        "we", "wi", "wo", "wu",
                        "wv", "ya", "ye", "yi",
                        "yo", "yu", "yv"]
    private static let tablaPlano17: [String] = [
                        "", "a", "a", "w", "i", "y",
                        "a", "b", "h", "t", "th", "j",
                        "h", "kh", "d", "dh", "r", "z",
                        "s", "sh", "s", "d", "t", "z",
                        "a", "gh", "k", "k", "y", "y",
                        "y", "", "f", "q", "k", "l",
                        "m", "n", "h", "w", "a", "y",
                    ]
    private static let tablaPlano18: [String] = [
                        "a", "", "b", "g", "g", "d",
                        "d", "h", "w", "z", "h", "t",
                        "t", "y", "y", "k", "l", "m",
                        "n", "s", "s", "a", "p", "p",
                        "s", "q", "r", "sh", "t", "bh",
                        "gh", "dh",
                    ]
    private static let tablaPlano19: [String] = [
                        "f", "v", "u", "y", "y", "w",
                        "th", "d", "a", "o", "a", "ae",
                        "o", "o", "o", "oe", "on", "r",
                        "k", "c", "k", "g", "ng", "g",
                        "g", "w", "h", "h", "h", "h",
                        "n", "n", "n", "i", "e", "j",
                        "g", "ae", "a", "e", "p", "z",
                        "s", "s", "s", "c", "z", "t",
                        "t", "d", "b", "b", "p", "p",
                        "e", "m", "m", "m", "l", "l",
                        "ng", "ng", "d", "o", "ea", "io",
                        "kw", "k", "k", "st", "y", "y",
                        "y", "q", "x",
                    ]
    private static let tablaPlano20: [String] = [
                        "b", "l", "f", "s", "n", "h",
                        "d", "t", "c", "q", "m", "g",
                        "ng", "st", "r", "a", "o", "u",
                        "e", "i", "ea", "oi", "ui", "ia",
                        "x", "p",
                    ]
    private static let tablaPlano21: [String] = [
                        "a", "a", "v", "v", "g", "g",
                        "d", "d", "e", "e", "s", "s",
                        "z", "z", "e", "e", "th", "th",
                        "i", "i", "k", "k", "l", "l",
                        "m", "m", "n", "n", "x", "x",
                        "o", "o", "p", "p", "r", "r",
                        "s", "s", "t", "t", "u", "u",
                        "ph", "ph", "kh", "kh", "ps", "ps",
                        "o", "o",
                    ]
    private static let tablaPlano22: [String] = [
                        "sh", "sh", "f", "f", "kh", "kh",
                        "h", "h", "j", "j", "ch", "ch",
                        "ti", "ti",
                    ]
    private static let tablaPlano23: [String] = [
                        "a", "b", "v", "g", "d", "e",
                        "zh", "dz", "z", "i", "i", "i",
                        "dj", "k", "lj", "m", "n", "o",
                        "p", "r", "s", "t", "u", "f",
                        "kh", "o", "p", "sht", "ts", "ch",
                        "sh", "y", "y", "e", "kh", "yu",
                        "e", "e", "yo", "ye", "u", "yu",
                        "f", "i", "sht", "a", "m", "ch",
                    ]
    private static let tablaPlano24: [String] = [
                        "a", "b", "g", "d", "e", "q",
                        "j", "h", "th", "i", "k", "l",
                        "m", "n", "j", "u", "p", "",
                        "r", "s", "t", "w", "f", "ng",
                        "hw", "o",
                    ]
    private static let tablaPlano25: [String] = [
                        "i", "e", "a", "a", "o", "oo",
                        "i", "e", "a", "a", "o", "oo",
                        "ay", "ow", "wu", "y", "h", "p",
                        "b", "t", "d", "ch", "j", "k",
                        "g", "f", "v", "dh", "th", "s",
                        "z", "sh", "zh", "r", "l", "m",
                        "n", "ng", "oi", "ew",
                    ]
    private static let tablaPlano26: [String] = [
                        "p", "t", "k", "f", "th", "s",
                        "sh", "ch", "y", "ng", "b", "d",
                        "g", "v", "dh", "z", "zh", "j",
                        "w", "h", "l", "m", "i", "e",
                        "a", "a", "o", "oo", "ow", "a",
                        "r", "n", "i", "e", "i", "u",
                        "o", "oo", "oi", "aw", "ar", "or",
                        "air", "err", "ar", "ear", "ian", "yew",
                    ]
    private static let tablaPlano27: [String] = [
                        "a", "b", "bh", "g", "gh", "j",
                        "j", "d", "dh", "dd", "ddh", "e",
                        "f", "k", "k", "kh", "h", "h",
                        "h", "hh", "aa", "kh", "kh", "q",
                        "q", "i", "zh", "zh", "zh", "l",
                        "m", "n", "gn", "ng", "p", "u",
                        "r", "rr", "gh", "gh", "gh", "s",
                        "ss", "sh", "t", "th", "ch", "tt",
                        "v", "w", "y", "z", "z", "zz",
                        "e", "o",
                    ]
    private static let tablaPlano28: [String] = [
                        "a", "ee", "i", "e", "u", "oo",
                        "o", "ng", "n", "b", "p", "t",
                        "j", "ch", "d", "r", "rr", "s",
                        "gb", "f", "k", "l", "n", "m",
                        "ny", "n", "h", "w", "y", "ny",
                        "j", "ch", "r",
                    ]
    private static let tablaPlano29: [String] = [
                        "k", "kh", "kh", "kh", "kh", "ng",
                        "ch", "ch", "ch", "s", "ch", "y",
                        "d", "t", "th", "th", "th", "n",
                        "d", "t", "th", "th", "th", "n",
                        "b", "p", "ph", "f", "ph", "f",
                        "ph", "m", "y", "r", "ru", "l",
                        "lu", "w", "s", "s", "s", "h",
                        "l", "o", "h", "", "a", "a",
                        "aa", "am", "i", "ii", "ue", "uee",
                        "u", "uu", "", "", "", "",
                        "", "e", "ae", "o", "ai", "ai",
                        "", "", "", "", "", "",
                        "", "", "", "", "ng", "",
                        "", "0", "1", "2", "3", "4",
                        "5", "6", "7", "8", "9", "",
                        "",
                    ]
    private static let tablaPlano30: [String] = [
                        "k", "kh", "", "kh", "", "gh",
                        "ng", "ch", "ch", "s", "", "jh",
                        "ny", "ny", "tt", "tth", "dd", "ddh",
                        "nn", "d", "t", "th", "th", "dh",
                        "n", "b", "p", "ph", "f", "ph",
                        "f", "bh", "m", "y", "l", "",
                        "l", "", "w", "sh", "ss", "s",
                        "h", "ll", "o", "h", "", "a",
                        "a", "aa", "am", "i", "ii", "ue",
                        "uee", "u", "uu", "", "", "a",
                        "l", "ny", "", "", "e", "ei",
                        "o", "ay", "ai", "", "k", "",
                        "", "", "", "", "ng", "",
                        "", "0", "1", "2", "3", "4",
                        "5", "6", "7", "8", "9", "",
                        "", "hn", "hm",
                    ]
    private static let tablaPlano31: [String] = [
                        "a", "b", "k", "d", "e", "v",
                        "z", "h", "th", "i", "k", "l",
                        "m", "n", "sh", "o", "p", "sh",
                        "k", "r", "s", "t", "u", "ks",
                        "ph", "kh", "f", "rs", "ch", "ii",
                        "uu", "ss", "1", "5", "10", "50",
                        "", "", "", "", "", "",
                        "", "", "", "y", "ts", "ts",
                    ]
    private static let tablaPlano32: [String] = [
                        "a", "b", "g", "kh", "d", "h",
                        "w", "z", "h", "t", "y", "k",
                        "sh", "l", "m", "dh", "n", "z",
                        "s", "a", "p", "s", "q", "r",
                        "th", "gh", "t", "i", "u", "ss",
                        "", " ",
                    ]
    private static let tablaPlano33: [String] = [
                        "a", "b", "g", "d", "h", "w",
                        "z", "h", "t", "y", "k", "l",
                        "m", "n", "s", "a", "p", "s",
                        "q", "r", "sh", "t", "1", "10",
                        "20", "100", "2", "3", "", "",
                        "", " ",
                    ]
    private static let tablaPlano34: [String] = [
                        " ", "a", ",", "b", "'", "k",
                        ";", "l", "", "c", "i", "f",
                        "", "m", "s", "p", "", "e",
                        ":", "h", "", "o", "!", "r",
                        "", "d", "j", "g", "", "n",
                        "t", "q", "", "", "(", "",
                        "-", "u", "?", "v", "", "",
                        "", "", "", "x", "", "",
                        "", "", ".", "", "/", "z",
                        "", "", "", "", "w", "",
                        "", "y", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "",
                    ]
    private static let tablaPlano35: [String] = [
                        " ", " ", " ", " ", " ", "wo",
                        "a", "i", "u", "e", "o", "ya",
                        "yu", "yo", "tu", "", "a", "i",
                        "u", "e", "o", "ka", "ki", "ku",
                        "ke", "ko", "sa", "si", "su", "se",
                        "so", "ta", "ti", "tu", "te", "to",
                        "na", "ni", "nu", "ne", "no", "ha",
                        "hi", "hu", "he", "ho", "ma", "mi",
                        "mu", "me", "mo", "ya", "yu", "yo",
                        "ra", "ri", "ru", "re", "ro", "wa",
                        "n", "", "",
                    ]
    private static let tablaPlano36: [String] = [
                        " ", "k", "kk", "ks", "n", "nj",
                        "nh", "t", "tt", "r", "rk", "rm",
                        "rb", "rs", "rt", "rp", "rh", "m",
                        "p", "pp", "ps", "s", "ss", "ng",
                        "j", "jj", "ch", "kh", "th", "ph",
                        "h", "", "", "", "a", "ae",
                        "ya", "yae", "eo", "e", "", "",
                        "yeo", "ye", "o", "wa", "wae", "oe",
                        "", "", "yo", "u", "weo", "we",
                        "wi", "yu", "", "", "eu", "yi",
                        "i",
                    ]
    private static let tablaPlano37: [String] = [
                        "a", "b", "g", "d", "e", "z",
                        "e", "e", "i", "k", "l", "m",
                        "n", "x", "o", "p", "p", "e",
                        "p", "p", "p", "p", "p", "p",
                        "p", "", "a", "b", "g", "d",
                        "e", "z", "e", "e", "i", "k",
                        "l", "m", "n", "x", "o", "p",
                        "r", "s", "s", "t", "y", "ph",
                        "kh", "ps", "o", "d", "e", "e",
                        "k", "ph", "r", "p", "a", "b",
                        "g", "d", "e", "z", "e", "e",
                        "i", "k", "l", "m", "n", "x",
                        "o", "p", "p", "e", "p", "p",
                        "p", "p", "p", "p", "p", "",
                        "a", "b", "g", "d", "e", "z",
                        "e", "e", "i", "k", "l", "m",
                        "n", "x", "o", "p", "r", "s",
                        "s", "t", "y", "ph", "kh", "ps",
                        "o", "d", "e", "e", "k", "ph",
                        "r", "p", "a", "b", "g", "d",
                        "e", "z", "e", "e", "i", "k",
                        "l", "m", "n", "x", "o", "p",
                        "p", "e", "p", "p", "p", "p",
                        "p", "p", "p", "", "a", "b",
                        "g", "d", "e", "z", "e", "e",
                        "i", "k", "l", "m", "n", "x",
                        "o", "p", "r", "s", "s", "t",
                        "y", "ph", "kh", "ps", "o", "d",
                        "e", "e", "k", "ph", "r", "p",
                        "a", "b", "g", "d", "e", "z",
                        "e", "e", "i", "k", "l", "m",
                        "n", "x", "o", "p", "p", "e",
                        "p", "p", "p", "p", "p", "p",
                        "p", "", "a", "b", "g", "d",
                        "e", "z", "e", "e", "i", "k",
                        "l", "m", "n", "x", "o", "p",
                        "r", "s", "s", "t", "y", "ph",
                        "kh", "ps", "o", "d", "e", "e",
                        "k", "ph", "r", "p", "a", "b",
                        "g", "d", "e", "z", "e", "e",
                        "i", "k", "l", "m", "n", "x",
                        "o", "p", "p", "e", "p", "p",
                        "p", "p", "p", "p", "p", "",
                        "a", "b", "g", "d", "e", "z",
                        "e", "e", "i", "k", "l", "m",
                        "n", "x", "o", "p", "r", "s",
                        "s", "t", "y", "ph", "kh", "ps",
                        "o", "d", "e", "e", "k", "ph",
                        "r", "p", "g", "g",
                    ]
    private static let tablaPlano38: [String] = [
                        "h", "sh", "n", "r", "b", "lh",
                        "k", "a", "v", "m", "f", "dh",
                        "th", "l", "g", "gn", "s", "d",
                        "z", "t", "y", "p", "j", "ch",
                        "tt", "hh", "kh", "th", "z", "sh",
                        "s", "dh", "t", "z", "a", "gh",
                        "q", "w", "a", "aa", "i", "ee",
                        "u", "oo", "e", "ey", "o", "oa",
                        "", "n",
                    ]
    private static let tablaPlano39: [String] = [
                        "a", "b", "g", "d", "h", "w",
                        "z", "h", "t", "y", "k", "l",
                        "m", "n", "s", "a", "f", "ts",
                        "q", "r", "sh", "t", "", "",
                        "", "", "", "", "e", "e",
                        "aa", "aa", "aa", "a", "a", "a",
                        "a", "a", "u", "u", "i", "i",
                        "i", "o", "", "", "", "",
                        " ", " ", " ", " ", " ", " ",
                        " ", " ", " ", " ", " ", " ",
                        " ", " ", " ", "",
                    ]
    private static let tablaPlano40: [String] = [
                        "a", "b", "g", "d", "h", "w",
                        "z", "h", "t", "ks", "k", "l",
                        "m", "n", "s", "a", "p", "sz",
                        "q", "r", "sh", "t", "d", "k",
                        "a", "", "", "", "", "",
                        " ", "",
                    ]
    private static let tablaPlano41: [String] = [
                        "ha", "hu", "hi", "haa", "hee", "he",
                        "ho", "hoa", "la", "lu", "li", "laa",
                        "lee", "le", "lo", "lwa", "hha", "hhu",
                        "hhi", "hhaa", "hhee", "hhe", "hho", "hhwa",
                        "ma", "mu", "mi", "maa", "mee", "me",
                        "mo", "mwa", "sza", "szu", "szi", "szaa",
                        "szee", "sze", "szo", "szwa", "ra", "ru",
                        "ri", "raa", "ree", "re", "ro", "rwa",
                        "sa", "su", "si", "saa", "see", "se",
                        "so", "swa", "sha", "shu", "shi", "shaa",
                        "shee", "she", "sho", "shwa", "qa", "qu",
                        "qi", "qaa", "qee", "qe", "qo", "qoa",
                        "qwa", "", "qwi", "qwaa", "qwee", "qwe",
                        "", "", "qha", "qhu", "qhi", "qhaa",
                        "qhee", "qhe", "qho", "", "qhwa", "",
                        "qhwi", "qhwaa", "qhwee", "qhwe", "", "",
                        "ba", "bu", "bi", "baa", "bee", "be",
                        "bo", "bwa", "va", "vu", "vi", "vaa",
                        "vee", "ve", "vo", "vwa", "ta", "tu",
                        "ti", "taa", "tee", "te", "to", "twa",
                        "ca", "cu", "ci", "caa", "cee", "ce",
                        "co", "cwa", "xa", "xu", "xi", "xaa",
                        "xee", "xe", "xo", "xoa", "xwa", "",
                        "xwi", "xwaa", "xwee", "xwe", "", "",
                        "na", "nu", "ni", "naa", "nee", "ne",
                        "no", "nwa", "nya", "nyu", "nyi", "nyaa",
                        "nyee", "nye", "nyo", "nywa", "a", "u",
                        "i", "aa", "ee", "e", "o", "wa",
                        "ka", "ku", "ki", "kaa", "kee", "ke",
                        "ko", "koa", "kwa", "", "kwi", "kwaa",
                        "kwee", "kwe", "", "", "kxa", "kxu",
                        "kxi", "kxaa", "kxee", "kxe", "kxo", "",
                        "kxwa", "", "kxwi", "kxwaa", "kxwee", "kxwe",
                        "", "", "wa", "wu", "wi", "waa",
                        "wee", "we", "wo", "woa", "a", "u",
                        "i", "aa", "ee", "e", "o", "",
                        "za", "zu", "zi", "zaa", "zee", "ze",
                        "zo", "zwa", "zha", "zhu", "zhi", "zhaa",
                        "zhee", "zhe", "zho", "zhwa", "ya", "yu",
                        "yi", "yaa", "yee", "ye", "yo", "yoa",
                        "da", "du", "di", "daa", "dee", "de",
                        "do", "dwa", "dda", "ddu", "ddi", "ddaa",
                        "ddee", "dde", "ddo", "ddwa", "ja", "ju",
                        "ji", "jaa", "jee", "je", "jo", "jwa",
                        "ga", "gu", "gi", "gaa", "gee", "ge",
                        "go", "goa", "gwa", "", "gwi", "gwaa",
                        "gwee", "gwe", "", "", "gga", "ggu",
                        "ggi", "ggaa", "ggee", "gge", "ggo", "ggwaa",
                        "tha", "thu", "thi", "thaa", "thee", "the",
                        "tho", "thwa", "cha", "chu", "chi", "chaa",
                        "chee", "che", "cho", "chwa", "pha", "phu",
                        "phi", "phaa", "phee", "phe", "pho", "phwa",
                        "tsa", "tsu", "tsi", "tsaa", "tsee", "tse",
                        "tso", "tswa", "tza", "tzu", "tzi", "tzaa",
                        "tzee", "tze", "tzo", "tzoa", "fa", "fu",
                        "fi", "faa", "fee", "fe", "fo", "fwa",
                        "pa", "pu", "pi", "paa", "pee", "pe",
                        "po", "pwa", "rya", "mya", "fya", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano42: [String] = [
                        "n", "n", "ng", "h", "a", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "e", "e", "e", "ai", "o",
                        "o", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "nnn",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "rr", "l", "ll", "lll", "v",
                        "sh", "ss", "s", "h", "oe", "ooe",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "e", "e", "e",
                        "ai", "o", "o", "o", "au", "",
                        "e", "aw", "om", "", "", "",
                        "", "e", "ue", "uue", "q", "khh",
                        "ghh", "z", "dddh", "rh", "f", "yy",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "a", "oe", "ooe", "aw", "ue", "uue",
                        "dd", "zh", "y", "gg", "jj", "",
                        "ddd", "bb",
                    ]
    private static let tablaPlano43: [String] = [
                        "", "n", "ng", "h", "", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "", "", "e", "ai", "",
                        "", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "", "l", "", "", "",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "", "", "e",
                        "ai", "", "", "o", "au", "",
                        "t", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "rr", "rh", "", "yy",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "one", "two", "three", "four",
                        "", "", "om", "", "ng", "",
                        "", "",
                    ]
    private static let tablaPlano44: [String] = [
                        "", "n", "ng", "h", "", "a",
                        "aa", "i", "ii", "u", "uu", "",
                        "", "", "", "e", "ai", "",
                        "", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "", "l", "ll", "", "v",
                        "sh", "", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "", "", "", "", "e",
                        "ai", "", "", "o", "au", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "khh",
                        "ghh", "z", "dddh", "", "f", "",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "a", "oe", "ooe", "aw", "ue", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano45: [String] = [
                        "", "n", "ng", "h", "", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "e", "", "e", "ai", "o",
                        "", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "", "l", "ll", "", "v",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "e", "", "e",
                        "ai", "o", "", "o", "au", "",
                        "", "", "om", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "", "", "",
                        "", "zh", "y", "gg", "jj", "",
                        "ddd", "bb",
                    ]
    private static let tablaPlano46: [String] = [
                        "", "n", "ng", "h", "", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "", "", "e", "ai", "",
                        "", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "", "l", "ll", "", "v",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "", "", "e",
                        "ai", "", "", "o", "au", "",
                        "", "", "", "", "", "",
                        "", "e", "ue", "uue", "", "",
                        "", "", "dddh", "rh", "", "yy",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "w",
                        "a", "oe", "ooe", "aw", "ue", "uue",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano47: [String] = [
                        "", "", "ng", "h", "", "a",
                        "aa", "i", "ii", "u", "uu", "",
                        "", "", "e", "ee", "ai", "",
                        "o", "oo", "au", "k", "", "",
                        "", "ng", "c", "", "j", "",
                        "ny", "tt", "", "", "", "nn",
                        "t", "", "", "", "n", "nnn",
                        "p", "", "", "", "m", "y",
                        "r", "rr", "l", "ll", "lll", "v",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "", "", "", "e", "ee",
                        "ai", "", "o", "oo", "au", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano48: [String] = [
                        "n", "n", "ng", "h", "a", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "", "e", "e", "ai", "",
                        "o", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "rr", "l", "ll", "lll", "v",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "", "e", "e",
                        "ai", "", "o", "o", "au", "",
                        "", "", "", "", "", "",
                        "", "e", "ue", "", "q", "khh",
                        "ghh", "", "", "rh", "", "",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "", "", "uue",
                        "dd", "zh", "y", "gg", "jj", "",
                        "ddd", "bb",
                    ]
    private static let tablaPlano49: [String] = [
                        "n", "n", "ng", "h", "a", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "", "e", "e", "ai", "",
                        "o", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "rr", "l", "ll", "", "v",
                        "sh", "ss", "s", "h", "", "",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "", "e", "e",
                        "ai", "", "o", "o", "au", "",
                        "", "", "", "", "", "",
                        "", "e", "ue", "", "", "",
                        "", "", "", "rh", "f", "",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "a", "oe", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano50: [String] = [
                        "n", "n", "ng", "h", "a", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "li", "", "e", "e", "ai", "",
                        "o", "o", "au", "k", "kh", "g",
                        "gh", "ng", "c", "ch", "j", "jh",
                        "ny", "tt", "tth", "dd", "ddh", "nn",
                        "t", "th", "d", "dh", "n", "nnn",
                        "p", "ph", "b", "bh", "m", "y",
                        "r", "rr", "l", "ll", "lll", "v",
                        "sh", "ss", "s", "h", "oe", "ooe",
                        "", "", "aa", "i", "ii", "u",
                        "uu", "ri", "ri", "", "e", "e",
                        "ai", "", "o", "o", "au", "",
                        "e", "aw", "", "", "", "",
                        "", "e", "ue", "uue", "q", "khh",
                        "ghh", "z", "dddh", "rh", "f", "yy",
                        "ri", "li", "li", "li", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "a", "oe", "ooe", "aw", "ue", "uue",
                        "dd", "zh", "y", "gg", "jj", "",
                        "ddd", "bb",
                    ]
    private static let tablaPlano51: [String] = [
                        "", "n", "ng", "h", "", "a",
                        "aa", "ae", "aae", "i", "ii", "u",
                        "uu", "ri", "rii", "li", "lii", "e",
                        "ee", "ai", "o", "oo", "au", "",
                        "", "", "k", "kh", "g", "gh",
                        "ng", "ngg", "c", "ch", "j", "jh",
                        "ny", "ny", "nj", "tt", "tth", "dd",
                        "ddh", "nn", "nndd", "t", "th", "d",
                        "dh", "n", "", "nd", "p", "ph",
                        "b", "bh", "m", "mb", "y", "r",
                        "", "l", "", "", "v", "sh",
                        "ss", "s", "h", "ll", "f", "",
                        "", "", "", "", "", "",
                        "", "aa", "ae", "aae", "i", "ii",
                        "u", "", "uu", "", "ri", "e",
                        "ee", "ai", "o", "oo", "au", "au",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "rii", "au", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano52: [String] = [
                        "k", "kh", "g", "gh", "ng", "c",
                        "ch", "j", "jh", "ny", "nny", "tt",
                        "tth", "dd", "ddh", "nn", "t", "th",
                        "d", "dh", "n", "p", "ph", "b",
                        "bh", "m", "y", "r", "l", "w",
                        "s", "h", "ll", "a", "a", "i",
                        "ii", "u", "uu", "e", "e", "o",
                        "au", "aa", "aa", "i", "ii", "u",
                        "uu", "e", "ai", "ii", "o", "e",
                        "ng", "", "h", "", "", "y",
                        "r", "w", "h", "", "0", "1",
                        "2", "3", "4", "5", "6", "7",
                        "8", "9", "", "", "", "",
                        "", "", "sh", "ss", "r", "rr",
                        "l", "ll", "r", "rr", "l", "ll",
                        "ng", "jh", "bb", "bbe", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "k", "kh", "g",
                        "c", "z", "ny", "d", "n", "ph",
                        "f", "b", "th", "h", "", "aa",
                        "e", "e", "y", "", "", "",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "",
                    ]
    private static let tablaPlano53: [String] = [
                        "k", "kh", "k", "kh", "ng", "c",
                        "ch", "c", "ch", "ny", "d", "tth",
                        "d", "tth", "nn", "t", "th", "t",
                        "th", "n", "b", "ph", "p", "ph",
                        "m", "y", "r", "l", "v", "sh",
                        "ss", "s", "h", "l", "q", "aq",
                        "aa", "i", "ii", "u", "uk", "uu",
                        "uuv", "ry", "ryy", "ly", "lyy", "e",
                        "ai", "oo", "oo", "au", "aq", "aa",
                        "aa", "i", "ii", "y", "yy", "u",
                        "uu", "ua", "oe", "y", "ie", "e",
                        "ae", "ai", "oo", "au", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano54: [String] = [
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "k", "kh",
                        "g", "gh", "ng", "c", "ch", "j",
                        "", "ny", "tt", "tth", "dd", "ddh",
                        "nn", "t", "th", "d", "dh", "n",
                        "p", "ph", "b", "bh", "m", "ts",
                        "tsh", "dz", "dzh", "w", "zh", "z",
                        "a", "y", "r", "l", "sh", "ss",
                        "s", "h", "a", "kss", "r", "kk",
                        "rr", "", "", "", "", "aa",
                        "i", "ii", "u", "uu", "r", "rr",
                        "l", "ll", "e", "ee", "o", "oo",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "k", "kh", "g", "gh", "ng", "c",
                        "ch", "j", "", "ny", "tt", "tth",
                        "dd", "ddh", "nn", "t", "th", "d",
                        "dh", "n", "p", "ph", "b", "bh",
                        "m", "ts", "tsh", "dz", "dzh", "w",
                        "zh", "z", "a", "y", "r", "l",
                        "sh", "ss", "s", "h", "a", "kss",
                        "w", "y", "r", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "",
                    ]
    private static let tablaPlano55: [String] = [
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "0", "1",
                        "2", "3", "4", "5", "6", "7",
                        "8", "9", "", "", "", "",
                        "", "", "a", "e", "i", "o",
                        "u", "oe", "ue", "ee", "n", "ang",
                        "b", "p", "q", "g", "m", "l",
                        "s", "sh", "t", "d", "ch", "j",
                        "y", "r", "w", "f", "k", "kh",
                        "ts", "z", "ha", "zr", "lh", "zhi",
                        "chi", "", "e", "i", "o", "u",
                        "oe", "ue", "ang", "b", "p", "q",
                        "g", "m", "t", "d", "ch", "j",
                        "ts", "y", "w", "k", "ga", "ha",
                        "ji", "ni", "dz", "e", "i", "iy",
                        "ue", "u", "ang", "k", "g", "h",
                        "p", "sh", "t", "d", "j", "f",
                        "ga", "ha", "ts", "z", "ra", "ch",
                        "zh", "i", "k", "r", "f", "zh",
                        "", "", "", "", "", "",
                        "", "", "ng", "h", "damaru", "ubadam",
                        "", "balud", "", "a", "i", "k",
                        "ng", "c", "tt", "tth", "dd", "nn",
                        "t", "d", "p", "ph", "ss", "zh",
                        "z", "ah", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "dagalg", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano56: [String] = [
                        "", "a", "a", "i", "i", "u",
                        "u", "e", "e", "o", "o", "ka",
                        "ga", "ki", "gi", "ku", "gu", "ke",
                        "ge", "ko", "go", "sa", "za", "shi",
                        "ji", "su", "zu", "se", "ze", "so",
                        "zo", "ta", "da", "chi", "ji", "",
                        "tsu", "zu", "te", "de", "to", "do",
                        "na", "ni", "nu", "ne", "no", "ha",
                        "ba", "pa", "hi", "bi", "pi", "fu",
                        "bu", "pu", "he", "be", "pe", "ho",
                        "bo", "po", "ma", "mi", "mu", "me",
                        "mo", "ya", "ya", "yu", "yu", "yo",
                        "yo", "ra", "ri", "ru", "re", "ro",
                        "wa", "wa", "wi", "we", "wo", "n",
                        "vu", "ka", "ke", "", "", "",
                        "", "", "", "", "", "yori",
                    ]
    private static let tablaPlano57: [String] = [
                        "", "a", "a", "i", "i", "u",
                        "u", "e", "e", "o", "o", "ka",
                        "ga", "ki", "gi", "ku", "gu", "ke",
                        "ge", "ko", "go", "sa", "za", "shi",
                        "ji", "su", "zu", "se", "ze", "so",
                        "zo", "ta", "da", "chi", "ji", "",
                        "tsu", "zu", "te", "de", "to", "do",
                        "na", "ni", "nu", "ne", "no", "ha",
                        "ba", "pa", "hi", "bi", "pi", "fu",
                        "bu", "pu", "he", "be", "pe", "ho",
                        "bo", "po", "ma", "mi", "mu", "me",
                        "mo", "ya", "ya", "yu", "yu", "yo",
                        "yo", "ra", "ri", "ru", "re", "ro",
                        "wa", "wa", "wi", "we", "wo", "n",
                        "vu", "ka", "ke", "va", "vi", "ve",
                        "vo", "", "", "", "", "koto",
                    ]
    private static let tablaPlano58: [String] = [
                        "g", "kk", "n", "d", "tt", "r",
                        "m", "b", "pp", "s", "ss", "",
                        "j", "jj", "ch", "k", "t", "p",
                        "h"]
    private static let tablaPlano59: [String] = [
                        "a", "ae", "ya", "yae", "eo",
                        "e", "yeo", "ye", "o", "wa",
                        "wae", "oe", "yo", "u", "wo",
                        "we", "wi", "yu", "eu", "ui",
                        "i"]
    private static let tablaPlano60: [String] = [
                        "", "k", "k", "k", "n", "n",
                        "n", "t", "l", "k", "m", "l",
                        "l", "l", "p", "l", "m", "p",
                        "p", "t", "t", "ng", "t", "t",
                        "k", "t", "p", "h"]
    private static let tablaPlano61: [String] = [
                        "g", "kk", "n", "d", "tt", "r",
                        "m", "b", "pp", "s", "ss", "ng",
                        "j", "jj", "ch", "k", "t", "p",
                        "h", "ng", "nn", "nd", "nb", "dg",
                        "rn", "rr", "rh", "r", "mb", "m",
                        "bg", "bn", "bd", "bs", "bsg", "bsd",
                        "bsb", "bss", "bsj", "bj", "bch", "bt",
                        "bp", "f", "ff", "sg", "sn", "sd",
                        "sr", "sm", "sb", "sbg", "sss", "sng",
                        "sj", "sch", "sk", "st", "sp", "sh",
                        "s", "ss", "s", "ss", "z", "ngg",
                        "ngd", "ngm", "ngb", "ngs", "ngz", "ng",
                        "ngj", "ngch", "ngt", "ngp", "ng", "jng",
                        "j", "jj", "j", "jj", "chk", "chh",
                        "ch", "ch", "pb", "f", "hh", "h",
                        "gd", "ns", "nj", "nh", "dr", "",
                        "", "a", "ae", "ya", "yae", "eo",
                        "e", "yeo", "ye", "o", "wa", "wae",
                        "oe", "yo", "u", "wo", "we", "wi",
                        "yu", "eu", "ui", "i", "ao", "au",
                        "yao", "yayo", "eoo", "eou", "eoeu", "yeoo",
                        "yeou", "oeo", "oe", "oye", "oo", "ou",
                        "yoya", "yoyae", "yoyeo", "yoo", "yoi", "ua",
                        "uae", "ueoeu", "uye", "uu", "yua", "yueo",
                        "yue", "yuyeo", "yuye", "yuu", "yui", "euu",
                        "eueu", "uiu", "ia", "iya", "io", "iu",
                        "ieu", "ia", "a", "aeo", "au", "ai",
                        "aa", "aeu", "yau", "yeoya", "oya", "oyae",
                        "g", "kk", "gs", "n", "nj", "nh",
                        "d", "r", "rg", "rm", "rb", "rs",
                        "rt", "rp", "rh", "m", "b", "bs",
                        "s", "ss", "ng", "j", "ch", "k",
                        "t", "p", "h", "gr", "gsg", "ng",
                        "nd", "ns", "nz", "nt", "dg", "dr",
                        "rgs", "rn", "rd", "rdh", "rr", "rmg",
                        "rms", "rbs", "rbh", "rf", "rss", "rz",
                        "rk", "rh", "mg", "mr", "mb", "ms",
                        "mss", "mz", "mch", "mh", "m", "br",
                        "bp", "bh", "f", "sg", "sd", "sr",
                        "sb", "z", "ngg", "ngkk", "ng", "ngk",
                        "ng", "ngs", "ngz", "pb", "f", "hn",
                        "hr", "hm", "hb", "h", "gn", "gb",
                        "gch", "gk", "gh", "nn",
                    ]
    private static let tablaPlano62: [String] = [
                        "", "g", "kk", "gs", "n", "nj",
                        "nh", "d", "tt", "r", "rg", "rm",
                        "rb", "rs", "rt", "rp", "rh", "m",
                        "b", "pp", "bs", "s", "ss", "ng",
                        "j", "jj", "ch", "k", "t", "p",
                        "h", "a", "ae", "ya", "yae", "eo",
                        "e", "yeo", "ye", "o", "wa", "wae",
                        "oe", "yo", "u", "wo", "we", "wi",
                        "yu", "eu", "ui", "i", "", "nn",
                        "nd", "ns", "nz", "rgs", "rd", "rbs",
                        "rz", "rh", "mb", "ms", "mz", "m",
                        "bg", "bd", "bsg", "bsd", "bj", "bt",
                        "f", "ff", "sg", "sn", "sd", "sb",
                        "sj", "z", "ng", "ng", "ngs", "ngz",
                        "f", "hh", "h", "yoya", "yoyae", "yoi",
                        "yuyeo", "yuye", "yui", "a", "ae", "",
                    ]
    private static let tablaPlano63: [String] = [
                        "", "", "", "", "", "b",
                        "p", "m", "f", "d", "t", "n",
                        "l", "g", "k", "h", "j", "q",
                        "x", "zh", "ch", "sh", "r", "z",
                        "c", "s", "a", "o", "e", "e",
                        "ai", "ei", "ao", "ou", "an", "en",
                        "ang", "eng", "er", "i", "u", "yu",
                        "v", "ng", "gn", "ih", "o", "nn",
                    ]
    private static let tablaPlano64: [String] = [
                        "bu", "zi", "ji", "gu", "ee", "enn",
                        "oo", "onn", "ir", "ann", "inn", "unn",
                        "im", "ngg", "ainn", "aunn", "am", "om",
                        "ong", "innn", "p", "t", "k", "h",
                        "gh", "lh", "zy", "g", "gw", "kw",
                        "oe", "ah",
                    ]
    private static let tablaPlano65: [String] = [
                        "a", "i", "u", "ka", "ga", "nga",
                        "ta", "da", "na", "pa", "ba", "ma",
                        "ya", "ra", "la", "wa", "sa", "ha",
                        "i", "u", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "ra", "a", "i", "u", "ka",
                        "ga", "nga", "ta", "da", "na", "pa",
                        "ba", "ma", "ya", "ra", "la", "wa",
                        "sa", "ha", "i", "u", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "a", "i",
                        "u", "ka", "ga", "nga", "ta", "da",
                        "na", "pa", "ba", "ma", "ya", "ra",
                        "la", "wa", "sa", "ha", "i", "u",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "a", "i", "u", "ka", "ga", "nga",
                        "ta", "da", "na", "pa", "ba", "ma",
                        "ya", "", "la", "wa", "sa", "",
                        "i", "u", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano66: [String] = [
                        "oy", "ay", "aay", "way", "poy", "pay",
                        "pwoy", "tay", "kay", "kway", "may", "noy",
                        "nay", "lay", "soy", "say", "shoy", "shay",
                        "shwoy", "yoy", "yay", "ray", "nwi", "nwi",
                        "nwii", "nwii", "nwo", "nwo", "nwoo", "nwoo",
                        "rwee", "rwi", "rwii", "rwo", "rwoo", "rwa",
                        "p", "t", "k", "c", "m", "n",
                        "s", "sh", "w", "w", "", "",
                        "rwe", "loo", "laa", "thwe", "thwa", "tthwe",
                        "tthoo", "tthaa", "tlhwe", "tlhoo", "shwe", "shoo",
                        "hoo", "gwu", "gee", "gaa", "gwa", "juu",
                        "jwa", "l", "r", "s", "", "",
                        "", "", "", "", "", "",
                        "", "",
                    ]
    private static let tablaPlano67: [String] = [
                        "a", "ka", "u", "ku", "ee", "ree",
                        "tae", "o", "nyi", "i", "la", "pa",
                        "rii", "riee", "leeee", "meeee", "taa", "ndaa",
                        "njaem", "m", "suu", "mu", "shii", "si",
                        "sheux", "seux", "kyee", "ket", "nuae", "nu",
                        "njuae", "yoq", "shu", "yuq", "ya", "nsha",
                        "keux", "peux", "njee", "ntee", "pue", "wue",
                        "pee", "fee", "ru", "lu", "mi", "ni",
                        "reux", "rae", "ken", "ngkwaen", "ngga", "nga",
                        "sho", "puae", "fu", "fom", "wa", "na",
                        "li", "pi", "loq", "ko", "mben", "ren",
                        "men", "ma", "ti", "ki", "mo", "mbaa",
                        "tet", "kpa", "ten", "ntuu", "samba", "faamae",
                        "kovuu", "koghom", "", "", "njaemli", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano68: [String] = [
                        "", "ng", "r", "h", "a", "i",
                        "i", "ii", "u", "ri", "li", "li",
                        "e", "ai", "o", "k", "k", "k",
                        "g", "g", "ng", "c", "c", "j",
                        "ny", "j", "ny", "tt", "tt", "dd",
                        "dd", "nn", "t", "t", "d", "d",
                        "n", "p", "p", "b", "b", "m",
                        "y", "r", "r", "l", "w", "s",
                        "s", "s", "h", "", "aa", "o",
                        "i", "ii", "u", "uu", "e", "ai",
                        "e", "ri", "y", "r", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano69: [String] = [
                        "", "", "ng", "r", "h", "a",
                        "aa", "i", "ii", "u", "uu", "ri",
                        "rii", "li", "lii", "e", "ai", "o",
                        "au", "k", "kh", "g", "gh", "ng",
                        "c", "ch", "j", "jh", "ny", "tt",
                        "tth", "dd", "ddh", "nn", "t", "th",
                        "d", "dh", "n", "p", "ph", "b",
                        "bh", "m", "y", "r", "l", "w",
                        "s", "ss", "s", "h", "", "aa",
                        "i", "ii", "u", "uu", "ri", "rii",
                        "li", "lii", "e", "ai", "o", "au",
                        "e", "ee", "", "f", "kh", "tz",
                        "f", "v", "z", "sy", "jny", "",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "", "", "", "", "", "",
                        "", "dong", "deng", "dung", "dang", "dang",
                        "ding", "daeng", "deung", "daing", "dang", "",
                        "", "", "", "", "", "",
                        "", "", "pung", "pang", "plak", "plak",
                        "ping", "pung", "plak", "pluk", "ping", "",
                        "", "",
                    ]
    private static let tablaPlano70: [String] = [
                        "a", "k", "kh", "g", "gh", "ng",
                        "c", "ch", "j", "jh", "y", "t",
                        "th", "d", "dh", "n", "p", "ph",
                        "b", "bh", "m", "y", "r", "l",
                        "w", "sh", "ss", "s", "h", "gy",
                        "tr", "", "a", "i", "u", "ee",
                        "ai", "oo", "au", "e", "o", "y",
                        "r", "w", "", "", "", "",
                        "k", "ng", "ng", "t", "n", "p",
                        "m", "r", "l", "", "", "i",
                        "", "", "", "", "", "",
                        "", "", "", "", "0", "1",
                        "2", "3", "4", "5", "6", "7",
                        "8", "9",
                    ]
    private static let tablaPlano71: [String] = [
                        "k", "x", "ng", "ts", "s", "y",
                        "t", "th", "l", "p", "ph", "m",
                        "f", "v", "h", "q", "kh", "tsh",
                        "n", "a", "i", "ee", "eh", "u",
                        "oo", "o", "ue", "e", "aue", "ai",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "q", "q", "k", "x", "ng", "k",
                        "x", "ng", "ts", "s", "y", "ts",
                        "s", "y", "t", "th", "n", "t",
                        "th", "n", "p", "ph", "m", "p",
                        "ph", "m", "f", "v", "l", "f",
                        "v", "l", "h", "d", "b", "h",
                        "d", "b", "kv", "xv", "kv", "xv",
                        "su", "su", "", "", "", "",
                        "", "aa", "ii", "u", "uu", "e",
                        "ae", "o", "oa", "ue", "ay", "aay",
                        "uy", "oy", "oay", "uey", "iy", "v",
                        "ng", "n", "m", "k", "d", "b",
                        "", "", "", "", "", "",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "1", "", "", "", "lae", "laev",
                    ]
    private static let tablaPlano72: [String] = [
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "la", "at",
                        "ag", "ang", "al", "laa", "aak", "aaj",
                        "aam", "aaw", "li", "is", "ih", "iny",
                        "ir", "lu", "uc", "ud", "unn", "uy",
                        "le", "ep", "edd", "en", "err", "lo",
                        "ott", "ob", "ov", "oh", "", "",
                        "", "", "", "h", "", "",
                    ]
    private static let tablaPlano73: [String] = [
                        "ng", "r", "h", "a", "i", "u",
                        "ae", "o", "e", "eu", "k", "q",
                        "g", "ng", "c", "j", "z", "ny",
                        "t", "d", "n", "p", "f", "v",
                        "b", "m", "y", "r", "l", "w",
                        "s", "x", "h", "y", "r", "l",
                        "i", "u", "ae", "o", "e", "eu",
                        "", "", "m", "w", "kh", "sy",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "reu",
                        "leu", "bh", "k", "m",
                    ]
    private static let tablaPlano74: [String] = [
                        "a", "a", "h", "h", "h", "b",
                        "b", "p", "p", "n", "n", "w",
                        "w", "w", "g", "g", "j", "d",
                        "r", "r", "m", "m", "t", "t",
                        "s", "s", "s", "y", "y", "ng",
                        "l", "l", "ny", "c", "nd", "mb",
                        "i", "u", "", "e", "e", "ee",
                        "i", "i", "o", "o", "u", "u",
                        "ng", "h", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "",
                    ]
    private static let tablaPlano75: [String] = [
                        "k", "kl", "kh", "g", "gl", "ng",
                        "c", "ch", "j", "ny", "t", "th",
                        "d", "n", "p", "pl", "ph", "f",
                        "fl", "b", "bl", "m", "ml", "ts",
                        "tsh", "dz", "y", "r", "l", "h",
                        "hl", "v", "s", "sh", "w", "a",
                        "y", "r", "aa", "i", "o", "oo",
                        "u", "uu", "e", "k", "m", "l",
                        "n", "p", "r", "t", "ng", "ng",
                        "", "", "", "", "", "",
                        "", "", "", "", "0", "1",
                        "2", "3", "4", "5", "6", "7",
                        "8", "9", "", "", "", "tt",
                        "tth", "dd",
                    ]
    private static let tablaPlano76: [String] = [
                        "k", "kh", "kx", "k", "kx", "kh",
                        "ng", "c", "ch", "c", "s", "ch",
                        "ny", "t", "th", "d", "th", "n",
                        "t", "th", "t", "th", "n", "b",
                        "p", "ph", "f", "p", "f", "ph",
                        "m", "y", "y", "r", "rue", "l",
                        "lue", "w", "sh", "ss", "s", "h",
                        "ll", "a", "h", "i", "ii", "u",
                        "uu", "ee", "oo", "lae", "s", "r",
                        "l", "l", "ng", "ng", "p", "th",
                        "m", "b", "s", "", "", "a",
                        "a", "aa", "aa", "i", "ii", "ue",
                        "uue", "u", "uu", "o", "oa", "oy",
                        "e", "ae", "oo", "ai", "ai", "oa",
                        "ng", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "", "0", "1",
                        "2", "3", "4", "5", "6", "7",
                        "8", "9", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano77: [String] = [
                        "a", "i", "u", "e", "ai", "o",
                        "k", "kh", "g", "gh", "ng", "ng",
                        "ch", "chh", "j", "jh", "nh", "nh",
                        "nj", "t", "th", "d", "dh", "n",
                        "n", "dd", "p", "pp", "ph", "b",
                        "bh", "m", "m", "bb", "y", "r",
                        "l", "v", "ss", "s", "h", "aa",
                        "i", "ii", "ei", "u", "oe", "o",
                        "ai", "au", "ue", "y", "r", "l",
                        "w", "", "", "", "", "",
                        "", "", "", "", "k", "g",
                        "ng", "ng", "ch", "t", "n", "p",
                        "y", "r", "l", "ss", "m", "h",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano78: [String] = [
                        "k", "k", "kh", "kh", "khh", "khh",
                        "g", "g", "ng", "ng", "c", "c",
                        "ch", "ch", "s", "s", "ny", "ny",
                        "d", "d", "t", "t", "th", "th",
                        "n", "n", "b", "b", "p", "p",
                        "ph", "ph", "f", "f", "m", "m",
                        "y", "y", "r", "r", "l", "l",
                        "v", "v", "h", "h", "o", "o",
                        "ng", "aa", "i", "ue", "u", "e",
                        "o", "", "ia", "uea", "ua", "aue",
                        "ay", "an", "am", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                        "", "kon", "nueng", "sam", "", "",
                    ]
    private static let tablaPlano79: [String] = [
                        "k", "s", "l", "m", "p", "n",
                        "ch", "t", "kh", "ng", "th", "w",
                        "y", "h", "u", "i", "ph", "a",
                        "g", "jh", "r", "b", "j", "d",
                        "gh", "dh", "bh", "k", "l", "m",
                        "p", "n", "t", "ng", "i", "o",
                        "i", "a", "e", "ou", "u", "ei",
                        "ng", "", "", "", "", "",
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "", "",
                        "", "", "", "",
                    ]
    private static let tablaPlano80: [String] = [
                        "k", "g", "ng", "t", "d", "n",
                        "p", "b", "m", "c", "j", "ny",
                        "s", "r", "l", "y", "w", "h",
                        "mb", "ngg", "nd", "nyj", "a", "i",
                        "u", "e", "ai", "o", "au", "eu",
                        "ea", "ng", "n", "r", "h", "",
                        "", "", "", "", "", "",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano81: [String] = [
                        "0", "1", "2", "3", "4", "5",
                        "6", "7", "8", "9", "k", "kh",
                        "g", "ng", "s", "sh", "z", "ny",
                        "t", "ht", "n", "p", "ph", "m",
                        "d", "b", "r", "y", "l", "w",
                        "th", "h", "v", "c", "a", "oe",
                        "i", "oo", "ue", "e", "u", "ee",
                        "o", "", "", "", "", "",
                    ]
    private static let tablaPlano82: [String] = [
                        "a", "i", "", "u", "e", "o",
                        "", "k", "kh", "g", "gh", "ng",
                        "c", "ch", "j", "jh", "tt", "tth",
                        "dd", "ddh", "t", "th", "d", "dh",
                        "n", "p", "ph", "b", "bh", "m",
                        "r", "l", "rr", "s", "h", "a",
                        "i", "u", "e", "oo", "", "",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano83: [String] = [
                        "ng", "h", "a", "aa", "i", "ii",
                        "u", "uu", "r", "rr", "l", "ll",
                        "e", "ee", "ai", "o", "oo", "au",
                        "k", "kh", "g", "gh", "ng", "c",
                        "ch", "j", "jh", "ny", "tt", "tth",
                        "dd", "ddh", "nn", "t", "th", "d",
                        "dh", "n", "p", "ph", "b", "bh",
                        "m", "y", "r", "l", "v", "sh",
                        "ss", "s", "h", "ll", "", "aa",
                        "i", "ii", "u", "uu", "r", "rr",
                        "l", "ll", "e", "ee", "ai", "o",
                        "oo", "au", "", "ng", "", "",
                        "", "", "", "", "", "",
                        "", "", "0", "1", "2", "3",
                        "4", "5", "6", "7", "8", "9",
                        "", "", "", "", "", "",
                    ]
    private static let tablaPlano84: [String] = [
                        "b", "b", "b", "b", "b", "b",
                        "b", "h", "h", "d", "d", "r",
                        "s", "a", "a", "a", "f", "f",
                        "k", "k", "k", "m", "m", "n",
                        "n", "n", "l", "r", "r", "s",
                        "h", "h", "s", "r", "h", "a",
                        "a", "y", "y", "y", "w", "w",
                        "y", "y", "h", "s", "s", "k",
                    ]
    private static let tablaPlano85: [String] = [
                        "dm", "db", "ds", "dj", "rg", "rkk",
                        "rd", "rtt", "rm", "rb", "rpp", "rf",
                        "rs", "rj", "rk", "mg", "md", "ms",
                        "bst", "bk", "bh", "ssb", "ngr", "ngh",
                        "jjh", "tt", "ph", "hs", "hh", "",
                        "", "",
                    ]
    private static let tablaPlano86: [String] = [
                        "oyeo", "ooi", "yoa", "yoae", "yoeo", "uyeo",
                        "uii", "yuae", "yuo", "eua", "eueo", "eue",
                        "euo", "iyao", "iyae", "iyeo", "iye", "ioi",
                        "iyo", "iyu", "ii", "aa", "ae", "",
                        "", "", "", "nr", "nch", "tt",
                        "ttb", "db", "ds", "dsg", "dj", "dch",
                        "dt", "rkk", "rgh", "rrk", "rmh", "rbd",
                        "rbp", "rng", "rhh", "r", "mn", "mnn",
                        "mm", "mbs", "mj", "bd", "brp", "bm",
                        "pp", "bsd", "bj", "bch", "sm", "sf",
                        "ssg", "ssd", "ss", "sj", "sch", "st",
                        "sh", "sb", "sf", "ngm", "ngh", "jb",
                        "jpp", "jj", "ps", "pt", "", "",
                        "", "",
                    ]

    /// Como `SettingsSearch.find`: cada palabra de la consulta
    /// tiene que estar en la fila (título o sección), sin
    /// importar acentos («graficos» encuentra Gráficos); primero
    /// las que empiezan por la consulta, luego las que la tienen
    /// en el título y después el resto, en orden de Ajustes.
    // El tercer campo marca la fila del feed
    // (r139-07.2): un kit llamado como una fila
    // del índice («Tema», «Forma») heredaba su
    // condición en el subtítulo y la pista.
    private var resultados: [(String, String, Bool)] {
        func plano(_ texto: String) -> String {
            // «- y + mantenidos» con guion de teclado
            // y «1% más bajo» sin espacio (r112-07.4):
            // el título lleva «−» y «1 %» y ninguna
            // de las dos consultas casaba. La
            // puntuación como separador en consulta e
            // índice (r113-07.2): «0.5x» con punto no
            // casaba con el «0,5x» de la fila y el
            // valor entero «CRT (líneas, máscara y
            // viñeta)» tampoco, por el paréntesis y
            // la coma pegados a las palabras.
            // Transliteración de las que el folding
            // no pliega (r115-07.5): ß/æ/ø no son
            // diacríticos y una carpeta «Straße» o
            // «Æsop» no salía buscando «strasse»/
            // «aesop». En consulta e índice, porque
            // plano() es el mismo para los dos.
            // En una pasada con el ancho de abajo
            // (r144-07.1): 46 replacingOccurrences
            // por llamada, y resultados llama a
            // plano() 4 veces por entrada del feed
            // (5000) y sobre el conteo de Mis
            // informes (10 000 nombres) en cada
            // tecla: ~10^6 reemplazos por tecla
            // retenían el buscador segundos. Los
            // patrones son un escalar y la salida
            // ASCII, sin cascada entre ellos: el
            // mapa por escalar da el mismo texto.
            // ASCII sin ICU (r147-07.2): el feed
            // llama a plano() 4 veces por entrada
            // (5 000) en cada tecla y el folding
            // se pagaba también para title ID,
            // detalle y botón ASCII. En ASCII el
            // ancho no cambia ningún escalar, el
            // folding solo baja A-Z y el mapa
            // final deja letra/número/blanco y
            // vuelve espacio el resto: la pasada
            // por bytes da el mismo texto.
            // ASCII en la misma pasada
            // (r189-07.1): allSatisfy recorría
            // el texto entero y el bucle lo
            // recorría otra vez para bajarlo,
            // por consulta y por entrada del
            // feed sin cachear. Con un byte no
            // ASCII se descarta lo bajado y
            // manda el camino de siempre.
            // Mismo texto plano.
            // Reserva inicial (r193-07.4):
            // la salida ASCII y el ancho
            // crecían por duplicación desde
            // vacío en cada plano() sin
            // cachear (entradas del feed y
            // el conteo de informes). La
            // reserva no cambia el texto;
            // pasado ese tamaño sigue
            // creciendo como antes.
            var salidaASCII: [UInt8] = []
            salidaASCII.reserveCapacity(256)
            var esASCII = true
            for byte in texto.utf8 {
                if byte >= 128 {
                    esASCII = false
                    break
                }
                switch byte {
                case 65...90:
                    salidaASCII.append(byte + 32)
                case 97...122, 48...57,
                     9, 10, 11, 12, 13, 32:
                    salidaASCII.append(byte)
                default:
                    salidaASCII.append(32)
                }
            }
            if esASCII {
                return String(decoding: salidaASCII,
                              as: UTF8.self)
            }
            var ancho = ""
            ancho.reserveCapacity(256)
            for escalar in texto.unicodeScalars {
                switch escalar.value {
                // Transliteración (r115-07.5,
                // r116-07.5, r117-07.4).
                case 0x00DF, 0x1E9E: ancho.append("ss")
                case 0x00E6, 0x00C6: ancho.append("ae")
                case 0x00F8, 0x00D8: ancho.append("o")
                case 0x0153, 0x0152: ancho.append("oe")
                case 0x0111, 0x0110: ancho.append("d")
                case 0x0142, 0x0141: ancho.append("l")
                case 0x00FE, 0x00DE: ancho.append("th")
                case 0x00F0, 0x00D0: ancho.append("d")
                case 0xFB00: ancho.append("ff")
                case 0xFB01: ancho.append("fi")
                case 0xFB02: ancho.append("fl")
                case 0xFB03: ancho.append("ffi")
                case 0xFB04: ancho.append("ffl")
                case 0xFB05, 0xFB06: ancho.append("st")
                case 0x0131, 0x0130: ancho.append("i")
                case 0x014B, 0x014A: ancho.append("n")
                case 0x0127, 0x0126: ancho.append("h")
                case 0x0167, 0x0166: ancho.append("t")
                case 0x0192, 0x0191: ancho.append("f")
                case 0x01C6, 0x01C5, 0x01C4,
                     0x01F3, 0x01F2, 0x01F1:
                    ancho.append("dz")
                case 0x0140, 0x013F: ancho.append("l")
                case 0x0133, 0x0132: ancho.append("ij")
                case 0x017F: ancho.append("s")
                case 0x212A: ancho.append("k")
                case 0x212B: ancho.append("a")
                case 0xFF21...0xFF3A, 0xFF41...0xFF5A:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0xFEE0)!)
                case 0xFF10...0xFF19:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0xFEE0)!)
                case 0x2070:
                    ancho.append("0")
                case 0x00B9:
                    ancho.append("1")
                case 0x00B2, 0x00B3:
                    ancho.append(
                        String(escalar.value - 0xB0))
                case 0x2074...0x2079:
                    ancho.append(
                        String(escalar.value - 0x2070))
                case 0x2080...0x2089:
                    ancho.append(
                        String(escalar.value - 0x2080))
                case 0x2460...0x2468:
                    ancho.append(
                        String(escalar.value - 0x245F))
                // Letras rodeadas/matemáticas y
                // ordinales/micro (r118-07.5),
                // gemelo de r117-07.4: «Ⓚⓘⓣ»,
                // «𝗸𝗶𝘁», «1ª» o «µm» son letra
                // para plano() y el folding no
                // los baja a ASCII, así que
                // buscar «kit»/«1a»/«um» no los
                // encontraba.
                case 0x24B6...0x24CF:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0x24B6
                                + 65)!)
                case 0x24D0...0x24E9:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0x24D0
                                + 97)!)
                case 0x249C...0x24B5:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0x249C
                                + 97)!)
                case 0x1F130...0x1F149:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0x1F130
                                + 65)!)
                case 0x1F150...0x1F169:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value - 0x1F150
                                + 65)!)
                case 0x1D400...0x1D6A3:
                    let desplazamiento =
                        (escalar.value - 0x1D400) % 52
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            desplazamiento < 26
                                ? desplazamiento + 65
                                : desplazamiento - 26
                                    + 97)!)
                case 0x1D7CE...0x1D7FF:
                    ancho.append(String(
                        (escalar.value - 0x1D7CE)
                            % 10))
                case 0x00AA:
                    ancho.append("a")
                case 0x00BA:
                    ancho.append("o")
                case 0x00B5:
                    ancho.append("mu")
                case 0x2126:
                    ancho.append("o")
                // Fracciones, romanos y
                // dígitos rodeados que
                // faltaban (r119-07.1),
                // gemelo de r118-07.5:
                // «½», «Ⅻ» o «⑩» son
                // número para plano() y
                // buscar «1 2»/«xii»/«10»
                // no los encontraba.
                case 0x00BD:
                    ancho.append("1 2")
                case 0x00BC:
                    ancho.append("1 4")
                case 0x00BE:
                    ancho.append("3 4")
                case 0x2150...0x215F:
                    ancho.append(Self.tablaPlano1[Int(escalar.value
                                 - 0x2150)])
                case 0x2189:
                    ancho.append("0 3")
                case 0x2160...0x216B,
                     0x2170...0x217B:
                    ancho.append(Self.tablaPlano2[
                        Int(escalar.value
                            % 16)])
                case 0x216C, 0x217C:
                    ancho.append("l")
                case 0x216D, 0x217D:
                    ancho.append("c")
                case 0x216E, 0x217E:
                    ancho.append("d")
                case 0x216F, 0x217F:
                    ancho.append("m")
                case 0x2469...0x2473:
                    ancho.append(String(
                        escalar.value - 0x2469
                            + 10))
                case 0x2474...0x247C:
                    ancho.append(String(
                        escalar.value - 0x2474
                            + 1))
                case 0x2488...0x2490:
                    ancho.append(String(
                        escalar.value - 0x2488
                            + 1))
                case 0x2776...0x277F:
                    ancho.append(String(
                        escalar.value - 0x2776
                            + 1))
                case 0x2780...0x2789:
                    ancho.append(String(
                        escalar.value - 0x2780
                            + 1))
                case 0x278A...0x2793:
                    ancho.append(String(
                        escalar.value - 0x278A
                            + 1))
                // Griegas, versalitas y
                // modificadoras
                // (r119-07.2), gemelo de
                // r118-07.5: «αlpha»,
                // «ᴋɪᴛ» o «ᵏⁱᵗ» son letra
                // para plano() y el
                // folding no las baja a
                // ASCII.
                case 0x0391...0x03C9:
                    ancho.append(Self.tablaPlano3[
                        Int(escalar.value
                            - 0x0391)])
                case 0x1D00...0x1D6A,
                     0x1D9C...0x1DBF,
                     0x02B0...0x02E3,
                     0xA730, 0xA731:
                    ancho.append(Self.tablaPlano4[escalar.value] ?? "")
                // Cirílicas (r120-07.1),
                // gemelo de las griegas de
                // r119-07.2: «Кит» es letra
                // para plano() y el folding
                // no la baja a ASCII, así
                // que buscar «kit» no lo
                // encontraba.
                case 0x0410...0x042F,
                     0x0430...0x044F:
                    ancho.append(Self.tablaPlano5[
                        Int((escalar.value
                             - 0x0410) % 32)])
                case 0x0400...0x040F,
                     0x0450...0x045F,
                     0x0490, 0x0491:
                    ancho.append(Self.tablaPlano6[escalar.value] ?? "")
                // Dígitos de otros
                // alfabetos (r120-07.2),
                // gemelo de r119-07.1:
                // «١٢٣»/«१२३»/«๑๒๓» son
                // número para plano() y
                // buscar «123» no los
                // encontraba.
                case 0x0660...0x0669,
                     0x06F0...0x06F9,
                     0x07C0...0x07C9,
                     0x0966...0x096F,
                     0x09E6...0x09EF,
                     0x0A66...0x0A6F,
                     0x0AE6...0x0AEF,
                     0x0B66...0x0B6F,
                     0x0BE6...0x0BEF,
                     0x0C66...0x0C6F,
                     0x0CE6...0x0CEF,
                     0x0D66...0x0D6F,
                     0x0DE6...0x0DEF,
                     0x0E50...0x0E59,
                     0x0ED0...0x0ED9,
                     0x0F20...0x0F29,
                     0x1040...0x1049,
                     0x1090...0x1099,
                     0x17E0...0x17E9,
                     0x1810...0x1819,
                     0x1946...0x194F,
                     0x19D0...0x19D9,
                     0x1A80...0x1A89,
                     0x1A90...0x1A99,
                     0x1B50...0x1B59,
                     0x1BB0...0x1BB9,
                     0x1C40...0x1C49,
                     0x1C50...0x1C59,
                     0xA620...0xA629,
                     0xA8D0...0xA8D9,
                     0xA900...0xA909,
                     0xA9D0...0xA9D9,
                     0xA9F0...0xA9F9,
                     0xAA50...0xAA59,
                     0xABF0...0xABF9,
                     0x104A0...0x104A9,
                     0x11066...0x1106F,
                     0x110F0...0x110F9,
                     0x11136...0x1113F,
                     0x111D0...0x111D9,
                     0x112F0...0x112F9,
                     0x11450...0x11459,
                     0x114D0...0x114D9,
                     0x11650...0x11659,
                     0x116C0...0x116C9,
                     0x11730...0x11739,
                     0x118E0...0x118E9,
                     0x11C50...0x11C59,
                     0x11D50...0x11D59,
                     0x11DA0...0x11DA9,
                     0x16A60...0x16A69,
                     0x16AC0...0x16AC9,
                     0x16B50...0x16B59:
                    if let inicio = Self
                        .inicioDigitoPlano(
                            escalar.value,
                            en: Self
                                .iniciosDigitosPlano) {
                        ancho.append(String(
                            escalar.value
                                - inicio))
                    }
                // De letra, regionales y
                // versalitas que faltaban
                // (r120-07.3), gemelo de
                // r119-07.2: «ℂ», «🇪🇸»,
                // «ɢʜ» o «ₐ» son letra para
                // plano() y buscar «c»/
                // «es»/«gh»/«a» no los
                // encontraba.
                case 0x1F1E6...0x1F1FF:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            escalar.value
                                - 0x1F1E6 + 65)!)
                case 0x2102, 0x210D, 0x2115,
                     0x2119, 0x211A, 0x211D,
                     0x2124, 0x212C, 0x212D,
                     0x212F, 0x2130, 0x2131,
                     0x2133, 0x2134, 0x210A,
                     0x210B, 0x210C, 0x210F,
                     0x2110, 0x2111, 0x2112,
                     0x2113, 0x2118, 0x211B,
                     0x211C, 0x0262, 0x029C,
                     0x0280, 0x026A, 0x028F,
                     0x0299, 0x0274, 0x029F,
                     0x029B, 0x2071, 0x207F,
                     0x2090...0x209C,
                     0xA732...0xA73D,
                     0xA728, 0xA729, 0xA74E,
                     0xA74F, 0xA760, 0xA761,
                     0xA764...0xA76F,
                     0xA770, 0xA771, 0xA788,
                     0x0587, 0xFB13...0xFB17:
                    ancho.append(Self.tablaPlano7[escalar.value] ?? "")
                // Armenias y georgianas
                // (r121-07.2), gemelo de las
                // cirílicas de r120-07.1:
                // «կիտ»/«კიტ» son letra para
                // plano() y buscar «kit» no
                // los encontraba.
                case 0x0531...0x0556,
                     0x0561...0x0586:
                    ancho.append(Self.tablaPlano8[
                        Int((escalar.value
                             - 0x0531) % 48)])
                case 0x10D0...0x10F0,
                     0x1C90...0x1CB0:
                    ancho.append(Self.tablaPlano9[Int(escalar.value
                            - (escalar.value
                               >= 0x1C90
                               ? 0x1C90 : 0x10D0))])
                // Rodeadas del suplemento
                // (r121-07.3), gemelo de
                // r120-07.3: «🄺🄸🅃»,
                // «⒦⒤⒯» o «⓪» son letra/
                // número para plano() y
                // buscar «kit»/«0» no los
                // encontraba.
                case 0x1F110...0x1F129,
                     0x1F170...0x1F189:
                    ancho.unicodeScalars.append(
                        Unicode.Scalar(
                            (escalar.value
                             - (escalar.value
                                >= 0x1F170
                                ? 0x1F170
                                : 0x1F110)) + 65)!)
                case 0x1F100...0x1F10D,
                     0x24EA, 0x24FF:
                    ancho.append(
                        escalar.value == 0x24EA
                            || escalar.value
                                == 0x24FF
                            || escalar.value
                                <= 0x1F101
                            || escalar.value
                                >= 0x1F10B
                        ? "0"
                        : String(escalar.value
                                 - 0x1F101))
                case 0x24EB...0x24FE:
                    ancho.append(String(
                        escalar.value <= 0x24F4
                        ? escalar.value - 0x24EB
                            + 11
                        : escalar.value - 0x24F5
                            + 1))
                case 0x1F12A...0x1F12E,
                     0x1F18A...0x1F18F:
                    ancho.append(Self.tablaPlano10[escalar.value] ?? "")
                // Latinas extendidas e IPA
                // (r121-07.4), gemelo de
                // r116-07.5: «Ƙit»/«ʃit» son
                // letra para plano() y el
                // folding no las baja a
                // ASCII.
                case 0x0180...0x01BF,
                     0x0250...0x02AF:
                    ancho.append(Self.tablaPlano11[escalar.value] ?? "")

                // Hebreas (r122-07.1), gemelo
                // de las armenias de
                // r121-07.2: «כית» es letra
                // para plano() y buscar
                // «kit» no lo encontraba.
                case 0x05D0...0x05EA:
                    ancho.append(Self.tablaPlano12[
                        Int(escalar.value
                            - 0x05D0)])
                // Georgianas asomtavruli y
                // nuskhuri (r122-07.2),
                // gemelo de r121-07.2: solo
                // Mkhit' Q'usi/Mtavruli
                // bajaban a ASCII.
                case 0x10A0...0x10C5,
                     0x2D00...0x2D25:
                    ancho.append(Self.tablaPlano13[Int(
                            escalar.value
                            - (escalar.value
                               >= 0x2D00
                               ? 0x2D00
                               : 0x10A0))])
                case 0x2D27, 0x2D2D:
                    ancho.append(
                        escalar.value == 0x2D27
                        ? "y" : "a")
                // Cirílicas extendidas
                // (r122-07.3), gemelo de
                // las de r120-07.1: Ꙁ/Ꙃ/Ꚁ
                // y las redondeadas de
                // 1C80 no bajaban a ASCII.
                case 0xA640...0xA66E,
                     0xA680...0xA69B:
                    ancho.append(Self.tablaPlano14[escalar.value] ?? "")
                case 0x1C80...0x1C88:
                    ancho.append(Self.tablaPlano15[
                        Int(escalar.value
                            - 0x1C80)])
                // Griegas extendidas
                // (r122-07.4), gemelo de
                // las de r119-07.2: «ἀ»/«ᾱ»
                // plegaban a griega, no a
                // ASCII, y «a» no las hallaba.
                case 0x1F00...0x1FFF:
                    switch escalar.value {
                    case 0x1F00...0x1F0F,
                         0x1F70...0x1F71,
                         0x1F80...0x1F8F,
                         0x1FB0...0x1FB4,
                         0x1FB6...0x1FBC:
                        ancho.append("a")
                    case 0x1F10...0x1F15,
                         0x1F18...0x1F1D,
                         0x1F20...0x1F2F,
                         0x1F72...0x1F75,
                         0x1F90...0x1F9F,
                         0x1FC0...0x1FC4,
                         0x1FC6...0x1FCC:
                        ancho.append("e")
                    case 0x1F30...0x1F3F,
                         0x1F76...0x1F77,
                         0x1FBE,
                         0x1FD0...0x1FD3,
                         0x1FD6...0x1FDB:
                        ancho.append("i")
                    case 0x1F40...0x1F45,
                         0x1F48...0x1F4D,
                         0x1F60...0x1F6F,
                         0x1F78...0x1F79,
                         0x1F7C...0x1F7D,  // r123-07.2: 1F7A/1F7B son ípsilon, no o
                         0x1FA0...0x1FAF,
                         0x1FF2...0x1FF4,
                         0x1FF6...0x1FFC:
                        ancho.append("o")
                    case 0x1F50...0x1F57,
                         0x1F59, 0x1F5B, 0x1F5D,
                         0x1F5F, 0x1F7A...0x1F7B,
                         0x1FE0...0x1FE3,
                         0x1FE6...0x1FEB:
                        ancho.append("y")
                    case 0x1FE4, 0x1FE5, 0x1FEC:
                        ancho.append("r")
                    default:
                        ancho.unicodeScalars
                            .append(escalar)
                    }
                // Cherokee (r122-07.5),
                // gemelo de r121-07.2:
                // «ᎦᎩ» es letra para plano()
                // y buscar «gagi» no lo
                // encontraba.
                case 0x13A0...0x13F4,
                     0xAB70...0xABBF:
                    ancho.append(Self.tablaPlano16[Int(
                            escalar.value
                            - (escalar.value
                               >= 0xAB70
                               ? 0xAB70
                               : 0x13A0))])
                // Dígitos de bloques que
                // faltaban (r122-07.6),
                // gemelo de r120-07.2:
                // segmentados, nyiakeng,
                // wancho, hanifi, kawi,
                // nag mundari, dives akuru
                // y adlam no bajaban a
                // ASCII.
                case 0x1FBF0...0x1FBF9,
                     0x1E140...0x1E149,
                     0x1E2F0...0x1E2F9,
                     0x10D30...0x10D39,
                     0x11F50...0x11F59,
                     0x1E4F0...0x1E4F9,
                     0x11950...0x11959,
                     0x1E950...0x1E959:
                    if let inicio = Self
                        .inicioDigitoPlano(
                            escalar.value,
                            en: Self
                                .iniciosDigitosPlano2) {
                        ancho.append(String(
                            escalar.value
                                - inicio))
                    }
                // Árabes (r123-07.3), gemelo de las hebreas de r122-07.1: «كيت» es letra para plano() y buscar «kit» no lo encontraba.
                case 0x0621...0x064A:
                    ancho.append(Self.tablaPlano17[Int(escalar.value - 0x0621)])
                // Siríacas (r123-07.4), gemelo de r123-07.3: «ܟܝܬ» no bajaba a ASCII.
                case 0x0710...0x072F:
                    ancho.append(Self.tablaPlano18[Int(escalar.value - 0x0710)])
                // Rúnicas y ogham (r123-07.5), gemelo de r122-07.5: «ᚲᛁᛏ»/«ᚉᚔᚈ» no bajaban a ASCII.
                case 0x16A0...0x16EA:
                    ancho.append(Self.tablaPlano19[Int(escalar.value - 0x16A0)])
                // Ogham (r123-07.5).
                case 0x1681...0x169A:
                    ancho.append(Self.tablaPlano20[Int(escalar.value - 0x1681)])
                // Coptas (r123-07.6), gemelo de las griegas de r122-07.4: «ⲕⲓⲧ»/«ϣ» no bajaban a ASCII.
                case 0x2C80...0x2CB1:
                    ancho.append(Self.tablaPlano21[Int(escalar.value - 0x2C80)])
                // Coptas del bloque griego (r123-07.6).
                case 0x03E2...0x03EF:
                    ancho.append(Self.tablaPlano22[Int(escalar.value - 0x03E2)])
                // Glagolíticas y góticas (r123-07.7), gemelo de r122-07.3: «ⰽⰹⱌ»/«𐌺𐌹𐍄» no bajaban a ASCII.
                case 0x2C00...0x2C2F,
                     0x2C30...0x2C5E:
                    ancho.append(Self.tablaPlano23[Int((escalar.value - 0x2C00) % 48)])
                // Góticas (r123-07.7).
                case 0x10330...0x10349:
                    ancho.append(Self.tablaPlano24[Int(escalar.value - 0x10330)])
                // Deseret y shavian (r123-07.8), gemelo de r122-07.5: «𐐗𐐮𐐓»/«𐑒𐑦𐑑» no bajaban a ASCII.
                case 0x10400...0x1044F:
                    ancho.append(Self.tablaPlano25[Int((escalar.value - 0x10400) % 40)])
                // Shavian (r123-07.8).
                case 0x10450...0x1047F:
                    ancho.append(Self.tablaPlano26[Int(escalar.value - 0x10450)])
                // Tifinagh y nko (r123-07.9), gemelo de r122-07.1: «ⴽⵉⵜ»/«ߞߌߕ» no bajaban a ASCII.
                case 0x2D30...0x2D67:
                    ancho.append(Self.tablaPlano27[Int(escalar.value - 0x2D30)])
                // Nko (r123-07.9); sus dígitos ya bajaban.
                case 0x07CA...0x07EA:
                    ancho.append(Self.tablaPlano28[Int(escalar.value - 0x07CA)])
                // Tailandés y lao (r124-07.2): no bajaban a ASCII.
                case 0x0E01...0x0E5B:
                    ancho.append(Self.tablaPlano29[Int(escalar.value - 0x0E01)])
                // Lao (r124-07.2).
                case 0x0E81...0x0EDD:
                    ancho.append(Self.tablaPlano30[Int(escalar.value - 0x0E81)])
                // Itálico antiguo, ugarítico y fenicio (r124-07.3).
                case 0x10300...0x1032F:
                    ancho.append(Self.tablaPlano31[Int(escalar.value - 0x10300)])
                // Ugarítico (r124-07.3).
                case 0x10380...0x1039F:
                    ancho.append(Self.tablaPlano32[Int(escalar.value - 0x10380)])
                // Fenicio (r124-07.3).
                case 0x10900...0x1091F:
                    ancho.append(Self.tablaPlano33[Int(escalar.value - 0x10900)])
                // Braille (r124-07.4); el blanco U+2800 sale como espacio.
                case 0x2800...0x28FF:
                    ancho.append(Self.tablaPlano34[Int(escalar.value - 0x2800)])
                // Katakana/hangul de medio ancho y griego matemático (r124-07.5).
                case 0xFF61...0xFF9F:
                    ancho.append(Self.tablaPlano35[Int(escalar.value - 0xFF61)])
                // Hangul de medio ancho (r124-07.5); el relleno sale como espacio.
                case 0xFFA0...0xFFDC:
                    ancho.append(Self.tablaPlano36[Int(escalar.value - 0xFFA0)])
                // Griego matemático (r124-07.5).
                case 0x1D6A8...0x1D7CB:
                    ancho.append(Self.tablaPlano37[Int(escalar.value - 0x1D6A8)])
                // Thaana, samaritano y mandaico (r124-07.6).
                case 0x0780...0x07B1:
                    ancho.append(Self.tablaPlano38[Int(escalar.value - 0x0780)])
                // Samaritano (r124-07.6).
                case 0x0800...0x083F:
                    ancho.append(Self.tablaPlano39[Int(escalar.value - 0x0800)])
                // Mandaico (r124-07.6).
                case 0x0840...0x085F:
                    ancho.append(Self.tablaPlano40[Int(escalar.value - 0x0840)])
                // Etiópico (r124-07.7): sílabas por su nombre.
                case 0x1200...0x137F:
                    ancho.append(Self.tablaPlano41[Int(escalar.value - 0x1200)])
                // Devanagari y bengalí (r124-07.8), sin vocal inherente.
                case 0x0900...0x097F:
                    ancho.append(Self.tablaPlano42[Int(escalar.value - 0x0900)])
                // Bengalí (r124-07.8).
                case 0x0980...0x09FF:
                    ancho.append(Self.tablaPlano43[Int(escalar.value - 0x0980)])
                // Gurmukhi y gujarati (r125-07.3): no bajaban a ASCII.
                case 0x0A00...0x0A7F:
                    ancho.append(Self.tablaPlano44[Int(escalar.value - 0x0A00)])
                // Gujarati (r125-07.3).
                case 0x0A80...0x0AFF:
                    ancho.append(Self.tablaPlano45[Int(escalar.value - 0x0A80)])
                // Oriya y tamil (r125-07.4): no bajaban a ASCII.
                case 0x0B00...0x0B7F:
                    ancho.append(Self.tablaPlano46[Int(escalar.value - 0x0B00)])
                // Tamil (r125-07.4).
                case 0x0B80...0x0BFF:
                    ancho.append(Self.tablaPlano47[Int(escalar.value - 0x0B80)])
                // Telugu y kannada (r125-07.5): no bajaban a ASCII.
                case 0x0C00...0x0C7F:
                    ancho.append(Self.tablaPlano48[Int(escalar.value - 0x0C00)])
                // Kannada (r125-07.5).
                case 0x0C80...0x0CFF:
                    ancho.append(Self.tablaPlano49[Int(escalar.value - 0x0C80)])
                // Malayalam y cingalés (r125-07.6): no bajaban a ASCII.
                case 0x0D00...0x0D7F:
                    ancho.append(Self.tablaPlano50[Int(escalar.value - 0x0D00)])
                // Cingalés (r125-07.6).
                case 0x0D80...0x0DFF:
                    ancho.append(Self.tablaPlano51[Int(escalar.value - 0x0D80)])
                // Birmano y jemer (r125-07.7): no bajaban a ASCII.
                case 0x1000...0x109F:
                    ancho.append(Self.tablaPlano52[Int(escalar.value - 0x1000)])
                // Jemer (r125-07.7).
                case 0x1780...0x17FF:
                    ancho.append(Self.tablaPlano53[Int(escalar.value - 0x1780)])
                // Tibetano y mongol (r125-07.8): no bajaban a ASCII.
                case 0x0F00...0x0FFF:
                    ancho.append(Self.tablaPlano54[Int(escalar.value - 0x0F00)])
                // Mongol (r125-07.8).
                case 0x1800...0x18AF:
                    ancho.append(Self.tablaPlano55[Int(escalar.value - 0x1800)])
                // Hiragana y katakana (r126-07.1): no
                // bajaban a ASCII y buscar «kit» no
                // hallaba «きっと»/«キット».
                case 0x3040...0x309F:
                    ancho.append(Self.tablaPlano56[Int(escalar.value - 0x3040)])
                case 0x30A0...0x30FF:
                    ancho.append(Self.tablaPlano57[Int(escalar.value - 0x30A0)])
                // Sílabas hangul (r126-07.2): se
                // descomponen en inicial/vocal/final
                // por aritmética, sin tabla de 11.172.
                case 0xAC00...0xD7A3:
                    let silaba = Int(escalar.value - 0xAC00)
                    ancho.append(Self.tablaPlano58[silaba / 588])
                    ancho.append(Self.tablaPlano59[(silaba % 588) / 28])
                    ancho.append(Self.tablaPlano60[silaba % 28])
                // Jamo y jamo de compatibilidad
                // (r126-07.3), gemelo de r126-07.2.
                case 0x1100...0x11FF:
                    ancho.append(Self.tablaPlano61[Int(escalar.value - 0x1100)])
                case 0x3130...0x318F:
                    ancho.append(Self.tablaPlano62[Int(escalar.value - 0x3130)])
                // Bopomofo y su extensión (r126-07.4):
                // no bajaba a ASCII.
                case 0x3100...0x312F:
                    ancho.append(Self.tablaPlano63[Int(escalar.value - 0x3100)])
                case 0x31A0...0x31BF:
                    ancho.append(Self.tablaPlano64[Int(escalar.value - 0x31A0)])
                // Escrituras filipinas (r126-07.5):
                // tagalo, hanunoo, buhid y tagbanwa
                // no bajaban a ASCII.
                case 0x1700...0x177F:
                    ancho.append(Self.tablaPlano65[Int(escalar.value - 0x1700)])
                // Yi (r127-07.1): sílabas y
                // radicales no bajaban a ASCII.
                case 0xA000...0xA4CF:
                    let romanizacion = Self
                        .romanizacionYi[
                            Int(escalar.value - 0xA000)]
                    if romanizacion != "-" {
                        ancho.append(romanizacion)
                    }
                // Silabario canadiense y su
                // extensión (r127-07.2): un nombre
                // en inuktitut no salía buscando
                // «kit».
                case 0x1400...0x167F:
                    let romanizacion = Self
                        .romanizacionCanadiense[
                            Int(escalar.value - 0x1400)]
                    if romanizacion != "-" {
                        ancho.append(romanizacion)
                    }
                case 0x18B0...0x18FF:
                    ancho.append(Self.tablaPlano66[Int(escalar.value - 0x18B0)])
                // Vai y bamum (r127-07.3), gemelo
                // de las filipinas de r126-07.5.
                case 0xA500...0xA63F:
                    let romanizacion = Self
                        .romanizacionVai[
                            Int(escalar.value - 0xA500)]
                    if romanizacion != "-" {
                        ancho.append(romanizacion)
                    }
                case 0xA6A0...0xA6FF:
                    ancho.append(Self.tablaPlano67[Int(escalar.value - 0xA6A0)])
                // Javanés y balinés (r127-07.4):
                // las índicas de r124/r125 bajan
                // y estas no; sin vocal inherente,
                // como allí.
                case 0xA980...0xA9DF:
                    ancho.append(Self.tablaPlano68[Int(escalar.value - 0xA980)])
                case 0x1B00...0x1B7F:
                    ancho.append(Self.tablaPlano69[Int(escalar.value - 0x1B00)])
                // Limbu, tai le, tai lue nuevo y
                // ol chiki (r127-07.5), gemelo de
                // birmano/jemer de r125-07.7.
                case 0x1900...0x194F:
                    ancho.append(Self.tablaPlano70[Int(escalar.value - 0x1900)])
                case 0x1950...0x19DF:
                    ancho.append(Self.tablaPlano71[Int(escalar.value - 0x1950)])
                case 0x1C50...0x1C7F:
                    ancho.append(Self.tablaPlano72[Int(escalar.value - 0x1C50)])
                // Sundanés y batak (r128-07.1),
                // gemelo de javanés/balinés de
                // r127-07.4; sin vocal inherente.
                case 0x1B80...0x1BBF:
                    ancho.append(Self.tablaPlano73[Int(escalar.value - 0x1B80)])
                case 0x1BC0...0x1BFF:
                    ancho.append(Self.tablaPlano74[Int(escalar.value - 0x1BC0)])
                // Lepcha y tai tham (r128-07.2),
                // gemelo de limbu/tai/ol chiki de
                // r127-07.5.
                case 0x1C00...0x1C4F:
                    ancho.append(Self.tablaPlano75[Int(escalar.value - 0x1C00)])
                case 0x1A20...0x1AAF:
                    ancho.append(Self.tablaPlano76[Int(escalar.value - 0x1A20)])
                // Cham y tai viet (r128-07.3): las
                // del sudeste asiático de
                // r124–r127 bajan y estas no.
                case 0xAA00...0xAA5F:
                    ancho.append(Self.tablaPlano77[Int(escalar.value - 0xAA00)])
                case 0xAA80...0xAADF:
                    ancho.append(Self.tablaPlano78[Int(escalar.value - 0xAA80)])
                // Meetei mayek, rejang y kayah li
                // (r128-07.4), gemelo de vai/bamum
                // de r127-07.3.
                case 0xABC0...0xABFF:
                    ancho.append(Self.tablaPlano79[Int(escalar.value - 0xABC0)])
                case 0xA930...0xA95F:
                    ancho.append(Self.tablaPlano80[Int(escalar.value - 0xA930)])
                case 0xA900...0xA92F:
                    ancho.append(Self.tablaPlano81[Int(escalar.value - 0xA900)])
                // Syloti nagri y saurashtra
                // (r128-07.5): las índicas de
                // r124/r125 bajan y estas no.
                case 0xA800...0xA82F:
                    ancho.append(Self.tablaPlano82[Int(escalar.value - 0xA800)])
                case 0xA880...0xA8DF:
                    ancho.append(Self.tablaPlano83[Int(escalar.value - 0xA880)])
                // Árabe suplementario (r129-07.9),
                // gemelo de las árabes de
                // r123-07.3: sus letras son letra
                // para plano(), el folding no las
                // baja a ASCII y buscar su
                // romanización no encontraba la
                // fila.
                case 0x0750...0x077F:
                    ancho.append(Self.tablaPlano84[Int(escalar.value - 0x0750)])
                // Jamo extendidos A y B
                // (r129-07.10), gemelo de los
                // jamo de r126-07.3: las
                // iniciales/finales y vocales
                // extendidas no bajaban a ASCII.
                case 0xA960...0xA97F:
                    ancho.append(Self.tablaPlano85[Int(escalar.value - 0xA960)])
                case 0xD7B0...0xD7FF:
                    ancho.append(Self.tablaPlano86[Int(escalar.value - 0xD7B0)])
                default:
                    ancho.unicodeScalars.append(escalar)
                }
            }
            let plegado = ancho.folding(
                options: [.diacriticInsensitive,
                          .caseInsensitive], locale: nil)
            // Directo (r157-07.4): map
            // materializaba un array de
            // grafemas del texto entero
            // —el conteo de Mis informes
            // ronda 2,6 MB— antes de
            // construir la cadena. Mismo
            // texto, carácter a carácter.
            var salida = ""
            salida.reserveCapacity(plegado.utf8.count)
            // Por tramos que se quedan
            // (r196-07.1): append por grafema
            // sobre el conteo de Mis informes
            // (~2,6 MB); el tramo que pasa se
            // copia de una vez y solo el
            // grafema sustituido rompe. ASCII
            // por valor (r195-07.3) y el no
            // ASCII manda como siempre.
            var inicioTramo = plegado.startIndex
            var indice = plegado.startIndex
            while indice < plegado.endIndex {
                let caracter = plegado[indice]
                let seQueda: Bool
                if let v = caracter.asciiValue {
                    seQueda = (v >= 65 && v <= 90)
                        || (v >= 97 && v <= 122)
                        || (v >= 48 && v <= 57)
                        || v == 32
                        || (v >= 9 && v <= 13)
                } else {
                    seQueda = caracter.isLetter
                        || caracter.isNumber
                        || caracter.isWhitespace
                }
                let siguiente =
                    plegado.index(after: indice)
                if !seQueda {
                    salida.append(contentsOf:
                        plegado[inicioTramo..<indice])
                    salida.append(" ")
                    inicioTramo = siguiente
                }
                indice = siguiente
            }
            salida.append(contentsOf:
                plegado[inicioTramo...])
            return salida
        }
        // SettingsSearch.words parte por \s ASCII: un
        // NBSP entre palabras es una sola allí y aquí
        // partía en dos con isWhitespace (r58).
        // Separador por switch (r194-07.9):
        // contains recorría la cadena de
        // separadores por carácter de la
        // consulta en cada tecla.
        let palabras = plano(consultaAcotada(busqueda))
            .split(whereSeparator: {
                switch $0 {
                case " ", "\t", "\n", "\u{B}",
                     "\u{C}", "\r":
                    return true
                default:
                    return false
                }
            }).map(String.init)
        guard !palabras.isEmpty else { return [] }
        // Todas las palabras en una pasada
        // (r146-07.2): allSatisfy({ todo.contains })
        // reescaneaba el texto entero por palabra
        // —el conteo de Mis informes ronda 2,6 MB
        // y la consulta acotada admite ~85 palabras
        // distintas de dos letras: ~220 MB de
        // escaneo por tecla si las palabras están
        // al final, y en el feed 5 000 filas por
        // 85 contains—. Aho-Corasick por grafemas
        // (Character, la misma unidad que contains)
        // construido una vez por consulta: cada
        // texto se recorre una vez. Con una palabra
        // o textos cortos y pocas palabras manda
        // contains, como antes.
        // Únicas sin Set con pocas
        // (r199-07.10): Array(Set) hasheaba
        // cada palabra y asignaba el
        // conjunto por tecla también con
        // una sola, lo normal. Con muchas
        // manda el Set de siempre; el
        // orden no cambia el veredicto.
        let palabrasUnicas: [String]
        if palabras.count <= 8 {
            var unicas: [String] = []
            for indicePalabra in palabras.indices
            where !unicas.contains(
                    palabras[indicePalabra]) {
                unicas.append(palabras[indicePalabra])
            }
            palabrasUnicas = unicas
        } else {
            palabrasUnicas = Array(Set(palabras))
        }
        // Salida como máscara de dos UInt64
        // (r149-07.9): la lista de índices se
        // recorría e insertaba en un Set por
        // carácter del texto; con palabras sufijo
        // («a», «aa», «aaa»… y una que nunca
        // aparece) el conteo de Mis informes
        // (~2,6 MB) pagaba decenas de millones de
        // inserciones por tecla. La consulta
        // acotada admite como mucho 128 palabras
        // únicas de un carácter, así que dos
        // máscaras bastan y el OR por carácter
        // dice lo mismo que el conjunto.
        struct NodoBusqueda {
            var hijos: [Character: Int] = [:]
            var fallo = 0
            var salidaBaja: UInt64 = 0
            var salidaAlta: UInt64 = 0
        }
        var nodos = [NodoBusqueda()]
        // Sin construir si no cabe en las
        // máscaras (r150-07.6): con más de 128
        // palabras únicas el desplazamiento
        // indice-64 pasaba de 63 (trampa) antes
        // de llegar a la red de contieneTodas,
        // que ya cae a contains en ese caso.
        // Con una palabra tampoco (r153-07.3):
        // contieneTodas la resuelve con contains
        // y el autómata se construía entero
        // (diccionario por carácter) en cada
        // tecla de la consulta más común.
        if palabrasUnicas.count >= 2,
           palabrasUnicas.count <= 128 {
        // Por índices (r202-07.9):
        // enumerated copiaba cada palabra
        // única (hasta 128) por tecla al
        // montar el autómata, y el for de
        // hijos cada tupla carácter/hijo.
        for indice in palabrasUnicas.indices {
            var estado = 0
            for caracter in palabrasUnicas[indice] {
                if let siguiente =
                    nodos[estado].hijos[caracter] {
                    estado = siguiente
                } else {
                    nodos.append(NodoBusqueda())
                    nodos[estado].hijos[caracter] =
                        nodos.count - 1
                    estado = nodos.count - 1
                }
            }
            if indice < 64 {
                nodos[estado].salidaBaja |=
                    UInt64(1) << UInt64(indice)
            } else {
                nodos[estado].salidaAlta |=
                    UInt64(1) << UInt64(indice - 64)
            }
        }
        var cola: [Int] = []
        for hijo in nodos[0].hijos.values {
            nodos[hijo].fallo = 0
            cola.append(hijo)
        }
        var cabeza = 0
        while cabeza < cola.count {
            let nodo = cola[cabeza]
            cabeza += 1
            for caracter in nodos[nodo].hijos.keys {
                guard let hijo =
                        nodos[nodo].hijos[caracter]
                else { continue }
                cola.append(hijo)
                var fallo = nodos[nodo].fallo
                while fallo != 0,
                      nodos[fallo].hijos[caracter]
                        == nil {
                    fallo = nodos[fallo].fallo
                }
                nodos[hijo].fallo =
                    nodos[fallo].hijos[caracter] ?? 0
                nodos[hijo].salidaBaja |=
                    nodos[nodos[hijo].fallo].salidaBaja
                nodos[hijo].salidaAlta |=
                    nodos[nodos[hijo].fallo].salidaAlta
            }
        }
        }
        // Objetivos una vez (r170-07.9): las
        // dos máscaras se recalculaban en
        // cada contieneTodas (165 filas y
        // 5 000 entradas del feed por tecla)
        // desde el mismo conteo de palabras.
        let objetivoBaja: UInt64 =
            palabrasUnicas.count >= 64
                ? UInt64.max
                : (UInt64(1)
                    << UInt64(palabrasUnicas.count)) - 1
        let objetivoAlta: UInt64 =
            palabrasUnicas.count <= 64
                ? 0
                : palabrasUnicas.count >= 128
                    ? UInt64.max
                    : (UInt64(1) << UInt64(
                        palabrasUnicas.count - 64)) - 1
        func contieneTodas(_ todo: String) -> Bool {
            contieneTodas(todo, "", "", "", "")
        }
        // Por partes sin concatenar (r153-07.2):
        // el «todo» de cada fila del índice y de
        // cada entrada del feed (5 000) se
        // construía copiando título, sección,
        // grupo, claves y conteo/detalle en cada
        // tecla para buscar dentro. Las partes
        // se unían con espacios y ninguna
        // palabra trae blanco (plano + split),
        // así que ninguna casa a caballo de la
        // unión: buscar en cada parte, con el
        // autómata reiniciado entre partes, da
        // el mismo veredicto.
        // Cinco partes sin array (r154-07.2):
        // el literal [titulo, …] asignaba un
        // array de cinco cadenas por fila del
        // índice y por entrada del feed
        // (5 000) en cada tecla, y reduce
        // recorría las partes otra vez. Las
        // partes vacías de relleno no casan
        // ninguna palabra (ninguna es vacía)
        // ni alimentan el autómata.
        func contieneTodas(_ p0: String, _ p1: String,
                           _ p2: String, _ p3: String,
                           _ p4: String) -> Bool {
            if palabrasUnicas.count == 1 {
                let palabra = palabrasUnicas[0]
                return p0.contains(palabra)
                    || p1.contains(palabra)
                    || p2.contains(palabra)
                    || p3.contains(palabra)
                    || p4.contains(palabra)
            }
            // Suma acotada (r174-07.1): los
            // utf8.count sumaban las cinco
            // partes enteras (conteo de
            // informes de ~2,6 MB, detalle de
            // 5 000 entradas del feed) en cada
            // tecla solo para elegir camino;
            // basta parar al pasar de 4096.
            // Mismo camino y mismo veredicto.
            // Presupuesto decreciente (r175-07.8):
            // la suma de r174 contaba el prefijo
            // de las cinco partes aunque la
            // primera ya pasara de 4096 sola.
            // Mismo camino: la suma acotada pasa
            // de 4096 exactamente cuando la real.
            var sumaPartes = 0
            if palabrasUnicas.count < 8 {
                sumaPartes = p0.utf8.prefix(4097).count
                if sumaPartes <= 4096 {
                    sumaPartes += p1.utf8
                        .prefix(4097 - sumaPartes).count
                }
                if sumaPartes <= 4096 {
                    sumaPartes += p2.utf8
                        .prefix(4097 - sumaPartes).count
                }
                if sumaPartes <= 4096 {
                    sumaPartes += p3.utf8
                        .prefix(4097 - sumaPartes).count
                }
                if sumaPartes <= 4096 {
                    sumaPartes += p4.utf8
                        .prefix(4097 - sumaPartes).count
                }
            }
            if palabrasUnicas.count < 8,
               sumaPartes <= 4096 {
                // Por índices (r203-07.9):
                // allSatisfy copiaba cada palabra
                // única por fila juzgada y tecla.
                for indicePalabra
                    in palabrasUnicas.indices
                where !(p0.contains(
                            palabrasUnicas[indicePalabra])
                        || p1.contains(
                            palabrasUnicas[indicePalabra])
                        || p2.contains(
                            palabrasUnicas[indicePalabra])
                        || p3.contains(
                            palabrasUnicas[indicePalabra])
                        || p4.contains(
                            palabrasUnicas[indicePalabra])) {
                    return false
                }
                return true
            }
            // Red por si el plegado partiera la
            // consulta en más palabras de las que
            // caben en las dos máscaras.
            if palabrasUnicas.count > 128 {
                // Por índices (r203-07.9):
                // allSatisfy copiaba cada palabra
                // única por fila juzgada y tecla.
                for indicePalabra
                    in palabrasUnicas.indices
                where !(p0.contains(
                            palabrasUnicas[indicePalabra])
                        || p1.contains(
                            palabrasUnicas[indicePalabra])
                        || p2.contains(
                            palabrasUnicas[indicePalabra])
                        || p3.contains(
                            palabrasUnicas[indicePalabra])
                        || p4.contains(
                            palabrasUnicas[indicePalabra])) {
                    return false
                }
                return true
            }
            var estado = 0
            var baja: UInt64 = 0
            var alta: UInt64 = 0
            func alimenta(_ parte: String) -> Bool {
                estado = 0
                for caracter in parte {
                    // Un hash por carácter
                    // (r196-07.2): el while y la
                    // asignación hasheaban el
                    // mismo grafema dos veces
                    // sobre textos de ~2,6 MB.
                    var siguiente =
                        nodos[estado].hijos[caracter]
                    while siguiente == nil, estado != 0 {
                        estado = nodos[estado].fallo
                        siguiente =
                            nodos[estado].hijos[caracter]
                    }
                    estado = siguiente ?? 0
                    baja |= nodos[estado].salidaBaja
                    alta |= nodos[estado].salidaAlta
                    if baja == objetivoBaja,
                       alta == objetivoAlta {
                        return true
                    }
                }
                return false
            }
            return alimenta(p0) || alimenta(p1)
                || alimenta(p2) || alimenta(p3)
                || alimenta(p4)
        }
        // Conteos de solo dígitos (r146-07.3):
        // Almacenamiento/Kits/Juegos encontrados
        // filtraban la biblioteca (10 000) y
        // stataban los 1 000 kits registrados en
        // cada tecla, aunque ninguna palabra con
        // letra puede estar dentro de un número:
        // sin palabra de dígitos ASCII el conteo
        // no puede hacer casar la fila y no se
        // calcula. Con dígitos se calcula igual.
        // Sobre las únicas (r157-07.8):
        // la consulta puede repetir la
        // misma palabra con letras
        // decenas de veces y cada una
        // se juzgaba entera por tecla.
        // Por bytes (r195-07.7): isASCII e
        // isNumber por grafema; una palabra
        // de dígitos ASCII es bytes 0-9 y
        // no vacía, como allSatisfy.
        // Por índices (r201-07.9): contains
        // copiaba cada palabra única por
        // tecla para mirar sus bytes.
        var hayPalabraDigitos = false
        for indicePalabra in palabrasUnicas.indices
        where !palabrasUnicas[indicePalabra].isEmpty
            && palabrasUnicas[indicePalabra].utf8
                .allSatisfy({
                    $0 >= 48 && $0 <= 57
                }) {
            hayPalabraDigitos = true
            break
        }
        func planoEstatico(_ texto: String) -> String {
            Self.cerrojoPlano.lock()
            let cacheado = Self.cachePlano[texto]
            Self.cerrojoPlano.unlock()
            if let cacheado { return cacheado }
            let plegado = plano(texto)
            Self.cerrojoPlano.lock()
            if Self.cachePlano.count < 1024 {
                Self.cachePlano[texto] = plegado
            }
            Self.cerrojoPlano.unlock()
            return plegado
        }
        func planoFeed(_ texto: String) -> String {
            // Tope por prefijo (r174-07.2):
            // utf8.count recorría el texto
            // entero (nombre/detalle de 5 000
            // entradas) en cada tecla solo
            // para mirar si cabía en la caché.
            guard texto.utf8.prefix(257).count <= 256 else {
                return plano(texto)
            }
            Self.cerrojoPlanoFeed.lock()
            let cacheado = Self.cachePlanoFeed[texto]
            Self.cerrojoPlanoFeed.unlock()
            if let cacheado { return cacheado }
            let plegado = plano(texto)
            Self.cerrojoPlanoFeed.lock()
            if Self.cachePlanoFeed.count < 8192 {
                Self.cachePlanoFeed[texto] = plegado
            }
            Self.cerrojoPlanoFeed.unlock()
            return plegado
        }
        // Conteo dinámico grande cacheado en una
        // entrada (r145-07.3): comparar la clave
        // cuesta una pasada, plegarla costaba el
        // folding y el mapa por grafema enteros
        // en cada tecla. Lo pequeño no se cachea:
        // cambia con la hora/el estado y plegarlo
        // es barato.
        func planoDinamico(_ texto: String) -> String {
            // Como planoFeed (r174-07.2): el
            // conteo de informes (~2,6 MB) se
            // contaba entero en cada tecla
            // solo para pasar de 8192.
            guard texto.utf8.prefix(8193).count > 8192 else {
                return plano(texto)
            }
            Self.cerrojoPlano.lock()
            let cacheado = Self.cachePlanoDinamico
            Self.cerrojoPlano.unlock()
            if let cacheado, cacheado.0 == texto {
                return cacheado.1
            }
            let plegado = plano(texto)
            Self.cerrojoPlano.lock()
            Self.cachePlanoDinamico = (texto, plegado)
            Self.cerrojoPlano.unlock()
            return plegado
        }
        let consulta = palabras.joined(separator: " ")
        var empiezan: [(String, String, Bool)] = []
        var enTitulo: [(String, String, Bool)] = []
        var resto: [(String, String, Bool)] = []
        Self.cerrojoPlanosIndice.lock()
        if Self.planosIndice == nil {
            Self.planosIndice = Self.indice.map { fila in
                (planoEstatico(fila.0),
                 planoEstatico(fila.1),
                 planoEstatico(Self.grupoDeFila(
                     fila.0, seccion: fila.1)),
                 planoEstatico(
                     Self.clavesBusquedaPorSeccion[
                         fila.0 + "|" + fila.1]
                         ?? Self.clavesBusqueda[fila.0]
                         ?? ""))
            }
        }
        let planosPorFila = Self.planosIndice ?? []
        Self.cerrojoPlanosIndice.unlock()
        for indiceFila in Self.indice.indices {
            // Sin ligaduras (r204-07.8):
            // fila y planosFila copiaban
            // las dos tuplas (seis cadenas)
            // por fila y tecla para leer
            // sus campos; se leen en el
            // sitio y la copia solo entra
            // en el resultado. Mismos
            // resultados y rangos.
            let titulo = planosPorFila[indiceFila].0
            // Título primero (r150-07.2): si el
            // título ya contiene todas las
            // palabras, la fila casa y su rango
            // es empiezan/enTitulo sin construir
            // el conteo dinámico ni el todo. El
            // conteo de «Mis informes» unía nombre
            // e informe de hasta 10 000 juegos
            // (~2,6 MB) y planoDinamico lo
            // comparaba entero en cada tecla,
            // también buscando «informes», que
            // ya casa por el título.
            if titulo.hasPrefix(consulta) {
                empiezan.append(
                    (Self.indice[indiceFila].0,
                     Self.indice[indiceFila].1,
                     false))
                continue
            }
            if contieneTodas(titulo) {
                enTitulo.append(
                    (Self.indice[indiceFila].0,
                     Self.indice[indiceFila].1,
                     false))
                continue
            }
            // Conteos reales de la fila (r112-07.10):
            // «Juegos con perfil (282)» era un número
            // fijo en las claves y buscar el conteo
            // que la fila enseña no la encontraba, ni
            // el de Usuarios/Miis/amiibo/informes.
            func conteoDinamico() -> String {
            var conteo = ""
            switch Self.indice[indiceFila].0 {
            case "Juegos con perfil":
                conteo = "(\(numeroEspanol(tienda.catalogoCompleto.count))) \(tienda.catalogoCompleto.count)"
            case "Usuarios":
                conteo = "(\(numeroEspanol(tienda.superficie.usuarios.count))) \(tienda.superficie.usuarios.count)"
            case "Miis":
                conteo = "(\(numeroEspanol(tienda.superficie.miis.count))) \(tienda.superficie.miis.count)"
            case "Colección amiibo":
                conteo = "(\(numeroEspanol(tienda.superficie.amiibos.count))) \(tienda.superficie.amiibos.count)"
            case "Mis informes":
                // Nombres e informes de dentro
                // (r117-07.8): buscar el juego o su
                // informe no llevaba a la fila.
                // Una sola filtración (r136-07.3):
                // conteo y nombres recorrían la
                // biblioteca dos veces por tecla.
                // Una pasada sin array intermedio
                // (r148-07.2): la filtración copiaba
                // hasta 10 000 juegos y map/joined
                // construía miles de cadenas (~2,6 MB)
                // en cada tecla para el mismo texto.
                // Cacheado por generación
                // (r184-07.1): la unión se
                // reconstruía entera en cada
                // tecla. Mismo texto.
                conteo = tienda
                    .textoInformesBusqueda
            // Los conteos con sustantivo de estas
            // filas (r113-07.3): «3 listos»,
            // «2 importados» y el número de Juegos
            // encontrados no encontraban su fila,
            // gemelos de los de r112-07.10.
            case "Almacenamiento":
                // Listos cacheados por
                // generación (r183-07.10): el
                // reduce recorría la
                // biblioteca (10 000) en cada
                // tecla con dígitos. Mismo
                // conteo.
                // Con miles y sin ellos
                // (r260-07.5), como los conteos
                // de r257-07.4: la fila enseña
                // «10.000 listos» y buscarlo no
                // la encontraba.
                conteo = hayPalabraDigitos
                    ? "\(numeroEspanol(tienda.listosBiblioteca)) \(tienda.listosBiblioteca)"
                    : ""
            case "Kits de construcción":
                if hayPalabraDigitos {
                    let importados = tienda.ajustes
                        .kitsImportados.reduce(0) {
                            $0 + (existeKitRegistrado($1)
                                  ? 1 : 0)
                        }
                    conteo = "\(numeroEspanol(importados)) \(importados)"
                }
            case "Juegos encontrados":
                conteo = hayPalabraDigitos
                    ? "\(numeroEspanol(juegosEncontrados(tienda))) \(juegosEncontrados(tienda))" : ""
            // Valores dinámicos que la fila enseña
            // (r114-07.1): el nombre de la carpeta/
            // claves/firmware elegido y el tiempo
            // jugado no encontraban su fila buscando
            // lo que se ve, como los conteos de
            // r112/r113.
            case "Carpeta de juegos":
                conteo = tienda.configuracion
                    .nombreCarpetaJuegos ?? ""
            case "Claves":
                conteo = tienda.configuracion
                    .nombreClaves ?? ""
            case "Firmware":
                conteo = tienda.configuracion
                    .nombreFirmware ?? ""
            case "Jugado":
                conteo = tiempoTotal ?? ""
            // % que el deslizador enseña (r115-07.3),
            // gemelo de r114-07.1: buscar «85» o
            // «Atenuación 40» no encontraba la fila
            // que enseña ese %.
            case "Tamaño de la imagen":
                conteo = "\(Int(TamanoImagen.normalizado(tienda.ajustes.tamanoPantalla) * 100)) %"
            case "Atenuación":
                let minima = TemaPeanuts
                    .atenuacionMinima(
                        fondo: tienda.ajustes
                            .temaFondoPersonalizado,
                        color: tienda.ajustes
                            .temaColorPersonalizado)
                conteo = "\(porcentajeAtenuacion(minima: minima)) %"
            // Valores de la sonda (r116-07.2),
            // gemelo de r115-07.3: tras pulsarla la
            // fila enseña «Sí»/«No» y tamaños, y
            // buscarlos no la encontraba; la
            // condición de r115-07.1 solo dice
            // cuándo aparece la fila.
            case "JIT ejecutable":
                conteo = resultadoSonda.map {
                    $0.jitEjecutable ? "Sí" : "No" } ?? ""
            case "Arena del loader":
                conteo = resultadoSonda.map {
                    $0.arenaOK ? "Sí" : "No" } ?? ""
            case "Resellado tras ejecutar":
                conteo = resultadoSonda.map {
                    $0.reselladoOK ? "Sí" : "No" } ?? ""
            case "Alias escribible (vm_remap)":
                conteo = resultadoSonda.map {
                    $0.aliasRW ? "Sí" : "No" } ?? ""
            case "Alias de página RX":
                conteo = resultadoSonda.map {
                    $0.aliasRxRW ? "Sí" : "No" } ?? ""
            case "Memoria disponible":
                conteo = resultadoSonda.map {
                    Self.megas($0.memoriaDisponible)
                } ?? ""
            case "Huella física":
                conteo = resultadoSonda.map {
                    Self.megas($0.huellaFisica) } ?? ""
            case "Techo aproximado":
                conteo = resultadoSonda.map {
                    Self.megas($0.techoAproximado)
                } ?? ""
            // Caducidad de la firma (r116-07.3): la
            // nota bajo Versión enseña «Caduca el …
            // (quedan N días)» o «perfil embebido»
            // y buscarlo no llevaba a la fila.
            case "Versión":
                conteo = textoFirma
            // Estado del feed (r117-07.1), gemelo
            // de r116-07.1/07.3: la nota con la
            // fecha de la lista, la última búsqueda
            // y el último error se ve en App y
            // buscarla no llevaba a la fila.
            case "Buscar kits ahora":
                conteo = (textoEstadoFeed(feedKits)
                          ?? "")
                    + " " + (feedKits?.error ?? "")
            // Valores/notas dinámicas que faltaban
            // (r117-07.2): la fecha concreta, el
            // idioma resuelto del teléfono, la
            // descripción del tema y la línea de
            // Experiencia suave se ven y no se
            // encontraban buscando lo que dicen.
            case "Fecha y hora":
                // Como se ve en el DatePicker
                // (r118-07.1), gemelo de
                // r117-07.2: el valor crudo
                // «2026-12-30T01:25» no casaba
                // con buscar «30 dic» o
                // «diciembre», que es lo que
                // la fila enseña en es_ES.
                conteo = tienda.ajustes
                    .horaDelDiaGlobal + " "
                    + (HoraConsola.fecha(
                        de: tienda.ajustes
                            .horaDelDiaGlobal)
                       .map {
                           Self.fechaLegible($0,
                                             conHora: true)
                       } ?? "")
            // Error/aviso del escaneo
            // (r118-07.2), gemelo de
            // r117-07.1: SenalEscaneo los
            // enseña bajo «Volver a
            // escanear» y buscarlos no
            // llevaba a la fila.
            case "Volver a escanear":
                conteo = (tienda.escaneando
                          ? "Escaneando tu "
                              + "carpeta de juegos "
                          : "")
                    + (tienda.errorEscaneo ?? "")
                    + " "
                    + (tienda.avisoEscaneo ?? "")
            case "Idioma de la consola":
                // Lo que la fila enseña (r257-07.5):
                // con un idioma fijo se buscaba por
                // el resuelto del teléfono, que no
                // manda, y no por el fijo que se ve.
                conteo = tienda.ajustes.idiomaConsola
                    == "Idioma del teléfono"
                    ? CatalogoInterruptores
                        .etiquetaTelefono
                    : IdiomasConsola.nombre(
                        tienda.ajustes.idiomaConsola)
                        + " "
                        + tienda.ajustes.idiomaConsola
            case "Tema":
                conteo = TemaPeanuts.descripcion(
                    TemaPeanuts.nombreVisible(
                        tienda.ajustes))
            case "Experiencia suave":
                conteo = lineaSuave
            // Texto de la sonda (r117-07.8): la
            // nota bajo sus filas no se encontraba
            // buscando lo que dice.
            case "Sonda JIT y memoria":
                conteo = resultadoSonda?.texto ?? ""
            default:
                conteo = ""
            }
            return conteo
            }
            // Lo estático primero
            // (r182-07.4): el conteo
            // dinámico se construía antes
            // de juzgar título/sección/
            // grupo/claves —«Mis informes»
            // une nombre e informe de
            // hasta 10 000 juegos,
            // «Kits de construcción» stat-a
            // 1 000 kits y «Almacenamiento»
            // reduce la biblioteca— en
            // cada tecla, también cuando
            // lo estático ya contiene
            // todas las palabras. Solo se
            // construye si aún falta
            // alguna; mismos resultados y
            // mismo rango resto.
            if contieneTodas(
                titulo,
                planosPorFila[indiceFila].1,
                planosPorFila[indiceFila].2,
                planosPorFila[indiceFila].3,
                "") {
                resto.append(
                    (Self.indice[indiceFila].0,
                     Self.indice[indiceFila].1,
                     false))
                continue
            }
            guard Self.conConteoPorFila[indiceFila]
            else { continue }
            let conteo = conteoDinamico()
            // Sin concatenar (r153-07.2, arriba).
            guard contieneTodas(
                titulo,
                planosPorFila[indiceFila].1,
                planosPorFila[indiceFila].2,
                // La de su seccion si el titulo
                // se repite (r139-07.1), ya en
                // planosPorFila.3 (r172-07.5).
                planosPorFila[indiceFila].3,
                // Plegado como el resto (r114-07.1):
                // el conteo era solo dígitos, pero el
                // nombre dinámico con acentos no
                // casaba con la consulta plegada.
                planoDinamico(conteo))
            else { continue }
            // Ni prefijo ni título entero
            // (r150-07.2, arriba): casa por el
            // resto y va a resto, como antes.
            resto.append(
                (Self.indice[indiceFila].0,
                 Self.indice[indiceFila].1,
                 false))
        }
        // Filas del feed (r116-07.1): el nombre del
        // kit, su nivel («oficial»/«de confianza»/
        // «sin firmar») y su botón («Actualizar»/
        // «Descargar e instalar»/«Instalado»/«No
        // disponible») se ven en App y no estaban
        // en el índice ni en el valor dinámico.
        if let feed = feedKits {
            // Registrados indexados una vez
            // (r145-07.2, ayudante compartido con
            // la lista visible en r146-07.1), y
            // solo si alguna entrada los pide
            // (r170-07.8): el índice de hasta
            // 1 000 kits registrados y la base
            // del jugador se construían en cada
            // tecla aunque el título de las
            // 5 000 entradas ya casara entero.
            var veredictos: VeredictosKitsFeed?
            var baseJugador: (anfitrion: String?,
                              puerto: Int?)?
            // Por índices (r195-07.6): cada
            // entrada se copiaba entera por
            // tecla (5 000) para leer nombre
            // y title ID; la copia solo hace
            // falta si llega a veredicto o
            // detalle. Mismos resultados.
            for indiceEntrada in feed.entradas.indices {
                let nombreEntrada =
                    feed.entradas[indiceEntrada].nombre
                let titulo = planoFeed(nombreEntrada)
                // Título primero (r150-07.2), como
                // en el índice: detalle y botón se
                // construían y plegaban por entrada
                // (5 000) y tecla aunque el nombre
                // ya casara entero.
                if titulo.hasPrefix(consulta) {
                    empiezan.append(
                        (nombreEntrada, "App", true))
                    continue
                }
                if contieneTodas(titulo) {
                    enTitulo.append(
                        (nombreEntrada, "App", true))
                    continue
                }
                // Lo barato primero
                // (r190-08.6): detalle, botón y
                // sus plegados se montaban por
                // entrada y tecla (5 000)
                // aunque título, texto fijo y
                // title ID ya contuvieran todas
                // las palabras (buscar por ID).
                // Los argumentos de
                // contieneTodas se evalúan
                // antes de juzgar; con esta
                // pasada previa el detalle solo
                // se monta si aún falta alguna.
                // Mismo resto y mismo orden.
                let tituloIDPlano =
                    planoFeed(feed.entradas[indiceEntrada].titleID)
                if contieneTodas(
                    titulo,
                    "app para tus juegos kit",
                    tituloIDPlano, "", "") {
                    resto.append(
                        (nombreEntrada, "App", true))
                    continue
                }
                if veredictos == nil {
                    veredictos = veredictosKitsFeed()
                }
                if baseJugador == nil {
                    baseJugador = baseJugadorFeed()
                }
                let veredicto =
                    veredictos?.veredicto(
                        feed.entradas[indiceEntrada])
                    ?? (yaInstalado: false,
                        hayRegistrado: false)
                let yaInstalado = veredicto.yaInstalado
                let hayRegistrado =
                    veredicto.hayRegistrado
                // El title ID también
                // (r118-07.10): la fila enseña
                // el nombre y buscar el kit
                // por su ID no lo encontraba.
                // Sin concatenar y con el plegado
                // cacheado (r153-07.2): detalle y
                // botón se plegaban con plano() sin
                // caché por entrada (5 000) y tecla;
                // planoFeed cachea por texto (tope
                // 256, como el nombre) y el mismo
                // detalle/botón se repite entre
                // entradas y teclas.
                guard contieneTodas(
                    titulo,
                    "app para tus juegos kit",
                    tituloIDPlano,
                    planoFeed(detalleKitFeed(
                        feed.entradas[indiceEntrada],
                        firmaVerificada:
                            feed.firmaVerificada,
                        yaInstalado: yaInstalado,
                        hayRegistrado: hayRegistrado,
                        baseJugador: baseJugador)),
                    planoFeed(
                        textoBotonKitFeed(
                            feed.entradas[indiceEntrada],
                            yaInstalado: yaInstalado,
                            hayRegistrado: hayRegistrado))
                else { continue }
                resto.append(
                    (nombreEntrada, "App", true))
            }
        }
        // Sin concatenar (r157-07.7):
        // las dos sumas copiaban las
        // listas ya recogidas (miles
        // con el feed) por tecla.
        empiezan.append(contentsOf: enTitulo)
        empiezan.append(contentsOf: resto)
        return empiezan
    }

    /// Qué hay que encender para ver una fila que
    /// ahora no sale en su sección (r114-07.6), o nil
    /// si la fila se ve tal cual.
    private func condicionFila(_ titulo: String)
        -> String? {
        // La mínima de Atenuación se calcula solo
        // en su caso (r134-07.1): condicionFila se
        // llama dos veces por resultado (subtítulo
        // y pista) y atenuacionMinima recorre hasta
        // 96 pasos de contraste con pow() en cada
        // llamada, también para filas ajenas.
        switch titulo {
        // Filas apagadas (r140-07.1): el resultado
        // llevaba a la sección y el botón estaba en
        // gris sin que el subtítulo dijera por qué,
        // como ya dicen su etiqueta y su nota.
        case "Volver a escanear"
            where !tienda.configuracion.carpetaElegida:
            return "apagado hasta elegir tu carpeta "
                + "de juegos en la configuración inicial"
        case "Volver a escanear" where tienda.escaneando:
            return "apagado mientras se escanea"
        case "Configuración inicial (carpetas, claves, firmware)",
             "Cambiar en la configuración inicial"
            where reabrirBloqueado:
            return "apagado mientras "
                + motivoReabrirBloqueado
        case "Kits por adelantado" where !buscarKitsFeed:
            return "solo con «Buscar kits nuevos» encendido"
        case "Usar datos móviles"
            where !buscarKitsFeed
                && !companionsAutomaticos:
            return "solo con kits o companions automáticos"
        case "Fecha y hora"
            where !HoraConsola.esConcreta(
                tienda.ajustes.horaDelDiaGlobal):
            return "solo con una fecha concreta en Hora del día"
        case "Gráfico de fotogramas", "1 % más bajo",
             "Estado térmico", "Batería", "RAM"
            where tienda.ajustes.overlay
                != "Personalizado":
            return "solo con Superposición Personalizado"
        case "Fondo", "Color de fondo", "Atenuación",
             "Acento"
            where tienda.ajustes.tema != "Personalizado":
            return "solo con el tema Personalizado"
        // Mínima de Atenuación (r116-07.6): con el
        // tema Personalizado la fila enseña el %
        // pero sin deslizador si la mínima llega
        // al tope, y el resultado no lo avisaba.
        case "Atenuación"
            where TemaPeanuts.atenuacionMinima(
                fondo: tienda.ajustes
                    .temaFondoPersonalizado,
                color: tienda.ajustes
                    .temaColorPersonalizado) >= 0.95:
            return "sin deslizador: la atenuación "
                + "mínima ya está en el tope"
        // Las dos «Pantalla de inicio» (r116-07.6):
        // el interruptor de Experiencia suave no
        // está si está apagada y solo se ve el
        // selector homónimo, sin que el resultado
        // lo dijera.
        case "Pantalla de inicio"
            where !tienda.ajustes.experienciaSuave:
            return "el interruptor, solo con "
                + "Experiencia suave encendida; "
                + "el selector se ve siempre"
        case "Aviso de preparación de gráficos",
             "Aviso del driver de gráficos"
            where !tienda.ajustes.experienciaSuave:
            return "solo con Experiencia suave encendida"
        case "Jugado", "Tiempo jugado"
            // Sin sumar la biblioteca
            // (r158-07.3): tiempoTotal la
            // recorría entera (10 000) por
            // fila Jugado y render/tecla
            // solo para saber si es nil;
            // basta un tiempo > 0 y para
            // en el primero. Los tiempos
            // guardados van acotados a >= 0
            // al decodificar.
            // Del resumen cacheado
            // (r184-07.4): el contains
            // escaneaba los hasta 10 000
            // juegos por resultado y
            // render/tecla si ninguno
            // tenía tiempo. Mismo veredicto.
            where tienda
                .juegosConTiempoBiblioteca == 0:
            return "cuando hayas jugado"
        // Filas de la sonda (r115-07.1), gemelo de
        // r114-07.6 en las que faltaban: llevaban a
        // Ayuda y la fila no estaba hasta pulsar el
        // botón, sin que el resultado lo dijera.
        case "JIT ejecutable", "Arena del loader",
             "Resellado tras ejecutar",
             "Alias escribible (vm_remap)",
             "Alias de página RX", "Memoria disponible",
             "Huella física", "Techo aproximado",
             "Compartir resultado de la sonda"
            where resultadoSonda == nil:
            return "tras pulsar «Sonda JIT y memoria»"
        case "Cancelar búsqueda", "Buscando kits…"
            where !trabajoKits.buscando:
            return "mientras se buscan kits"
        // Filas que no están en su sección tal
        // cual (r117-07.7), gemelo de r114-07.6:
        // el botón dice «Buscando…» mientras
        // busca, el editor y el picker de amiibo
        // viven dentro de otra fila y
        // «Companions» no es una fila de App.
        case "Buscar kits ahora"
            where trabajoKits.buscando:
            return "mientras se buscan kits, el "
                + "botón dice «Buscando…»"
        case "Editor táctil", "Disposición táctil":
            return "dentro de «Mando en pantalla "
                + "(disposición global)»"
        case "Cuando un juego busca un amiibo":
            return "dentro de Colección amiibo"
        case "Companions":
            return "se instalan desde archivo en "
                + "la página de cada juego, en "
                + "Pantalla compañera"
        // Alias sin fila propia
        // (r118-07.6), gemelo de
        // r117-07.7: el resultado
        // llevaba a Pantallas/Usuarios
        // y ninguna fila se llama así.
        case "Tamaño de la imagen":
            return "el deslizador «Tamaño»"
        // Títulos reales con conteo o
        // paréntesis (r119-07.9),
        // gemelo de r118-07.6: el
        // resultado decía «Usuarios» y
        // la fila dice «Usuarios (2)».
        case "Usuarios", "Miis",
             "Colección amiibo",
             "Mis informes",
             "Juegos con perfil":
            return "la fila lleva su conteo "
                + "entre paréntesis"
        case "Mando en pantalla":
            return "la fila dice «Mando en "
                + "pantalla (disposición "
                + "global)»"
        case "Avanzado":
            return "la fila dice «Avanzado "
                + "(interruptores DM_)»"
        case "Claves":
            return "la fila dice «Claves "
                + "(prod.keys)»"
        case "Kits de construcción":
            return "la fila dice «Kits de "
                + "construcción (.pnk)»"
        // Títulos reales que faltaban
        // (r120-07.9), gemelo de
        // r119-07.9: la fila dice
        // «Importar tema…» y
        // «Configuración inicial
        // (carpetas, claves, firmware)»,
        // y «Interruptores DM_» no es
        // fila, vive dentro de Avanzado.
        case "Importar tema":
            return "la fila dice «Importar tema…»"
        // Opciones que el picker no
        // enseña (r121-07.10), gemelo
        // de r120-07.9: buscar
        // «invierno»/«rellenar» lleva a
        // la fila y esa opción no está
        // en su picker.
        case "Tema"
            where !tienda.ajustes
                .temaInviernoDesbloqueado:
            return "«Invierno» solo sale "
                + "si está desbloqueado"
        case "Forma"
            where tienda.ajustes.formaPantalla
                != "Rellenar":
            return "«Rellenar» solo sale "
                + "si ya estaba guardado"
        // Opciones por juego que el
        // picker global no enseña
        // (r122-07.10), gemelo de
        // r121-07.10: buscar «40»
        // llevaba aquí y esa opción
        // solo sale por juego.
        case "Límite de fps":
            return "40, 45, 90 y 120 solo "
                + "se eligen por juego"
        default:
            return nil
        }
    }

    /// % de atenuación enseñado (r123-07.1): un
    /// valor guardado NaN/infinito llegaba a
    /// Int(...) y cerraba la app al abrir
    /// Ajustes o buscar; la decodificación acota
    /// con min/max y NaN los atraviesa. Fuera de
    /// finito manda la mínima, como el deslizador.
    private func valorAtenuacion(
        minima: Double) -> Double {
        let guardada = tienda.ajustes
            .temaAtenuacionPersonalizado
        // Al paso de 1 % del deslizador (r228-07.1):
        // una guardada fraccionaria (0,1234) enseñaba
        // 12 % y aplicaba 12,34 %, fuera de la rejilla
        // que el propio deslizador declara.
        return guardada.isFinite
            ? min(0.95, max(minima,
                (guardada * 100).rounded() / 100))
            : minima
    }

    private func porcentajeAtenuacion(
        minima: Double) -> Int {
        Int((valorAtenuacion(minima: minima)
             * 100).rounded())
    }

    private var novedades: some View {
        NavigationStack {
            List {
                Section("Peanuts Native 0.2.3-1") {
                    Text("Kits de construcción firmados (.pnk), menú en el juego nuevo y generación de fotogramas sin archivo extra en Android. Esta traducción a iOS sigue la v0.2.3-1, la última versión.")
                }
            }.temaFormulario()
            .navigationTitle("Novedades")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { mostrandoCambios = false }
                        .accessibilityHint("Cierra Novedades.")  // r128-07.10
                }
            }
        }
    }

    /// Botón de menú guardado, ya en las opciones del
    /// original: los valores inventados de la versión
    /// anterior leen como «Ambos», el defecto del original.
    private static func botonMenuValido(_ guardado: String) -> String {
        // Gemelo del decode (r226-07.4): en otra
        // caja ASCII es la misma elección.
        switch opcionValida(
            guardado,
            en: ["Inicio del mando", "Home del mando",
                 "− y + mantenidos", "Apagado"],
            defecto: "Ambos (como el original)") {
        case "Inicio del mando", "Home del mando":
            return "Inicio del mando"
        case let canonico:
            return canonico
        }
    }

    private func nota(_ texto: String) -> some View {
        // texto2 del tema, no .secondary del sistema
        // (r137-07.1): el secundario claro da ~3,4:1
        // en caption sobre la tarjeta clara y el
        // texto tranquilo del tema, ≥5,57:1 en todos.
        // Igual en los otros 7 captions de Ajustes.
        Text(texto).font(.caption).foregroundStyle(tema.texto2)
    }

    // MARK: Kits del feed: descargar e instalar con permiso

    /// Una fila del feed con su botón, como la fila del original
    /// (Get/Update): el botón solo abre el diálogo de permiso; sin
    /// ese sí no se descarga nada, y un kit ya instalado o que pide
    /// una app más nueva no ofrece descarga.
    /// Anfitrión/puerto de la base del jugador, leídos
    /// una vez por lista o búsqueda (r147-07.1):
    /// direccionKitValida releía FeedKits.urlBase
    /// —preferencia, recorte, esBaseValida con su
    /// URL y su urlValida— por entrada y tecla
    /// (5 000 en el buscador, dos veces por fila
    /// visible entre detalle y puede-descargar).
    private func baseJugadorFeed()
        -> (anfitrion: String?, puerto: Int?) {
        let base = URL(string: FeedKits.urlBase)
        return (base?.host, base?.port)
    }

    private func filaKitFeed(
        _ entrada: FeedKits.Entrada,
        firmaVerificada: Bool,
        yaInstalado: Bool? = nil,
        hayRegistrado: Bool? = nil,
        baseJugador: (anfitrion: String?,
                      puerto: Int?)? = nil,
        tema: TemaPeanuts? = nil)
        -> some View {
        // Tema del llamador (r159-07.5): la
        // fila lo releía (cerrojo y
        // comparaciones de efectivo()) por
        // entrada del feed, hasta 5 000 por
        // render de App.
        let tema = tema ?? self.tema
        // Una sola pasada por render (r135-07.1) y
        // veredictos indexados una vez para toda
        // la lista (r146-07.1): sin ellos detalle,
        // botón y puede-descargar recorrían
        // kitsImportados (hasta 1.000) por fila.
        let detalle = detalleKitFeed(
            entrada, firmaVerificada: firmaVerificada,
            yaInstalado: yaInstalado,
            hayRegistrado: hayRegistrado,
            baseJugador: baseJugador)
        let textoBoton = textoBotonKitFeed(
            entrada, yaInstalado: yaInstalado,
            hayRegistrado: hayRegistrado)
        let puedeDescargar = puedeDescargarKitFeed(
            entrada, firmaVerificada: firmaVerificada,
            yaInstalado: yaInstalado,
            hayRegistrado: hayRegistrado,
            baseJugador: baseJugador)
        // En columna en tamanos accesibles
        // (r248-08.1): nombre, detalle y
        // «Descargar e instalar» en una fila
        // se aplastaban/recortaban justo a
        // quien mas grande lee; en el resto,
        // la fila de siempre.
        let disposicion = tamanoTexto
            .isAccessibilitySize
            ? AnyLayout(VStackLayout(
                alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout())
        return disposicion {
            VStack(alignment: .leading, spacing: 2) {
                Text(entrada.nombre)
                Text(detalle)
                    .font(.caption).foregroundStyle(tema.texto2)
            }
            // Una parada (r262-08.5): nombre y
            // detalle eran dos sueltas antes del
            // botón, que ya los repite en su
            // etiqueta; con hasta miles de kits
            // en la lista, recorrerla costaba el
            // triple por fila.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                entrada.nombre + ". " + detalle)
            if !tamanoTexto.isAccessibilitySize {
                Spacer()
            }
            if trabajoKits.instalando == entrada.titleID {
                ProgressView()
                    // Con el kit (r110-07.6), como el
                    // botón y el cancelar de r109-07.7.
                    .accessibilityLabel(
                        (trabajoKits.descargandoKit
                            ? "Descargando el kit de "
                            : "Instalando el kit de ")
                            + entrada.nombre)
                    .accessibilityFocused(
                        $focoKits,
                        equals: "progreso-kit-"
                            + entrada.titleID)
                if trabajoKits.descargandoKit {
                    Button("Cancelar") {
                        trabajoKits.tareaDescargaKit?
                            .cancel()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    // Con el kit (r109-07.7): en el rotor
                    // de VoiceOver todos los «Cancelar»/
                    // «Descargar e instalar» eran iguales.
                    .accessibilityLabel(
                        "Cancelar la descarga de "
                            + entrada.nombre)
                    // Pista (r128-07.7), gemelo de
                    // r127-07.6.
                    .accessibilityHint(
                        "Para solo la descarga de "
                            + entrada.nombre
                            + "; no cancela las demás.")
                    .accessibilityFocused(
                        $focoKits,
                        equals: "cancelar-kit-"
                            + entrada.titleID)
                }
            }
            Button(textoBoton) { kitPendiente = entrada }
                // Objetivo 44 pt (r91): dentro del HStack
                // de la fila, el toque era solo el texto.
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                // Apagado con su motivo
                // (r117-07.5), como r116-07.7: el
                // motivo va en el detalle de al lado
                // y la parada del botón en VoiceOver
                // era solo su título en gris.
                .accessibilityLabel(
                    textoBoton
                        + ": " + entrada.nombre
                        + (puedeDescargar
                           ? ""
                           : ". " + detalle))
                .disabled(!puedeDescargar)
                // Pista (r128-07.7): el botón solo
                // abre el diálogo de permiso; sin
                // ese sí no se descarga nada.
                .accessibilityHint(
                    puedeDescargar
                        ? "Abre el diálogo de permiso de "
                            + entrada.nombre
                            + "; todavía no descarga nada."
                        : detalle)
                // Mientras trabaja, el progreso ya se
                // anuncia con el kit (r111-07.8): este
                // botón apagado «Descargando…» era una
                // segunda parada igual en VoiceOver.
                .accessibilityHidden(
                    trabajoKits.instalando
                        == entrada.titleID)
                .accessibilityFocused(
                    $focoKits,
                    equals: "kit-" + entrada.titleID)
        }
    }

    /// Fecha de la lista, última búsqueda y último
    /// error guardado (r115-07.10), o nil si no hay
    /// nada que enseñar. El error que ya enseña la
    /// instantánea no se repite.
    private func textoEstadoFeed(
        _ feed: FeedKits.Instantanea?) -> String? {
        var partes: [String] = []
        if let feed, !feed.generadoEl.isEmpty {
            // La misma gramática que acepta el feed
            // (r116-07.9): sin segundos, offset sin
            // dos puntos y «t»/«z» minúsculas
            // salían con la fecha cruda en vez de
            // en es_ES, porque aquí solo se parseaba
            // con ISO8601DateFormatter.
            let fecha = FeedKits.fechaFeed(
                feed.generadoEl)
            partes.append(
                "Lista del feed generada el "
                + (fecha.map {
                       Self.fechaLegible($0,
                                         conHora: true)
                   }
                   ?? textoSeguroAcotado(
                        feed.generadoEl, maximo: 64))
                + ".")
        }
        if let ultima = FeedKits.ultimaBusqueda {
            partes.append(
                "Última búsqueda: "
                + Self.fechaLegible(ultima,
                                    conHora: true)
                + ".")
        }
        if let error = FeedKits.ultimoError,
           error != feed?.error {
            // Saneado, no solo acotado (r116-07.9):
            // una preferencia restaurada con
            // bidi/Cf se pintaba disfrazada.
            partes.append(
                "Última búsqueda con error: "
                + KitsPnk.textoFicha(error,
                                     maximo: 512))
        }
        return partes.isEmpty
            ? nil : partes.joined(separator: " ")
    }

    /// Versión de kit enseñada sin la «v»
    /// inicial (r252-08.5): el feed puede traer
    /// «v1.2» en un kit y «1.1» en el instalado
    /// de al lado, y el detalle salía «kit v1.2 ·
    /// instalado 1.1», dos formatos para lo
    /// mismo. Solo se quita ante dígito, como al
    /// juzgarla (r249); el valor guardado y el
    /// que se compara no cambian.
    private static func versionVisibleKit(
        _ version: String) -> String {
        // Recortada y «v 1.2» sin la v (r257-08.3):
        // una versión de solo espacios salía
        // «kit    · oficial» y «v 1.2» junto a
        // «1.1», dos formatos para lo mismo.
        var texto = version.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let primero = texto.first,
           primero == "v" || primero == "V" {
            let resto = texto.dropFirst()
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
            if resto.first.map({
                $0.isASCII && $0.isNumber
            }) == true { // r255-08.1: dígito ASCII
                texto = resto
            }
        }
        return texto
    }

    /// Misma versión con otra grafía
    /// (r256-08.1): sin la «v» inicial y
    /// sin ceros finales de componente
    /// («1.2» = «v1.2.0»); lo que no es
    /// números y puntos solo casa
    /// idéntico ya sin «v».
    private static func versionesKitEquivalentes(
        _ a: String, _ b: String) -> Bool {
        func canonica(_ version: String) -> String {
            // Componentes numéricos sin ceros a la
            // izquierda (r257-08.3): «1.00»/«01.2»
            // instalada frente a «1»/«1.2» salía
            // dos veces la misma versión.
            // Prerelease/build igual que al
            // comparar (r260-08.4): el build no
            // distingue («1.2+build» = «1.2») y
            // el cero final del núcleo tampoco
            // ante prerelease («1.2.0-beta» =
            // «1.2-beta»); salían las dos.
            var visible = versionVisibleKit(version)
            if let mas = visible.firstIndex(of: "+"),
               visible.index(after: mas)
                   < visible.endIndex {
                visible = String(visible[..<mas])
            }
            var prerelease: String? = nil
            if let guion = visible.firstIndex(of: "-") {
                prerelease = visible[
                    visible.index(after: guion)...]
                    .split(separator: ".",
                           omittingEmptySubsequences: false)
                    .map { parte -> String in
                        guard !parte.isEmpty,
                              parte.allSatisfy({
                                  $0.isASCII && $0.isNumber
                              }) else {
                            return String(parte)
                        }
                        let sinCeros = parte.drop(
                            while: { $0 == "0" })
                        return sinCeros.isEmpty
                            ? "0" : String(sinCeros)
                    }
                    .joined(separator: ".")
                visible = String(visible[..<guion])
            }
            var partes = visible
                .split(separator: ".",
                       omittingEmptySubsequences: false)
                .map { parte -> String in
                    guard !parte.isEmpty,
                          parte.allSatisfy({
                              $0.isASCII && $0.isNumber
                          }) else { return String(parte) }
                    let sinCeros = parte.drop(
                        while: { $0 == "0" })
                    return sinCeros.isEmpty
                        ? "0" : String(sinCeros)
                }
            while partes.count > 1,
                  partes.last == "0" {
                partes.removeLast()
            }
            return partes.joined(separator: ".")
                + (prerelease.map { "-" + $0 } ?? "")
        }
        return canonica(a) == canonica(b)
    }

    private func detalleKitFeed(
        _ entrada: FeedKits.Entrada,
        firmaVerificada: Bool,
        yaInstalado: Bool? = nil,
        hayRegistrado: Bool? = nil,
        baseJugador: (anfitrion: String?,
                      puerto: Int?)? = nil) -> String {
        // Ya instalado manda sobre «necesita una app
        // más nueva» (r112-07.3): el botón decía
        // «Instalado» y el detalle, que necesita otra
        // app, como si no estuviera. Los veredictos
        // pueden venir ya calculados por el
        // buscador (r145-07.2); sin ellos se
        // calculan como siempre.
        // Detalle una vez (r189-07.8): las
        // dos ramas montaban el mismo nivel,
        // la misma interpolación y el mismo
        // tamaño formateado por fila y
        // render/tecla del feed (5 000). Se
        // monta antes de juzgar la rama;
        // mismo detalle en las dos.
        let nivel = entrada.nivelConfianza == 0 ? "oficial"
            : entrada.nivelConfianza == 1 ? "de confianza" : "sin firmar"
        var detalle = Self.versionVisibleKit(
                entrada.version).isEmpty
            ? nivel
            : "kit \(Self.versionVisibleKit(entrada.version)) · \(nivel)"
        if entrada.tamano > 0 {
            detalle += " · " + textoTamanoArchivo(entrada.tamano)
        }
        if let instalada = entrada.versionInstalada, !instalada.isEmpty,
           // Equivalente, no idéntica
           // (r256-08.1): «v1.2» instalada
           // frente a kit «1.2» (o «1.2.0»)
           // salía «kit 1.2 · instalado
           // 1.2», dos veces la misma.
           !Self.versionesKitEquivalentes(
               instalada, entrada.version) {
            detalle += " · instalado "
                + Self.versionVisibleKit(instalada)
        }
        if (yaInstalado ?? kitFeedYaInstalado(entrada))
            || (entrada.accion == "up_to_date"
                && (hayRegistrado
                    ?? hayKitRegistrado(entrada))) {
            return detalle
        }
        // En curso manda también sobre «necesita una
        // app más nueva» (r113-07.4): si la
        // instantánea se refrescaba así mientras este
        // kit bajaba, el botón decía «Descargando…»
        // y el detalle que necesita otra app, como
        // si no estuviera bajando (gemelo de
        // r112-07.3/07.9, que no cubrían esta rama).
        if trabajoKits.instalando == entrada.titleID {
            return detalle
        }
        if !entrada.usable || entrada.accion == "requires_newer_app"
            || entrada.accion == "incompatible_epoch" {
            // Versión vacía: sin «kit  ·» (r107-07.3),
            // como ya se omite el tamaño 0.
            let kitVersion = Self.versionVisibleKit(
                    entrada.version).isEmpty
                ? "kit"
                : "kit \(Self.versionVisibleKit(entrada.version))"
            return entrada.versionMinimaApp.map {
                "\(kitVersion) · necesita la app "
                    + "\(Self.versionVisibleKit($0)) o más nueva"
            } ?? "\(kitVersion) · necesita una app más nueva"
        }
        // Botón apagado con su motivo: sin firma del feed
        // verificada, sin dirección o sin huella, el botón
        // decía «Descargar e instalar» en gris y nada
        // explicaba por qué ni qué tocar para salir.
        // Y con otro kit en curso o esperando el sí
        // (r110-07.7), que apaga todas las filas.
        // Ya instalado o versión anterior (r111-07.4):
        // el motivo de otro kit/firma/dirección no es
        // por qué este botón está apagado.
        // Sin kit registrado no hay downgrade que
        // bloquear (r113-07.5): el .pnk borrado
        // dejaba la fila «Versión anterior» apagada
        // para siempre diciendo «es anterior al kit
        // ya instalado» sin kit instalado, como el
        // up_to_date de r109-07.5. Se ofrece bajar.
        if entrada.accion == "downgrade_blocked"
            && (hayRegistrado
                ?? hayKitRegistrado(entrada)) {
            return detalle
                + " · es anterior al kit ya instalado: "
                + "no se baja"
        }
        // El motivo que no se arregla esperando manda
        // sobre el transitorio (r114-07.2): con otro
        // kit en curso, una acción desconocida o un
        // tamaño imposible decían «espera a que
        // termine el otro kit», como si al terminar
        // se pudiera bajar, y el botón seguía
        // apagado por lo de antes.
        // Sin array literal por fila
        // (r189-07.8): contains construía la
        // lista de acciones por entrada.
        // Mismo motivo.
        if entrada.accion != "install"
            && entrada.accion != "update"
            && entrada.accion != "up_to_date"
            && entrada.accion != "downgrade_blocked" {
            // Acción desconocida (r108-08.13): botón
            // apagado con motivo, no install fingido.
            detalle += " · el feed pide una acción que "
                + "esta app no conoce: no se descarga"
        } else if entrada.tamano > Int64(FeedKits.maxKit) {
            // Declarado mayor que el tope (r107-08.17):
            // el botón se apaga con su motivo, no baja
            // 64 MiB para morir por tamaño que no casa.
            detalle += " · pasa de 64 MB, el tamaño "
                + "máximo de un kit"
        } else if !direccionKitValida(
                    entrada, baseJugador: baseJugador)
                    || !huellaKitValida(entrada) {
            detalle += " · el feed no trae una dirección "
                + "HTTPS válida o una huella válida "
                + "para bajarlo"
        } else if !firmaVerificada {
            detalle += " · firma del feed sin verificar: "
                + "busca kits de nuevo"
        } else if trabajoKits.esperandoSi {
            detalle += " · hay un kit esperando tu sí"
        } else if let enCurso = trabajoKits.instalando,
                  enCurso != entrada.titleID {
            detalle += " · espera a que termine el otro kit"
        } else if ImportarView.hayImportacionKitEnCurso {
            // Importación manual en curso
            // (r240-08.7): el botón salía encendido,
            // abría el diálogo de permiso y solo al
            // confirmar llegaba el «espera»; la
            // guarda de descargarKitDelFeed sigue
            // mandando si el estado cambia entre
            // el render y el sí.
            detalle += " · hay un kit importándose "
                + "a mano: espera a que termine"
        }
        return detalle
    }

    /// ¿El archivo de un registro sigue ahí? Sin esto
    /// (r109-07.5) un .pnk borrado contaba como
    /// «Instalado» y el botón quedaba apagado para
    /// siempre. El registro viejo solo-nombre se
    /// resuelve contra Application Support/kits, como
    /// en el constructor.
    private func existeKitRegistrado(_ registrada: String)
        -> Bool {
        // Archivo regular sin enlace (r110-07.2): una
        // carpeta con el nombre del .pnk contaba como
        // kit presente con fileExists y la fila quedaba
        // «Instalado» con el botón apagado.
        // lstat, no resourceValues (r152-07.1):
        // la fila de App lo paga por kit
        // registrado (hasta 1 000) en cada
        // render y el buscador con dígitos en
        // cada tecla; resourceValues creaba el
        // URL y el conjunto de claves por kit
        // y fm.urls se repetía por nombre
        // pelado que no existía. Un lstat dice
        // lo mismo: regular y no enlace (el
        // enlace tiene su propio tipo). Con
        // NUL la ruta C se cortaría y podría
        // dar por bueno otro archivo: fuera.
        func esArchivo(_ ruta: String) -> Bool {
            // Tope antes de escanear
            // (r191-08.2): una ruta
            // registrada de megas se
            // escaneaba entera buscando el
            // NUL (y luego la barra, y la
            // concatenación con soporte se
            // escaneaba otra vez) en cada
            // render, para un lstat que
            // con más de PATH_MAX bytes ya
            // falla. Mismo veredicto.
            guard !ruta.isEmpty,
                  ruta.utf8.prefix(1025).count <= 1024,
                  !ruta.utf8.contains(0)
            else { return false }
            // Como el constructor (r261-08.1):
            // solo elige .pnk de 1 byte a
            // 64 MiB; un registrado vacío,
            // enorme o sin extensión (estado
            // restaurado o archivo sustituido)
            // se enseñaba importado/instalado
            // y al construir no había kit.
            let cola = Array(ruta.utf8.suffix(4)).map {
                (65...90).contains($0) ? $0 + 32 : $0
            }
            guard cola == [46, 112, 110, 107]
            else { return false }
            var st = stat()
            return Darwin.lstat(ruta, &st) == 0
                && st.st_mode & S_IFMT == S_IFREG
                && st.st_size >= 1
                && st.st_size <= 64 * 1024 * 1024
        }
        // Soporte primero (r193-07.1): el
        // nombre pelado (lo normal, el kit
        // vive en soporte) pagaba antes un
        // lstat relativo que fallaba y
        // luego el de soporte, dos por kit
        // registrado (hasta 1 000) en cada
        // veredicto/render y en el conteo
        // del buscador por tecla. El
        // veredicto es el OR de las dos
        // rutas: el orden no lo cambia y
        // con el kit en soporte basta uno.
        if registrada.utf8.prefix(1025).count
                <= 1024,
           !registrada.utf8.contains(47),
           let soporte = Self.soporteKits,
           esArchivo(soporte + "/" + registrada) {
            return true
        }
        return esArchivo(registrada)
    }

    /// ¿El nombre acaba en .pnk sin importar
    /// el caso ASCII? Por bytes (r153-07.7):
    /// minusculasASCII escaneaba el nombre
    /// entero (y copiaba si traía mayúsculas)
    /// para mirar 4 bytes, por kit registrado
    /// y render en veredictosKitsFeed. Solo
    /// A-Z baja, como minusculasASCII; un
    /// carácter que lowercased() bajara a
    /// letra no es «.pnk» en ninguno.
    fileprivate static func terminaEnPnk(
        _ nombre: some StringProtocol) -> Bool {
        let bytes = nombre.utf8
        // Cola acotada (r176-07.8):
        // bytes.count recorría el nombre
        // entero para mirar si llegaba a 4.
        let cola = bytes.suffix(4)
        guard cola.count == 4 else { return false }
        let esperado: [UInt8] = [46, 112, 110, 107]
        return zip(cola, esperado).allSatisfy {
            ($0 >= 65 && $0 <= 90 ? $0 + 32 : $0) == $1
        }
    }

    /// ¿El nombre empieza por el prefijo
    /// (ya en mayúsculas ASCII) y acaba en
    /// .pnk? Por bytes (r153-07.6):
    /// mayusculasASCII/minusculasASCII
    /// escaneaban y copiaban el nombre entero
    /// por kit y render del diálogo. Con
    /// prefijo no ASCII, el camino de
    /// siempre.
    // Trozo sin copiar (r201-07.8): el
    // componente llega como Substring de
    // la ruta registrada; solo el camino
    // no ASCII lo copia a String.
    fileprivate static func nombreKitCasa(
        _ nombre: some StringProtocol,
        prefijo: String) -> Bool {
        guard prefijo.utf8.allSatisfy({ $0 < 128 })
        else {
            return mayusculasASCII(String(nombre))
                .hasPrefix(prefijo)
                && terminaEnPnk(nombre)
        }
        let bytes = nombre.utf8
        // Casados contados (r176-07.8): los
        // dos utf8.count recorrían nombre y
        // prefijo enteros; zip ya para en el
        // corto y solo falta que case todo
        // el prefijo.
        var casados = 0
        for (byte, esperado) in zip(bytes, prefijo.utf8) {
            guard (byte >= 97 && byte <= 122
                      ? byte - 32 : byte) == esperado
            else { return false }
            casados += 1
        }
        guard casados == prefijo.utf8.prefix(casados + 1)
            .count else { return false }
        return terminaEnPnk(nombre)
    }

    /// Último componente de una ruta
    /// registrada, por cadena (r162-07.9):
    /// URL(fileURLWithPath:) +
    /// lastPathComponent se construía por
    /// kit registrado (hasta 1 000) en
    /// cada veredicto/render. Barras
    /// finales fuera, como lastPathComponent;
    /// sin componente, vacío (ningún nombre
    /// buscado casa con eso, como antes).
    fileprivate static func nombreComponente(
        _ ruta: String) -> String {
        String(nombreComponenteTrozo(ruta))
    }

    /// El mismo componente como trozo, sin
    /// copiarlo (r181-07.4): el índice de
    /// veredictos lo guarda por posición
    /// sobre la ruta registrada.
    fileprivate static func nombreComponenteTrozo(
        _ ruta: String) -> Substring {
        var fin = ruta.endIndex
        while fin > ruta.startIndex {
            let previo = ruta.index(before: fin)
            if ruta[previo] != "/" { break }
            fin = previo
        }
        guard fin > ruta.startIndex else { return "" }
        let inicio = ruta[..<fin].lastIndex(of: "/")
            .map { ruta.index(after: $0) }
            ?? ruta.startIndex
        return ruta[inicio..<fin]
    }

    /// ¿Este kit exacto ya está en la app y registrado para construir?
    private func kitFeedYaInstalado(_ entrada: FeedKits.Entrada) -> Bool {
        // Nombre una vez (r153-07.6): se
        // recalculaba (huella recortada y
        // minúsculas) por kit registrado, hasta
        // 1 000, en cada render que pregunta.
        let buscado = FeedKits.nombreArchivo(entrada)
        // Por índices (r201-07.8): contains
        // copiaba cada ruta registrada
        // (hasta 1 000) y nombreComponente
        // copiaba su componente por render;
        // el trozo se compara en el sitio
        // y la ruta solo viaja si casa.
        for indice in tienda.ajustes
            .kitsImportados.indices
        // Sin caja ASCII (r223-08.3): el mismo
        // nombre en otra caja es el mismo
        // archivo en APFS y la fila reofrecía
        // bajar el kit ya instalado.
        where mayusculasASCII(String(
                Self.nombreComponenteTrozo(
                    tienda.ajustes
                        .kitsImportados[indice])))
                == mayusculasASCII(buscado)
            && existeKitRegistrado(
                tienda.ajustes
                    .kitsImportados[indice]) {
            return true
        }
        return false
    }

    /// ¿Hay algún .pnk registrado de este juego, aunque
    /// se llame distinto (importado a mano)? Un
    /// up_to_date con kit registrado no se reofrece
    /// (r108-08.13): reinstalaba la misma versión.
    private func hayKitRegistrado(
        _ entrada: FeedKits.Entrada) -> Bool {
        // Prefijo una vez y casa por bytes
        // (r153-07.6): el prefijo se
        // recalculaba y el nombre se copiaba
        // dos veces por kit registrado en cada
        // render del diálogo de sustitución.
        let prefijo = mayusculasASCII(entrada.titleID)
            + "-"
        // Por índices (r201-07.8), como
        // kitFeedYaInstalado: sin copiar
        // ruta ni componente por render.
        for indice in tienda.ajustes
            .kitsImportados.indices
        where Self.nombreKitCasa(
                Self.nombreComponenteTrozo(
                    tienda.ajustes
                        .kitsImportados[indice]),
                prefijo: prefijo)
            && existeKitRegistrado(
                tienda.ajustes
                    .kitsImportados[indice]) {
            return true
        }
        return false
    }

    /// Veredictos ya-instalado/hay-registrado
    /// del feed, indexando los kits
    /// registrados una vez y juzgando cada
    /// entrada solo cuando se pinta o se
    /// busca (r145-07.2, r146-07.1,
    /// r181-07.4): antes se construían
    /// exactos/porTitulo como diccionarios
    /// de arrays copiando cada ruta
    /// registrada (hasta 1 000), una salida
    /// por kit del feed (5 000),
    /// nombreArchivo interpolado por
    /// entrada y mayusculasASCII por
    /// titleID, en cada render de App y en
    /// cada tecla del buscador aunque nada
    /// hubiera cambiado. Índices por
    /// posición sobre las rutas, nombres
    /// como trozos sin copiar, nombre de
    /// archivo comparado por tramos y
    /// veredicto solo para la entrada
    /// pedida; mismos veredictos
    /// yaInstalado/hayRegistrado. El feed
    /// no trae titleID repetidos
    /// (analizar deduplica por título), así
    /// que juzgar por entrada da lo mismo
    /// que la salida por titleID.
    /// Índice por el tramo antes del primer
    /// guion (el title ID del feed es hex16
    /// o «fixes», sin guion, así que el
    /// prefijo titleID- de hayKitRegistrado
    /// casa exactamente con ese tramo en
    /// mayúsculas más sufijo .pnk; un title
    /// ID con guion cae a la pregunta
    /// antigua sobre las rutas). La
    /// existencia en disco solo se mira en
    /// los que casan, memoizada por
    /// posición en esta instancia: entre
    /// renders el disco puede cambiar
    /// (r148-07.7).
    private final class VeredictosKitsFeed {
        private let rutas: [String]
        private let nombres: [Substring]
        private let exactosPorPrimero: [Substring: [Int]]
        private let porTitulo: [Substring: [Int]]
        private let existeRuta: (String) -> Bool
        private var existeMemo: [Int: Bool] = [:]
        // Registrado por titleID una vez
        // (r173-07.7): el veredicto solo
        // depende del titleID.
        private var registradoPorTitulo: [String: Bool] = [:]

        /// Tramo en mayúsculas ASCII como
        /// trozo: sin minúsculas es el mismo
        /// trozo, sin copiar.
        private static func claveMayuscula(
            _ trozo: Substring) -> Substring {
            trozo.utf8.contains {
                (97...122).contains($0)
            } ? mayusculasASCII(String(trozo))[...]
                : trozo
        }

        init(rutas: [String],
             existeRuta: @escaping (String) -> Bool) {
            self.rutas = rutas
            self.existeRuta = existeRuta
            var nombres: [Substring] = []
            nombres.reserveCapacity(rutas.count)
            var exactos: [Substring: [Int]] = [:]
            var porTitulo: [Substring: [Int]] = [:]
            // Por índices (r200-07.7): enumerated
            // copiaba cada ruta registrada (hasta
            // 1 000 kits) al indexar por tecla/render.
            for indice in rutas.indices {
                let nombre = AjustesView
                    .nombreComponenteTrozo(rutas[indice])
                nombres.append(nombre)
                // Sin guion no puede ser el
                // nombre exacto de un kit del
                // feed (siempre «id-sha.pnk») ni
                // casar el prefijo titleID-.
                guard let corte = nombre.firstIndex(
                    of: "-") else { continue }
                let primero = nombre[..<corte]
                // Clave una vez (r190-08.8):
                // claveMayuscula escaneaba (y
                // copiaba si había minúsculas)
                // el tramo dos veces por kit
                // registrado al indexar.
                let clave = Self.claveMayuscula(primero)
                exactos[clave,
                        default: []].append(indice)
                // Sufijo por bytes (r153-07.7).
                if AjustesView.terminaEnPnk(nombre),
                   primero.utf8.prefix(17).count <= 16 {
                    porTitulo[clave,
                              default: []].append(indice)
                }
            }
            self.nombres = nombres
            self.exactosPorPrimero = exactos
            self.porTitulo = porTitulo
        }

        private func existe(_ indice: Int) -> Bool {
            if let memo = existeMemo[indice] {
                return memo
            }
            let valor = existeRuta(rutas[indice])
            existeMemo[indice] = valor
            return valor
        }

        /// ¿El nombre registrado es el nombre
        /// de archivo de esta entrada,
        /// comparado por tramos sin
        /// interpolarlo (r181-07.4)? En ASCII
        /// es el mismo veredicto que
        /// nombre == nombreArchivo(entrada):
        /// id en mayúsculas (o «fixes»), guion,
        /// huella en minúsculas recortada a
        /// 12 y «.pnk». Fuera de ASCII, el
        /// nombre montado de siempre.
        private func esNombreExacto(
            _ nombre: Substring,
            _ entrada: FeedKits.Entrada,
            idParte: Substring?) -> Bool {
            // Parte del id ya juzgada
            // (r190-08.7): allSatisfy de id y
            // huella y mayusculasASCII se
            // rehacían por candidato del
            // mismo cubo. nil = fuera de
            // ASCII, el nombre montado de
            // siempre. Mismo veredicto.
            guard let idParte else {
                return mayusculasASCII(String(nombre))
                    == mayusculasASCII(
                        FeedKits.nombreArchivo(entrada))
            }
            var i = nombre.utf8.startIndex
            let fin = nombre.utf8.endIndex
            // Sin caja ASCII (r223-08.3): el
            // mismo nombre en otra caja es el
            // mismo archivo en APFS; exacto, la
            // fila reofrecía bajar el kit ya
            // instalado (gemelo de
            // kitFeedYaInstalado).
            func consume(_ trozo: Substring) -> Bool {
                for byte in trozo.utf8 {
                    guard i < fin else { return false }
                    let suyo = nombre.utf8[i]
                    let a = (97...122).contains(suyo)
                        ? suyo - 32 : suyo
                    let b = (97...122).contains(byte)
                        ? byte - 32 : byte
                    guard a == b else { return false }
                    i = nombre.utf8.index(after: i)
                }
                return true
            }
            guard consume(idParte), consume("-")
            else { return false }
            for byte in entrada.sha256.utf8.prefix(12) {
                let bajo = (65...90).contains(byte)
                    ? byte + 32 : byte
                guard i < fin else { return false }
                let suyo = nombre.utf8[i]
                let suyoBajo = (65...90).contains(suyo)
                    ? suyo + 32 : suyo
                guard suyoBajo == bajo
                else { return false }
                i = nombre.utf8.index(after: i)
            }
            return consume(".pnk") && i == fin
        }

        func veredicto(
            _ entrada: FeedKits.Entrada)
            -> (yaInstalado: Bool,
                hayRegistrado: Bool) {
            let titleID = entrada.titleID
            // Guion y clave una vez
            // (r189-08.7): contains("-")
            // reescaneaba el title ID y
            // claveMayuscula se rehacía sobre
            // el mismo tramo sin guion, por
            // entrada y render/tecla del
            // feed (5 000). Mismo veredicto.
            let corteGuion = titleID.firstIndex(of: "-")
            let primerTramo = titleID[..<(
                corteGuion ?? titleID.endIndex)]
            let claveBuscada = Self.claveMayuscula(
                primerTramo)
            // Cubos sin copiar (r190-08.7):
            // candidatos copiaba el array
            // del cubo (y el de FIXES al
            // anexarlo) por entrada y
            // render/tecla. Se juzgan los
            // dos cubos en su sitio, en el
            // mismo orden.
            let idParte: Substring?
            if titleID.utf8.allSatisfy({ $0 < 128 }),
               entrada.sha256.utf8
                   .allSatisfy({ $0 < 128 }) {
                let mayus = mayusculasASCII(titleID)
                idParte = mayus == "FIXES"
                    ? "fixes" : mayus[...]
            } else {
                idParte = nil
            }
            func casa(_ indice: Int) -> Bool {
                esNombreExacto(nombres[indice],
                               entrada,
                               idParte: idParte)
                    && existe(indice)
            }
            var yaInstalado =
                exactosPorPrimero[claveBuscada]?
                    .contains(where: casa) ?? false
            // «fixes» con ſ/ı (esFixes del
            // feed): su nombre exacto empieza
            // «fixes-» y el primer tramo en
            // mayúsculas ASCII no da «FIXES»;
            // se mira también ese cubo y el
            // tramo exacto decide.
            if !yaInstalado, claveBuscada != "FIXES",
               titleID.utf16.prefix(6).count == 5 {
                yaInstalado =
                    exactosPorPrimero["FIXES"]?
                        .contains(where: casa) ?? false
            }
            let hayRegistrado: Bool
            if let guardado = registradoPorTitulo[titleID] {
                hayRegistrado = guardado
            } else {
                if corteGuion != nil {
                    // La pregunta antigua sobre
                    // las rutas, con la existencia
                    // memoizada por posición.
                    let prefijo = mayusculasASCII(titleID)
                        + "-"
                    hayRegistrado = rutas.indices.contains {
                        AjustesView.nombreKitCasa(
                            AjustesView.nombreComponente(
                                rutas[$0]),
                            prefijo: prefijo)
                            && existe($0)
                    }
                } else {
                    hayRegistrado = porTitulo[
                        claveBuscada]?
                        .contains { existe($0) } ?? false
                }
                registradoPorTitulo[titleID] = hayRegistrado
            }
            return (yaInstalado: yaInstalado,
                    hayRegistrado: hayRegistrado)
        }
    }

    private func veredictosKitsFeed()
        -> VeredictosKitsFeed {
        VeredictosKitsFeed(
            rutas: tienda.ajustes.kitsImportados,
            existeRuta: existeKitRegistrado)
    }

    /// La misma puerta que FeedKits aplica al descargar
    /// (urlHTTPS + esHex64), antes del sí: con solo «no
    /// vacía y 64 caracteres» el botón se encendía y el
    /// diálogo afirmaba «se descarga por HTTPS… y se
    /// comprueba su huella» para una dirección http o una
    /// huella no hexadecimal que la descarga rechazaba
    /// después del consentimiento (r50).
    private func direccionKitValida(
        _ entrada: FeedKits.Entrada,
        baseJugador: (anfitrion: String?,
                      puerto: Int?)? = nil) -> Bool {
        // La base puede venir leída una vez para
        // toda la lista/búsqueda (r147-07.1); sin
        // ella se lee como siempre.
        let base = baseJugador ?? baseJugadorFeed()
        // Veredicto cacheado (r148-07.1): función
        // pura de URL y base, y el buscador/fila lo
        // pagaban por entrada y tecla/render. La
        // clave lleva los opcionales tal cual
        // (nil no es «»).
        let clave = ClaveDireccion(
            url: entrada.urlDescarga,
            anfitrion: base.anfitrion,
            puerto: base.puerto)
        Self.cerrojoDireccion.lock()
        let cacheado = Self.cacheDireccion[clave]
        Self.cerrojoDireccion.unlock()
        if let cacheado { return cacheado }
        // trim() de Java, como urlHTTPS al descargar y
        // requireHttpsUrl del original: sin recortar, una
        // URL firmada con un espacio alrededor salía
        // inválida y el botón moría (r74).
        // La misma puerta que la descarga (r107-08.13):
        // solo https+host encendía el botón para una
        // dirección a la red local o a puerto no-443
        // que la descarga rechazaba tras el sí, con el
        // diálogo prometiendo bajarla por HTTPS. La
        // excepción es la del anfitrión del jugador
        // (su base del feed), como al descargar.
        let veredicto: Bool
        if let url = URL(string: ModKits.recortarJava(
            entrada.urlDescarga)) {
            veredicto = ModKits.DescargaAcotada
                .urlValida(
                    url, anfitriones: nil,
                    anfitrionDelJugador: base.anfitrion,
                    puertoDelJugador: base.puerto)
        } else {
            veredicto = false
        }
        // Coste acotado y solo si cabe en la
        // caché (r176-07.6): se contaban
        // enteras la URL y el anfitrión de
        // megas del feed por fila/render, y
        // también con la caché llena. Pasado
        // el presupuesto ya no cabe: mismo
        // veredicto de guardado.
        // Coste solo hasta lo que queda
        // (r190-08.9): se contaban hasta
        // 4 MiB de URL y otros 4 MiB de
        // anfitrión por fila aunque el
        // presupuesto restante fuera
        // mínimo y ya no cupiera. Pasado
        // lo restante no se guarda, como
        // antes; si cabe, el coste exacto
        // es el mismo.
        Self.cerrojoDireccion.lock()
        let haySitio = Self.cacheDireccion.count < 8192
        let restante = haySitio
            ? (4 << 20) - Self.bytesCacheDireccion
            : 0
        Self.cerrojoDireccion.unlock()
        let coste: Int
        if restante <= 16 {
            coste = (4 << 20) + 1
        } else {
            let urlBytes = entrada.urlDescarga.utf8
                .prefix(restante - 15).count
            if urlBytes > restante - 16 {
                coste = (4 << 20) + 1
            } else {
                let hostBytes = base.anfitrion?.utf8
                    .prefix(restante - 15 - urlBytes)
                    .count ?? 0
                coste = hostBytes
                        > restante - 16 - urlBytes
                    ? (4 << 20) + 1
                    : urlBytes + hostBytes + 16
            }
        }
        Self.cerrojoDireccion.lock()
        // r287 (01-1): dos hilos con la misma
        // clave fallaban a la vez y ambos sumaban
        // el coste aunque quedara una entrada: la
        // cuota agregada se encogía para siempre
        // (hasta soltar por presión) sin retener
        // esos bytes. Solo suma quien estrena clave.
        if Self.cacheDireccion[clave] == nil,
           Self.cacheDireccion.count < 8192,
           Self.bytesCacheDireccion + coste
               <= 4 << 20 {
            Self.cacheDireccion[clave] = veredicto
            Self.bytesCacheDireccion += coste
        }
        Self.cerrojoDireccion.unlock()
        return veredicto
    }

    private func huellaKitValida(
        _ entrada: FeedKits.Entrada) -> Bool {
        // Por bytes (r152-07.9): count de
        // grafemas y isHexDigit por Character
        // en cada fila/render; lo válido es
        // ASCII de un byte, mismo veredicto.
        entrada.sha256.utf8.prefix(65).count == 64
            && entrada.sha256.utf8.allSatisfy {
                (48...57).contains($0)
                    || (65...70).contains($0)
                    || (97...102).contains($0)
            }
    }

    private func puedeDescargarKitFeed(
        _ entrada: FeedKits.Entrada,
        firmaVerificada: Bool,
        yaInstalado: Bool? = nil,
        hayRegistrado: Bool? = nil,
        baseJugador: (anfitrion: String?,
                      puerto: Int?)? = nil) -> Bool {
        firmaVerificada && entrada.usable
            && trabajoKits.instalando == nil
            && !trabajoKits.esperandoSi
            && !ImportarView.hayImportacionKitEnCurso
            && !(yaInstalado
                 ?? kitFeedYaInstalado(entrada))
            // Solo install/update, y up_to_date solo si
            // no hay kit registrado de este juego
            // (r108-08.13): el resto —bloqueos y
            // acciones futuras desconocidas— apaga el
            // botón en vez de ofrecerse como install.
            && (entrada.accion == "install"
                || entrada.accion == "update"
                || (entrada.accion == "up_to_date"
                    && !(hayRegistrado
                         ?? hayKitRegistrado(entrada)))
                // Downgrade sin kit registrado
                // (r113-07.5): no hay kit anterior
                // que proteger y la fila quedaba
                // apagada para siempre.
                || (entrada.accion == "downgrade_blocked"
                    && !(hayRegistrado
                         ?? hayKitRegistrado(entrada))))
            && direccionKitValida(
                entrada, baseJugador: baseJugador)
            && huellaKitValida(entrada)
            && entrada.tamano <= Int64(FeedKits.maxKit)
    }

    private func textoBotonKitFeed(
        _ entrada: FeedKits.Entrada,
        yaInstalado: Bool? = nil,
        hayRegistrado: Bool? = nil) -> String {
        if trabajoKits.instalando == entrada.titleID {
            // La fase manda (r105 la separó): instalando
            // ya no se está descargando (r106).
            return trabajoKits.descargandoKit
                ? "Descargando…" : "Instalando…"
        }
        if yaInstalado ?? kitFeedYaInstalado(entrada) {
            return "Instalado"
        }
        if !entrada.usable || entrada.accion == "requires_newer_app"
            || entrada.accion == "incompatible_epoch" {
            return "No disponible"
        }
        let hayOtro = hayRegistrado
            ?? hayKitRegistrado(entrada)
        if entrada.accion == "downgrade_blocked"
            && hayOtro {
            return "Versión anterior"
        }
        if entrada.accion == "up_to_date" {
            // Al día y con kit registrado: instalado,
            // no reinstalar la misma versión; sin
            // registrar (instantánea vieja) se ofrece.
            return hayOtro ? "Instalado"
                : "Descargar e instalar"
        }
        if entrada.accion != "install"
            && entrada.accion != "update"
            && entrada.accion != "downgrade_blocked" {
            return "No disponible"
        }
        return hayOtro || entrada.accion == "update"
            ? "Actualizar" : "Descargar e instalar"
    }

    /// El motivo del feed ya viene en español; un fallo de red
    /// del sistema no se enseña crudo.
    private static func textoErrorKit(_ error: Error) -> String {
        if let feed = error as? FeedKits.ErrorFeed,
           let texto = feed.errorDescription {
            return texto
        }
        // «Demasiado grande»/«anfitrión no permitido» de
        // la descarga acotada no son un fallo de conexión
        // genérico (r106).
        if case ModKits.ErrorKits.mensaje(let texto) = error {
            return texto
        }
        // No siempre es la descarga (r111-07.7): al
        // instalar, un fallo de archivo salía como
        // «comprueba tu conexión».
        return motivoErrorArchivo(error)
            + "; vuelve a pedirlo."
    }

    /// Anfitrión para consentir (r108-07.2): sin punto
    /// final y con las etiquetas xn-- decodificadas
    /// (IDNA); si el legible difiere del de la
    /// dirección se enseñan los dos, para que el
    /// decodificado no pueda disfrazar al real. Si
    /// algo no decodifica limpio se enseña el de la
    /// dirección tal cual (sin punto final).
    private static func anfitrionLegible(
        _ host: String, crudo: String? = nil) -> String {
        // Puntos finales por corte
        // (r194-07.6): hasSuffix/removeLast
        // por grafema y punto en cada render
        // del diálogo; el byte 46 solo es «.».
        // Sin puntos manda el host tal cual.
        var finSinPunto = host.endIndex
        while finSinPunto > host.startIndex {
            let anterior = host.index(
                before: finSinPunto)
            guard host.utf8[anterior] == 46
            else { break }
            finSinPunto = anterior
        }
        let sinPunto = finSinPunto == host.endIndex
            ? host : String(host[..<finSinPunto])
        if sinPunto.isEmpty { return host }
        // Literal IPv6 entre corchetes (r110-07.4):
        // URL.host lo da sin ellos y «2001:db8::1» se
        // leía como anfitrión:puerto en el diálogo.
        if sinPunto.utf8.contains(58) {
            return "[\(sinPunto)]"
        }
        let etiquetas = sinPunto.split(
            separator: ".", omittingEmptySubsequences: false)
        guard etiquetas.allSatisfy({ !$0.isEmpty })
        else { return sinPunto }
        // Sin xn-- no hay legible que montar
        // (r164-07.6): se copiaba cada etiqueta
        // a String, se unían todas y se
        // comparaba el unido con el host en
        // cada render del diálogo, también sin
        // ninguna etiqueta punycode, que es lo
        // normal. La lista nace en la primera
        // xn-- con las anteriores tal cual.
        var legibles: [String]?
        for (indice, etiqueta) in etiquetas.enumerated() {
            // Prefijo por bytes (r152-07.6):
            // lowercased() copiaba la etiqueta
            // entera (hasta ~2 000) por render
            // del diálogo para mirar 4 bytes, y
            // decodificarPunycode bajaba a
            // minúsculas antes del tope de 59.
            // Sin Array ni map (r164-07.7): los
            // 4 bytes se miran en el sitio.
            // Tope por prefijo (r177-07.7): count
            // recorría la etiqueta entera (hasta
            // ~2 000) por render para mirar si
            // llegaba a 4 bytes.
            var esXn = etiqueta.utf8.prefix(4).count == 4
            if esXn {
                for (byte, esperado) in zip(
                    etiqueta.utf8,
                    [120, 110, 45, 45] as [UInt8]) {
                    let bajo = (65...90).contains(byte)
                        ? byte + 32 : byte
                    if bajo != esperado {
                        esXn = false
                        break
                    }
                }
            }
            if esXn {
                guard let decodificada =
                    decodificarPunycode(String(etiqueta))
                else { return sinPunto }
                if legibles == nil {
                    legibles = etiquetas[..<indice]
                        .map(String.init)
                }
                legibles?.append(decodificada)
            } else if legibles != nil {
                legibles?.append(String(etiqueta))
            }
        }
        let legible = legibles?.joined(separator: ".")
            ?? sinPunto
        if legible == sinPunto {
            // Host ya en Unicode en la dirección
            // (r114-07.4): un homógrafo («gοogle» con
            // ómicron griega) se consentía tal cual,
            // sin el xn-- de al lado que sí se enseña
            // cuando la dirección trae el punycode.
            // Si la forma de la dirección difiere de
            // la legible, van las dos.
            let crudoBase = crudo ?? ""
            var finCrudo = crudoBase.endIndex
            while finCrudo > crudoBase.startIndex {
                let anterior = crudoBase.index(
                    before: finCrudo)
                guard crudoBase.utf8[anterior] == 46
                else { break }
                finCrudo = anterior
            }
            let crudoSinPunto =
                finCrudo == crudoBase.endIndex
                ? crudoBase
                : String(crudoBase[..<finCrudo])
            // Iguales tal cual, iguales en
            // minúsculas (r164-07.6): lowercased
            // copiaba los dos hosts por render
            // también cuando ya eran el mismo.
            // Sin bajar los que ya están en
            // minúsculas ASCII (r178-07.6):
            // lowercased copiaba los dos hosts
            // por render también en ese caso,
            // el normal; ahí bajar es la
            // identidad y ya difieren tal cual.
            func yaEnMinusculas(_ host: String) -> Bool {
                host.utf8.allSatisfy({
                    $0 < 128 && !(65...90).contains($0)
                })
            }
            if !crudoSinPunto.isEmpty,
               crudoSinPunto != sinPunto,
               (yaEnMinusculas(crudoSinPunto)
                   && yaEnMinusculas(sinPunto)
                   || crudoSinPunto.lowercased()
                       != sinPunto.lowercased()),
               Self.anfitrionSeguro(sinPunto) {
                return "\(sinPunto) (\(crudoSinPunto))"
            }
            return sinPunto
        }
        // Un decodificado con controles, invisibles,
        // bidi o comillas disfrazaría el diálogo: no
        // se enseña y manda el de la dirección.
        // Ni separadores disfrazados (r109-07.2):
        // U+FF0E/U+3002 parecen el punto de etiqueta
        // y U+2044/U+FF3C la barra, sin separar nada.
        // Ni los anchos de puerto/usuario/consulta
        // (r110-07.3): U+FF1A/U+FF20 y compañía
        // parecían «:443» o «usuario@» en el diálogo.
        guard Self.anfitrionSeguro(legible)
        else { return sinPunto }
        return "\(legible) (\(sinPunto))"
    }

    /// ¿Se puede enseñar este anfitrión legible en
    /// el consentimiento sin que disfrace el diálogo
    /// ni la dirección? Lo de r109-r113 (separadores,
    /// espacios, puntuación/símbolos) y, desde
    /// r114-07.3, ni uso privado/sin asignar (un
    /// glifo de fuente o una caja que no es la
    /// dirección) ni una marca combinada abriendo
    /// etiqueta (se pinta sobre el punto anterior y
    /// la etiqueta parece otra).
    // Separadores disfrazados (r109-07.2,
    // r110-07.3, r112-07.5): U+FF0E/U+3002
    // parecen el punto de etiqueta,
    // U+2044/U+FF3C la barra y U+FF1A/U+FF20
    // y compañía «:443» o «usuario@», sin
    // separar nada. Conjunto una vez
    // (r152-07.4): se construía por llamada,
    // con cinco pasadas y un split encima,
    // en cada render del diálogo.
    private static let separadoresAnfitrion: Set<UInt32> = [
        0xFF0E, 0x3002, 0xFF61, 0x2024, 0x2044,
        0x2215, 0x29F5, 0x29F6, 0x29F7, 0x29F8,
        0xFF0F, 0xFF3C, 0xFF1A, 0xFF20, 0xFF1F,
        0xFF03, 0xFF05, 0xFF06, 0xFF1D, 0xFF3B,
        0xFF3D, 0xFE52, 0x2027, 0x00B7, 0x22C5,
        0x16EB, 0x0387]

    // Blancos por valor (r194-07.5):
    // whitespacesAndNewlines se pedía por
    // escalar del anfitrión en cada render
    // del diálogo. Es tab/salto/CR, espacio,
    // NEL, NBSP y los Zs, con U+2028/29.
    private static func esBlancoAnfitrion(
        _ valor: UInt32) -> Bool {
        switch valor {
        case 0x09...0x0D, 0x20, 0x85, 0xA0,
             0x1680, 0x2000...0x200A, 0x2028,
             0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    private static func anfitrionSeguro(
        _ legible: String) -> Bool {
        // Una pasada (r152-07.4), mismos
        // rechazos: «/», espacios (r111-07.5),
        // separadores disfrazados,
        // puntuación/símbolos en general salvo
        // guion y punto (r113-07.6), uso
        // privado/sin asignar (r114-07.3),
        // formato Cf (r115-07.9) y marca
        // combinada abriendo etiqueta
        // (r114-07.3: se pinta sobre el punto
        // o la comilla anterior).
        var abreEtiqueta = true
        for escalar in legible.unicodeScalars {
            if escalar == "«" || escalar == "»"
                || esBlancoAnfitrion(escalar.value)
                || separadoresAnfitrion
                    .contains(escalar.value) {
                return false
            }
            let categoria = escalar.properties
                .generalCategory
            if abreEtiqueta {
                switch categoria {
                case .nonspacingMark, .spacingMark,
                     .enclosingMark:
                    return false
                default:
                    break
                }
            }
            abreEtiqueta = escalar == "."
            if escalar == "-" || escalar == "." {
                continue
            }
            switch categoria {
            case .connectorPunctuation,
                 .dashPunctuation,
                 .closePunctuation,
                 .finalPunctuation,
                 .initialPunctuation,
                 .otherPunctuation,
                 .openPunctuation,
                 .currencySymbol, .modifierSymbol,
                 .mathSymbol, .otherSymbol,
                 .privateUse, .unassigned,
                 .format:
                return false
            default:
                break
            }
        }
        return textoSeguroAcotado(legible, maximo: 512)
            == legible
    }

    /// Una etiqueta xn-- a su texto (punycode,
    /// RFC 3492). nil si no es punycode válido o si
    /// lo decodificado no añade ningún carácter no
    /// ASCII, que es lo que una etiqueta IDNA es.
    private static func decodificarPunycode(
        _ etiqueta: String) -> String? {
        // Tope antes de copiar/bajar
        // (r152-07.6): el cuerpo válido mide
        // ≤59 bytes y el prefijo xn-- es
        // ASCII, así que la etiqueta válida
        // mide ≤63; más larga ya era nil.
        // Tope por prefijo (r177-07.7): count
        // recorría la etiqueta entera para
        // rechazarla por pasar de 63, y el cuerpo
        // (≤59 tras quitar 4 grafemas de una
        // etiqueta de ≤63 bytes) se recontaba.
        guard etiqueta.utf8.prefix(64).count <= 63
        else { return nil }
        // Sin bajar lo ya en minúsculas
        // (r180-07.8): el cuerpo se copiaba y
        // se bajaba por etiqueta xn-- del
        // diálogo, también en minúsculas
        // ASCII, lo normal, donde bajar es
        // la identidad; y base/resto/dígitos
        // se copiaban a String y a [Character]
        // tras validar ASCII. Mismo texto.
        let cuerpoCrudo = etiqueta.dropFirst(4)
        let cuerpo = cuerpoCrudo.utf8.allSatisfy({
            $0 < 128 && !(65...90).contains($0)
        }) ? String(cuerpoCrudo)
            : String(cuerpoCrudo).lowercased()
        guard !cuerpo.isEmpty,
              cuerpo.allSatisfy({
                  $0.isASCII
                      && ($0.isLetter || $0.isNumber
                          || $0 == "-")
              })
        else { return nil }
        let base: Substring
        let resto: Substring
        if let guion = cuerpo.lastIndex(of: "-") {
            base = cuerpo[..<guion]
            resto = cuerpo[cuerpo.index(after: guion)...]
        } else {
            base = cuerpo[cuerpo.startIndex
                ..<cuerpo.startIndex]
            resto = cuerpo[...]
        }
        // La base puede llevar guiones (r109-07.1):
        // «münchen-haus» es xn--mnchen-haus-thb y
        // «mi-sitio-ñ» xn--mi-sitio--t6a (la base
        // acaba en guion y el siguiente es el
        // delimitador); exigir solo letras/números
        // los dejaba sin decodificar.
        guard !resto.isEmpty,
              base.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber
                      || $0 == "-")
              })
        else { return nil }
        var salida = Array(base.unicodeScalars)
        var n = 128
        var i = 0
        var sesgo = 72
        let digitos = Array(resto.utf8)
        var indice = 0
        func adaptar(_ delta: Int, _ puntos: Int,
                     _ primero: Bool) -> Int {
            var delta = primero ? delta / 700 : delta / 2
            delta += delta / puntos
            var k = 0
            while delta > 455 {
                delta /= 35
                k += 36
            }
            return k + 36 * delta / (delta + 38)
        }
        while indice < digitos.count {
            let iAnterior = i
            var peso = 1
            var k = 36
            while true {
                guard indice < digitos.count else {
                    return nil
                }
                let caracter = digitos[indice]
                indice += 1
                let digito: Int
                if (97...122).contains(caracter) {
                    digito = Int(caracter - 97)
                } else if (48...57).contains(caracter) {
                    digito = Int(caracter - 48) + 26
                } else {
                    return nil
                }
                guard digito <= (Int.max - i) / peso
                else { return nil }
                i += digito * peso
                let umbral = k <= sesgo ? 1
                    : k >= sesgo + 26 ? 26 : k - sesgo
                if digito < umbral { break }
                guard peso <= Int.max / (36 - umbral)
                else { return nil }
                peso *= 36 - umbral
                k += 36
            }
            let puntos = salida.count + 1
            sesgo = adaptar(i - iAnterior, puntos,
                            iAnterior == 0)
            // Incremento acotado antes de sumar
            // (r141-07.1): i puede quedar a 64 de
            // Int.max con una etiqueta artesanal
            // («xn--nx767205604493046e») y n += i
            // desbordaba y cerraba la app en el
            // diálogo de permiso, antes de la guarda
            // de rango escalar de abajo.
            let incremento = i / puntos
            guard incremento <= 0x10FFFF else {
                return nil
            }
            n += incremento
            i %= puntos
            guard n >= 128, n <= 0x10FFFF,
                  let escalar = Unicode.Scalar(UInt32(n))
            else { return nil }
            salida.insert(escalar, at: i)
            i += 1
        }
        return String(String.UnicodeScalarView(salida))
    }

    /// Nombre/versión del feed sin «» dentro
    /// (r112-07.6): un nombre con «» cerraba la
    /// comilla del diálogo y el resto se leía como
    /// texto de la app consintiendo otra cosa.
    private static func sinComillasAngulares(
        _ texto: String) -> String {
        // Sin copias si no hay comillas
        // (r152-07.5): dos replacingOccurrences
        // copiaban nombre/versión enteros por
        // render del diálogo. «/» son C2 AB/BB:
        // sin esos bytes no hay ninguna (un AB
        // de otro carácter solo hace el camino
        // de siempre, mismo texto).
        // Una pasada (r178-07.7): dos contains
        // y dos replacingOccurrences recorrían
        // nombre/versión hasta cuatro veces
        // por render del diálogo. Sin comillas
        // se devuelve tal cual, como antes.
        // Una pasada en la guarda (r188-07.8):
        // dos contains reescaneaban el texto
        // cuando no había « (lo normal) para
        // buscar después ».
        guard texto.utf8.contains(where: {
            $0 == 0xAB || $0 == 0xBB
        }) else { return texto }
        var salida = ""
        for escalar in texto.unicodeScalars {
            salida.unicodeScalars.append(
                escalar == "«" || escalar == "»"
                    ? "'" : escalar)
        }
        return salida
    }

    private func textoPermisoKit(_ entrada: FeedKits.Entrada?) -> String {
        guard let entrada else { return "" }
        var texto = entrada.version.isEmpty
            ? "«\(Self.sinComillasAngulares(entrada.nombre))»"
            : "«\(Self.sinComillasAngulares(entrada.nombre))», kit \(Self.sinComillasAngulares(Self.versionVisibleKit(entrada.version)))"
        if entrada.tamano > 0 {
            texto += " (" + textoTamanoArchivo(entrada.tamano) + ")"
        }
        // El nivel también en este sí (r114-07.8):
        // solo salía en el detalle de la fila, que el
        // diálogo tapa, y un kit sin firmar se bajaba
        // entero antes de saber que pedía otro sí.
        texto += entrada.nivelConfianza == 0
            ? ". El feed lo declara oficial"
            : entrada.nivelConfianza == 1
                ? ". El feed lo declara de confianza"
                : ". El feed lo declara sin firmar: "
                    + "tras bajarlo te pedirá otro sí "
                    + "antes de instalarlo"
        // El anfitrión real, no «el feed»: la dirección de
        // descarga la trae el feed firmado y puede ser otro
        // servidor, que verá la petición y qué kit bajas.
        // Legible (r108-07.2): un xn--… se consiente sin
        // ver el nombre y un punto final lo disfraza de
        // otro; se enseña decodificado sin punto final
        // y, si difiere, también el de la dirección.
        let direccion = URL(string: ModKits.recortarJava(
            entrada.urlDescarga))
        // Con su puerto si no es el 443 (r111-07.3):
        // el servidor del jugador en :8443 se
        // consentía como si fuera el servicio HTTPS
        // normal de ese anfitrión.
        let anfitrion = direccion?.host
            .map { Self.anfitrionLegible(
                $0, crudo: direccion?
                    .percentEncodedHost) }
            .map { legible in
                if let puerto = direccion?.port,
                   puerto != 443 {
                    return "\(legible):\(puerto)"
                }
                return legible
            }
        texto += ". Se descarga por HTTPS"
            + (anfitrion.map { " desde «\($0)»" } ?? "")
            + ", la dirección que trae el feed firmado, y se "
            // Huella siempre; firma solo si viene
            // firmado (r115-07.7): en un tier 2 el
            // diálogo prometía comprobar la firma
            // que el segundo sí dice que falta.
            + (entrada.nivelConfianza < 2
                ? "comprueban su firma y su huella "
                    + "SHA-256 antes de instalarlo."
                : "comprueban su huella SHA-256 y su "
                    + "nivel de confianza antes de "
                    + "instalarlo: no trae firma que "
                    + "comprobar.")
            + " Ningún juego cambia hasta que lo construyas."
        // Sustituye al anterior (r115-07.8): con un
        // kit ya registrado de ese juego, instalar
        // este lo desregistra (su archivo queda) y
        // el diálogo no lo decía al consentir.
        // Solo con kit registrado (r116-07.10):
        // con solo versionInstalada y el archivo
        // registrado ya borrado no sustituye a
        // nada, y el diálogo decía que sí.
        if hayKitRegistrado(entrada) {
            texto += " Al instalarlo sustituye al kit "
                + "ya registrado de este juego: su "
                + "archivo queda, pero deja de ser el "
                + "que manda al construir."
        }
        // También sin kit del feed
        // registrado (r256-08.4), como en
        // el segundo sí: el manual
        // renombrado no casa por el
        // prefijo y puede seguir mandando.
        texto += " Si tienes otro kit importado "
            + "a mano de este juego con mejor "
            + "nivel o versión, ese sigue "
            + "mandando al construir."
        if !FeedKits.permitido {
            texto += " La búsqueda automática de kits sigue apagada: "
                + "esto descarga solo este kit."
        }
        return texto
    }

    /// El sí del diálogo: baja y verifica el kit; firmado se instala,
    /// tier 2 espera su segundo sí. Todo fuera del hilo principal.
    private func descargarKitDelFeed(_ entrada: FeedKits.Entrada) {
        // Ni con una importación manual en curso
        // (r221-08.1, ver ImportarView): las dos
        // escriben en kits/ y un mismo nombre se
        // sustituía/rebobinaba entre ellas.
        guard !ImportarView.hayImportacionKitEnCurso
        else {
            aviso = "Hay un kit importándose a mano: "
                + "espera a que termine antes de bajar "
                + "este."
            return
        }
        guard trabajoKits.instalando == nil,
              !trabajoKits.esperandoSi else {
            // Diálogo abierto en las dos instancias
            // (r111-07.6): confirmar en la segunda
            // cerraba el diálogo sin bajar nada y sin
            // decir por qué.
            aviso = "Ya hay un kit descargándose o "
                + "esperando tu sí: termina eso antes "
                + "de bajar otro."
            return
        }
        trabajoKits.instalando = entrada.titleID
        trabajoKits.descargandoKit = true
        instalandoAqui = true
        focoKits = "cancelar-kit-" + entrada.titleID
        let firmaVerificada = feedKits?.firmaVerificada ?? false
        trabajoKits.tareaDescargaKit = Task {
            do {
                // Sin detached (r105): detached no
                // hereda la cancelación y el botón
                // Cancelar no paraba la descarga. La
                // función es nonisolated: su trabajo
                // sigue fuera del hilo principal y
                // cancelar corta la descarga de red.
                let preparado = try await FeedKits
                    .descargarYVerificarKit(
                        entrada,
                        firmaFeedVerificada: firmaVerificada,
                        aPeticionDelJugador: true)
                if Task.isCancelled {
                    FeedKits.descartarKitPreparado(preparado)
                    throw CancellationError()
                }
                trabajoKits.descargandoKit = false
                if preparado.nivelConfianza >= 2 {
                    kitSinFirmarPendiente = preparado
                    trabajoKits.esperandoSi = true
                    trabajoKits.instalando = nil
                    instalandoAqui = false
                    // El segundo sí cuelga de la raíz de
                    // Ajustes (r91): presenta esté el
                    // jugador en la sección que esté, sin
                    // arrancarlo a App como hacía r35.
                } else {
                    await instalarKitDelFeed(preparado,
                                             permitirSinFirmar: false)
                }
            } catch {
                aviso = error is CancellationError
                    || (error as? URLError)?.code
                        == .cancelled
                    ? "Descarga cancelada: no se ha "
                        + "instalado el kit de "
                        + "\(Self.sinComillasAngulares(entrada.nombre))."
                    : "No se ha instalado el kit de "
                        + "\(Self.sinComillasAngulares(entrada.nombre)): "
                        + Self.textoErrorKit(error)
                trabajoKits.descargandoKit = false
                trabajoKits.instalando = nil
                instalandoAqui = false
            }
        }
    }

    private func instalarKitDelFeed(_ preparado: FeedKits.KitPreparado,
                                    permitirSinFirmar: Bool) async {
        trabajoKits.instalando = preparado.entrada.titleID
        trabajoKits.esperandoSi = false
        instalandoAqui = true
        // Solo si la fila se ve
        // (r258-08.2): el sí sin firmar
        // puede responderse desde otra
        // sección y el progreso no está.
        if filaKitVisible {
            focoKits = "progreso-kit-"
                + preparado.entrada.titleID
        }
        do {
            let instalado = try await Task.detached(priority: .userInitiated) {
                try FeedKits.instalarKitPreparado(
                    preparado, permitirSinFirmar: permitirSinFirmar)
            }.value
            let archivo = instalado.archivo
            // Registrado para construir; un kit del feed anterior del
            // mismo juego deja de estar registrado (su archivo queda).
            let prefijo = mayusculasASCII(preparado.entrada.titleID) + "-"
            tienda.ajustes.kitsImportados.removeAll {
                // Nombre por cadena
                // (r189-08.10): URL +
                // lastPathComponent se
                // construía por kit registrado
                // (hasta 1 000) al instalar,
                // teniendo nombreComponente.
                // Mismo nombre y mismo
                // desregistro.
                let nombre = Self.nombreComponente($0)
                return $0 != archivo.path
                    && Self.nombreKitCasa(nombre,
                                          prefijo: prefijo)
            }
            tienda.ajustes.registrarKitImportado(archivo.path)
            // Registro a disco ya (r217-07.2), como el
            // kit importado a mano (r104): el didSet
            // solo programa el guardado con 400 ms de
            // pausa y morir en esa ventana dejaba el
            // kit instalado en disco sin registro al
            // reabrir, con el aviso ya dado por bueno.
            tienda.guardarEstadoAhora()
            // El nivel de al instalar (r110-08.16), no
            // el de la verificación previa: entre medias
            // la confianza pudo cambiar.
            let nivel = instalado.nivelConfianza == 0 ? "oficial"
                : instalado.nivelConfianza == 1 ? "de confianza"
                : "sin firmar, con tu sí"
            aviso = "Kit instalado: "
                + Self.sinComillasAngulares(
                    preparado.entrada.nombre)
                + (Self.versionVisibleKit(
                       instalado.versionKit).isEmpty
                   ? "" : ", versión "
                       + Self.versionVisibleKit(
                           instalado.versionKit)) // r255-08.1
                + " (\(nivel)). El juego no cambia "
                + "hasta que lo construyas."
        } catch {
            aviso = "No se ha instalado el kit de "
                + "\(Self.sinComillasAngulares(preparado.entrada.nombre)): "
                + Self.textoErrorKit(error)
        }
        trabajoKits.instalando = nil
        instalandoAqui = false
    }

    @ViewBuilder
    private func contenido(_ seccion: String) -> some View {
        switch seccion {
        case "Biblioteca": biblioteca
        case "Consola": consola
        case "Gráficos": graficos
        case "Controles": controles
        case "Pantallas": pantallas
        case "Usuarios": usuarios
        case "App": app
        case "Ayuda": ayuda
        case "Desarrollador": desarrollador
        default: acercaDe
        }
    }

    @ViewBuilder private var biblioteca: some View {
        // Listos y tiempo cacheados por
        // generación de biblioteca
        // (r183-07.10): la pasada
        // recorría los hasta 10 000
        // juegos en cada render de esta
        // sección. Mismos conteos y
        // mismo texto de tiempo.
        // Una sola lectura del resumen
        // (r186-07.2): listos, segundos y
        // juegos con tiempo se pedían en
        // tres accesos (cada uno con su
        // tupla e índices) por render de
        // la sección. Mismos conteos.
        let resumenTiempo =
            tienda.resumenTiempoBiblioteca
        let listosBiblioteca = resumenTiempo.listos
        let segundosBiblioteca =
            resumenTiempo.segundos
        let juegosConTiempo =
            resumenTiempo.juegosConTiempo
        // Bloqueo/carpeta/escaneo una vez
        // (r190-07.8): se releían tres y
        // tres veces en las filas de esta
        // sección por render. Mismas filas.
        let reabrirBloqueadoAhora = reabrirBloqueado
        let carpetaElegidaAhora =
            tienda.configuracion.carpetaElegida
        let escaneandoAhora = tienda.escaneando
        let totalTiempoBiblioteca: String? =
            segundosBiblioteca > 0
            ? TiempoJugado.texto(
                segundos: segundosBiblioteca)
                + " en \(numeroEspanol(juegosConTiempo)) " // r267-07.1
                + (juegosConTiempo == 1
                    ? "juego" : "juegos")
            : nil
        Section("Carpetas") {
            LabeledContent("Carpeta de juegos",
                           value: tienda.configuracion.nombreCarpetaJuegos ?? "Sin elegir")
            Button("Configuración inicial (carpetas, claves, firmware)") {
                tienda.reabrirConfiguracion()
            }
            .disabled(reabrirBloqueadoAhora)
            .accessibilityHint("Abre la configuración inicial de carpetas, claves y firmware.")  // r126-07.8
            // Motivo en la etiqueta (r116-07.7),
            // como «Cerrar» de r113-07.8: apagado,
            // en VoiceOver solo se oía su título.
            .accessibilityLabel(
                reabrirBloqueadoAhora
                    ? "Configuración inicial (carpetas, "
                        + "claves, firmware): "
                        + motivoReabrirBloqueado
                    : "Configuración inicial (carpetas, "
                        + "claves, firmware)")
            if reabrirBloqueadoAhora {
                nota(motivoReabrirBloqueado.prefix(1).uppercased()
                     + motivoReabrirBloqueado.dropFirst()
                     + ": termina eso antes de abrir la configuración inicial, o su aviso se perdería.")
            }
            Button("Volver a escanear") { tienda.escanear() }
                .accessibilityHint("Vuelve a buscar juegos en tu carpeta de juegos.")  // r126-07.8
                .disabled(!carpetaElegidaAhora || escaneandoAhora)
                // Motivo en la etiqueta (r116-07.7),
                // como «Cerrar»: sin carpeta o
                // escaneando, solo se oía el título.
                .accessibilityLabel(
                    !carpetaElegidaAhora
                        ? "Volver a escanear: elige "
                            + "primero tu carpeta de "
                            + "juegos en la configuración "
                            + "inicial"
                        : escaneandoAhora
                            ? "Volver a escanear: ya se "
                                + "está escaneando"
                            : "Volver a escanear")
            // Apagado con su motivo (r113-07.9): sin
            // carpeta elegida el botón salía en gris
            // y nada decía que primero hay que
            // elegirla en la configuración inicial
            // (escaneando ya lo dice SenalEscaneo).
            if !carpetaElegidaAhora {
                nota("Elige primero tu carpeta de juegos en la configuración inicial para poder escanearla.")
            }
            SenalEscaneo()
            LabeledContent("Packs construidos",
                           value: "Archivos › Peanuts › packs")
            LabeledContent("Carpeta de partidas",
                           value: "Archivos › Peanuts › saves")
            nota("Visibles en Archivos, una subcarpeta por ID del juego. Elegir otra carpeta externa de partidas con selector aún no está: la ruta del motor es esa.")
            // Carpetas tipadas del original (juegos,
            // actualizaciones/DLC, construcción, partidas,
            // frontend e imágenes del frontend), cada una
            // con su selector y varias de juegos en una
            // biblioteca: en iOS solo la de juegos tiene
            // selector hoy. Se declaran fila a fila en vez
            // de omitirlas; nada se lee fuera de lo que
            // elijas.
            LabeledContent("Carpeta de actualizaciones y DLC",
                           value: "Sin elegir")
            LabeledContent("Carpeta de construcción",
                           value: "Sin elegir")
            LabeledContent("Carpeta de imágenes del frontend",
                           value: "Sin elegir")
            LabeledContent("Carpeta del frontend",
                           value: "Sin elegir")
            nota("Sin efecto en iOS todavía: como en el original deberían elegirse aquí con su selector (y admitir varias carpetas de juegos); en iOS todavía no están esos selectores ni el escaneo de varias carpetas. Mete actualizaciones y DLC en tu carpeta de juegos.")
        }
        Section("Construcción") {
            Toggle("Solo mientras carga", isOn: $tienda.ajustes.soloCargando)
            Toggle("Construir de noche", isOn: $tienda.ajustes.construirNocturno)
            nota("Sin efecto en iOS todavía: la construcción va en primer plano y es reanudable; estos ajustes se guardan y se aplicarán con el motor de construcción.")
        }
        Section("PC") {
            Toggle("Ignorar PC", isOn: $tienda.ajustes.ignorarPCs)
            nota("Sin efecto en iOS todavía: se guarda; se aplicará cuando la construcción lea los PC de cada juego.")
        }
        Section("Espacio") {
            Toggle("Cargar NSP/XCI directamente", isOn: $tienda.ajustes.directoNSP)
            nota("Sin efecto en iOS todavía: se guarda, pero hoy construir y jugar no leen tu NSP/XCI directamente sin segunda copia.")
            LabeledContent("Juegos encontrados", value: numeroEspanol(juegosEncontrados(tienda))) // r260-07.5
            LabeledContent("Almacenamiento",
                           value: textoCantidad(
                        listosBiblioteca,
                        "listo", "listos"))
            // Free up space del original: qué borra
            // exactamente allí no está en este árbol y
            // borrar a ciegas packs o partidas no es
            // liberar espacio. Se declara, no se finge.
            LabeledContent("Liberar espacio",
                           value: "Aún no en iOS")
            nota("«Liberar espacio» del original aún no está en iOS y «Almacenamiento» todavía no enseña el tamaño real de packs y partidas, solo cuántos juegos están listos. Nada se borra desde aquí.")
        }
        // PlayTime.totalLine: la fila solo sale una vez se ha
        // jugado a algo («86 h en 7 juegos»).
        // Una sola pasada (r154-07.7): el
        // if let y el value leían tiempoTotal
        // dos veces y cada acceso recorre la
        // biblioteca entera (10 000).
        if let total = totalTiempoBiblioteca {
            Section("Tiempo jugado") {
                LabeledContent("Jugado", value: total)
            }
        }
    }

    /// La muestra de avisos (Popups.SAMPLE_*): tantos como
    /// caben a la vez y uno más que espera su turno.
    // Tabla una vez (r154-07.8): la muestra
    // reconstruía el array de tuplas, el
    // prefix copiado y la concatenación en
    // cada render. PopupQueue.samples: de
    // uno en uno enseña uno; si no, los que
    // caben y uno más que espera su turno,
    // con su texto. Aquí salían dos con «de
    // uno en uno» y nunca el que espera
    // (r60). Mismas filas: las primeras
    // `cuentaMuestraPopups - 1` de la tabla
    // y, si caben más de uno, la que espera
    // al final; con uno solo, solo la
    // primera, sin la que espera.
    private static let muestraPopupsTodas:
        [(String, String?, String)] = [
            ("Los avisos se ven así", nil, "info.circle"),
            ("Algo salió bien", nil, "checkmark.circle"),
            ("Un aviso se queda más tiempo", nil,
             "exclamationmark.circle"),
            ("Un aviso puede tener segunda línea",
             "Más tranquila, debajo", "info.circle"),
        ]
    private static let muestraPopupEspera:
        (String, String?, String) =
        ("Este esperó su turno", nil, "info.circle")

    private var cuentaMuestraPopups: Int {
        let caben: Int = tienda.ajustes.avisosALaVez
        if caben <= 1 { return 1 }
        return min(Self.muestraPopupsTodas.count, caben) + 1
    }

    /// La línea de la fila de Experiencia suave
    /// (SmoothItems.rowLine, en español).
    private var lineaSuave: String {
        let a = tienda.ajustes
        guard a.experienciaSuave else {
            return "Apagada. Enciéndela para un inicio y un juego sin registros ni avisos."
        }
        // Sin array ni filter (r155-07.9).
        let elegidas = (a.suavePantallaInicio ? 1 : 0)
            + (a.suavePreparandoGraficos ? 1 : 0)
            + (a.suaveDriverGraficos ? 1 : 0)
        if elegidas == 3 {
            return "Encendida. Un inicio tranquilo y sin avisos sobre el juego. Elige cada parte debajo."
        }
        if elegidas == 0 {
            return "Encendida, pero no hay nada elegido debajo."
        }
        return "Encendida. \(elegidas) de 3 partes de debajo elegidas."
    }

    private var tiempoTotal: String? {
        // Cacheado por generación
        // (r183-07.10): cada acceso
        // recorría la biblioteca entera
        // (10 000), también desde el
        // buscador. Mismo texto.
        // Una sola lectura (r186-07.2),
        // como la sección Biblioteca.
        let resumenTiempo =
            tienda.resumenTiempoBiblioteca
        let segundos = resumenTiempo.segundos
        guard segundos > 0 else { return nil }
        let juegos = resumenTiempo.juegosConTiempo
        return TiempoJugado.texto(segundos: segundos)
            + " en \(numeroEspanol(juegos)) \(juegos == 1 ? "juego" : "juegos")" // r267-07.1
    }

    @ViewBuilder private var consola: some View {
        // Bloqueo una vez (r190-07.8),
        // como en Biblioteca.
        let reabrirBloqueadoAhora = reabrirBloqueado
        Section("Claves y firmware") {
            LabeledContent("Claves (prod.keys)",
                           value: tienda.configuracion.nombreClaves ?? "Faltan")
            LabeledContent("Firmware",
                           value: tienda.configuracion.nombreFirmware ?? "Falta")
            Button("Cambiar en la configuración inicial") {
                tienda.reabrirConfiguracion()
            }
            .disabled(reabrirBloqueadoAhora)
            .accessibilityHint("Abre la configuración inicial para cambiar claves y firmware.")  // r126-07.8
            // Motivo en la etiqueta (r116-07.7),
            // como en Biblioteca y «Cerrar».
            .accessibilityLabel(
                reabrirBloqueadoAhora
                    ? "Cambiar en la configuración "
                        + "inicial: "
                        + motivoReabrirBloqueado
                    : "Cambiar en la configuración inicial")
            if reabrirBloqueadoAhora {
                nota(motivoReabrirBloqueado.prefix(1).uppercased()
                     + motivoReabrirBloqueado.dropFirst()
                     + ": termina eso antes de abrir la configuración inicial, o su aviso se perdería.")
            }
            nota("Solo tus propios archivos, volcados de tu consola. Nunca salen del iPhone.")
        }
        Section("Idioma") {
            // «Idioma del teléfono» es el defecto del original
            // (GameLanguage: se mapea al código de consola más
            // cercano; si la consola no lo tiene, inglés EE. UU.);
            // el resto son sus 18 códigos, guardados como código.
            Picker("Idioma de la consola", selection: $tienda.ajustes.idiomaConsola) {
                // Con el resuelto, como GameLanguage.label:
                // «Idioma del teléfono · Español (España)» (r62).
                Text(CatalogoInterruptores.etiquetaTelefono)
                    .tag("Idioma del teléfono")
                ForEach(Self.idiomasConsola.indices,
                        id: \.self) { indice in
                    Text(Self.idiomasConsola[indice].1)
                        .tag(Self.idiomasConsola[indice].0)
                }
            }
        }
        Section {
            nota("Son los valores «Predeterminado» de cada juego: al arrancar mandan si el juego no fija los suyos; lo que pongas en tu env.txt o en el entorno extra gana.")
        }
        Section("Reloj") {
            // Hora y fecha una vez por
            // render (r191-07.6):
            // esConcreta construía la fecha
            // (componentes + calendario)
            // en el get del Picker y otra
            // vez para enseñar el
            // DatePicker, que la construía
            // una tercera en su get.
            // Misma hora y misma fecha.
            let horaGuardada =
                tienda.ajustes.horaDelDiaGlobal
            let fechaConcreta =
                HoraConsola.fecha(de: horaGuardada)
            // TimeOfDay: una fecha y hora concretas o el reloj
            // del teléfono; el reloj del juego corre desde ahí
            // en el próximo arranque (DM_TIME). Sin presets.
            Picker("Hora del día", selection: Binding<String>(
                get: { fechaConcreta != nil
                    ? "concreta" : "telefono" },
                set: { nuevo in
                    tienda.ajustes.horaDelDiaGlobal = nuevo == "concreta"
                        ? HoraConsola.texto(de: Date())
                        : HoraConsola.relojTelefono
                })) {
                Text("Elegir fecha y hora…").tag("concreta")
                Text("El reloj del teléfono").tag("telefono")
            }
            if fechaConcreta != nil {
                DatePicker("Fecha y hora", selection: Binding<Date>(
                    get: { fechaConcreta ?? Date() },
                    set: { tienda.ajustes.horaDelDiaGlobal =
                        // Los segundos guardados no se
                        // pierden al tocar el picker, que
                        // no los enseña (r108-07.5).
                        HoraConsola.texto(
                            de: $0,
                            conservandoSegundosDe:
                                tienda.ajustes
                                    .horaDelDiaGlobal) }))
                    // En español y gregoriano, como el resto
                    // de fechas: el picker seguía el idioma
                    // y el calendario del iPhone (año 2569
                    // con el budista) en medio de la UI
                    // española (r59, gemelo de r58).
                    .environment(\.locale,
                                 Self.localeEspanol)
                    .environment(\.calendar,
                                 Self.calendarioGregoriano)
                    // Qué hace la fecha
                    // (r120-07.10), gemelo de
                    // r119-07.10: la nota lo
                    // dice en pantalla y en
                    // VoiceOver solo se oía
                    // la fecha del picker.
                    .accessibilityHint(
                        "El próximo juego arranca "
                        + "con su reloj en esa "
                        + "fecha y hora y sigue "
                        + "corriendo desde ahí")
                nota("El próximo juego arranca con su reloj en esa fecha y hora y sigue corriendo desde ahí. El reloj del teléfono no se toca.")
            }
        }
    }

    @ViewBuilder private var graficos: some View {
        Section("Driver") {
            LabeledContent("Driver de GPU", value: "Metal")
            nota("En iOS no hay drivers Turnip descargables: los gráficos van directos a Metal. Sin fingir drivers.")
        }
        Section("Imagen") {
            // Resolution del original: fila ausente en
            // iOS (la escala de abajo no es esa fila).
            // Se declara en vez de omitirla; sus valores
            // y herencia exactos no están en este árbol
            // y no se inventan.
            LabeledContent("Resolución",
                           value: "Aún no en iOS")
            // Sin elección global manda el perfil de cada juego,
            // como el original (ScreenMode.global = -1).
            Picker("Modo consola", selection: Binding<String>(
                get: { tienda.ajustes.modoConsolaGlobalEleccion?.rawValue
                    ?? "El de cada juego" },
                set: { tienda.ajustes.modoConsolaGlobalEleccion =
                    AjustesJuego.ModoConsola(rawValue: $0) })) {
                Text("El de cada juego").tag("El de cada juego")
                ForEach(Self.modosConsola, id: \.self) {
                    Text($0.rawValue).tag($0.rawValue)
                }
            }
            // Pasos exactos del original, sin 1,75 (ResScale).
            Picker("Escala de resolución",
                   selection: $tienda.ajustes.escalaResolucionGlobal) {
                ForEach(EscalaResolucion.pasos, id: \.self) { paso in
                    Text(paso == 1.0 ? "1x (el del juego)"
                         : EscalaResolucion.texto(paso)).tag(paso)
                }
            }
            nota("Bajar de 1x manda en el arranque (DM_RENDER_SCALE). Subir de 1x no tiene lector en iOS: se guarda, sin efecto en iOS.")
            Picker("Reescalador", selection: $tienda.ajustes.reescaladorGlobal) {
                ForEach(Self.reescaladores, id: \.self) { Text($0.rawValue).tag($0) }
            }
            nota("MetalFX es el equivalente en iOS de SGSR/FSR del original y es el único con lector propio (DM_PRESENT_UPSCALE/DM_UPSCALER). Nativo deja el reescalador del juego; Bilineal y Vecino más cercano hoy hacen lo mismo que Nativo en el arranque (present bilineal y reescalador del juego): el bilineal interno y el vecino del original no tienen lector en iOS, sin efecto en iOS.")
            Picker("Nitidez", selection: $tienda.ajustes.nitidezGlobal) {
                ForEach(Nitidez.pasos.indices,
                        id: \.self) { indice in
                    Text(Nitidez.pasos[indice].nombre)
                        .tag(Nitidez.pasos[indice].valor)
                }
            }
            nota("Sin efecto en iOS todavía: en el original la nitidez solo sale con FSR 1 y es de su reescalador Vulkan; el present Metal aún no la lee. Cada juego puede fijar la suya en su página, en Gráficos.")
            // Los 6 modos del original (CrtFilter.MODES): el
            // valor por defecto de cada juego.
            Picker("Filtro CRT", selection: $tienda.ajustes.filtroCRTModo) {
                ForEach(FiltroCRT.modos.indices,
                        id: \.self) { indice in
                    Text(FiltroCRT.modos[indice]).tag(indice)
                }
            }
            Toggle("Filtro CRT en el panel companion",
                   isOn: $tienda.ajustes.filtroCRTCompanion)
            // «El interruptor de arriba» (r116-07.8):
            // está encima de la nota, no debajo.
            nota("Como en Android, pero la imagen principal de iOS (Metal) aún no lo lee y no cambia la imagen del juego; sobre el panel companion sí se dibuja si el interruptor de arriba está encendido. Cada juego puede fijar el suyo en su página, en Gráficos.")
            // Por rango (Prefs.DRS): el defecto de cada juego.
            Picker("Resolución dinámica",
                   selection: $tienda.ajustes.resolucionDinamicaIndiceGlobal) {
                ForEach(ResolucionDinamica.minimos.indices,
                        id: \.self) { indice in
                    Text(ResolucionDinamica.texto(indice)).tag(indice)
                }
            }
            nota("El tamaño de render más bajo, hasta el 100 %; solo actúa en los juegos con filas de resolución dinámica en su perfil, como en el original.")
        }
        Section("Velocidad") {
            // Como Prefs.fpsCap: Predeterminado (cada juego,
            // su perfil) es el defecto y los únicos valores
            // globales son 60/30/20/15 o el del juego;
            // 40/45/90/120 solo existen por juego.
            Picker("Límite de fps", selection: Binding<Int>(
                get: { tienda.ajustes.limiteFpsGlobal ?? -1 },
                set: { nuevo in
                    tienda.ajustes.limiteFpsGlobal =
                        nuevo < 0 ? nil : nuevo
                    tienda.ajustes.limiteFpsGlobalFijado = true
                })) {
                Text("Predeterminado (el de cada juego)").tag(-1)
                Text("El del juego").tag(0)
                ForEach(Self.limitesFpsGlobal, id: \.self) {
                    Text("\($0)").tag($0)
                }
            }
            nota("Predeterminado: manda el defecto del perfil de cada juego (su límite de fotogramas, o 60 en los que solo marcan el ritmo de presentación) y ese defecto gana a este global, como en el original; en los demás juegos este global es su límite, salvo si su perfil ofrece modos concretos y el global no está entre ellos (entonces manda el objetivo de su perfil). 40, 45, 90 y 120 solo se eligen por juego, en su página, en Gráficos, y solo si su perfil los ofrece.")
            Toggle("Generación de fotogramas",
                   isOn: $tienda.ajustes.generacionFotogramasGlobal)
            nota("Sin Lossless.dll: en iOS viaja como DM_FRAMEGEN al arranque, el método sobre Metal; cada juego puede apagarlo en su página.")
            // Frame generation options del original:
            // ausentes en iOS y declaradas; sus valores
            // exactos no están en este árbol.
            LabeledContent("Opciones de generación de fotogramas",
                           value: "Aún no en iOS")
            Toggle("Usar núcleos rápidos", isOn: $tienda.ajustes.nucleosRapidosGlobal)
            Toggle("Aprender shaders jugando", isOn: $tienda.ajustes.aprenderShaders)
            nota("Sin efecto en iOS todavía: los núcleos rápidos ya van por la prioridad del motor y la caché Metal no lee el aprendizaje de shaders de Android; se guardan como valores «Predeterminado» de cada juego.")
            Picker("Superposición", selection: $tienda.ajustes.overlay) {
                ForEach(OverlaySuperficie.presets, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Toggle("Mostrar fps", isOn: $tienda.ajustes.mostrarFps)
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
            nota("La píldora, como en el original: Mínimo solo fps; Normal añade la temperatura; Completo añade gráfico, 1 % más bajo, batería y RAM (el consumo no tiene fuente en iOS y el tiempo por fotograma va en la tabla, no en la píldora). "
                     // Los interruptores solo salen
                     // con Personalizado (r117-07.6),
                     // como la muestra de r116-07.8:
                     // la nota los prometía «de
                     // arriba» también sin estar.
                     + (tienda.ajustes.overlay
                            == "Personalizado"
                        ? "Personalizado son tus líneas propias, elegidas con los interruptores de arriba. "
                        : "Personalizado son tus líneas propias, elegidas con los interruptores que salen al elegirlo. ")
                     + "«Mostrar fps» apaga solo la línea de fps, no la píldora entera; Apagado conserva el ajuste elegido. Estos son los valores «Predeterminado» de cada juego; en sus diálogos van primero. Calidad original por defecto.")
        }
    }

    @ViewBuilder private var controles: some View {
        Section("Mandos") {
            LabeledContent("Mandos conectados",
                           value: "Ajustes de iOS")
            nota("Los mandos Bluetooth/USB se gestionan en Ajustes de iOS. La asignación de botones es por juego, como en el original: en la página de cada juego, en Controles, botón a botón; en el juego, desde el menú de sesión o el rápido, y se aplica al momento.")
        }
        Section("Táctil") {
            NavigationLink("Mando en pantalla (disposición global)") {
                EditorTactilView(juegoID: nil)
            }
            .accessibilityHint("Abre el editor de la disposición global del mando en pantalla.")  // r126-07.8
            nota("La disposición global se hereda por juego; cada juego puede tener la suya en su página, en Controles.")
        }
        Section("En el juego") {
            Toggle("Panel en el juego", isOn: $tienda.ajustes.panelEnJuego)
            Picker("Botón de menú rápido", selection: Binding(
                get: { Self.botonMenuValido(tienda.ajustes.botonMenuRapido) },
                set: { tienda.ajustes.botonMenuRapido = $0 })) {
                ForEach(Self.botonesMenuRapido,
                        id: \.self) {
                    Text($0).tag($0)
                }
            }
            nota("Como el original: el panel se abre con Inicio del mando o con − y + mantenidos, ambos por defecto. Sin efecto en iOS todavía: se guarda, pero ningún mando lo lee aún; el panel sí manda en la vista previa y sobre el juego real.")
            Toggle("Empezar en pausa", isOn: $tienda.ajustes.empezarPausado)
            nota("Al abrir un juego empieza en pausa, en la vista previa y sobre el juego real.")
        }
        Section("Menú en el juego") {
            Picker("Tamaño del menú", selection: $tienda.ajustes.tamanoMenu) {
                ForEach(Self.tamanosMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Picker("Texto del menú", selection: $tienda.ajustes.textoMenu) {
                ForEach(Self.tamanosMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Picker("Se abre como", selection: $tienda.ajustes.menuAbreComo) {
                ForEach(Self.aperturasMenu, id: \.self) {
                    Text($0).tag($0)
                }
            }
            nota("Tamaño y texto mandan en los menús en el juego (ancho y paso de texto del original). En iOS los menús son siempre dos (sesión a la izquierda, rápido a la derecha); «Un menú a la derecha» aún no tiene lector y se guarda sin cambiar nada.")
        }
    }

    @ViewBuilder private var pantallas: some View {
        Section("Companion") {
            Toggle("Companion junto al juego",
                   isOn: $tienda.ajustes.companionJuntoAlJuego)
            nota("Sin efecto en iOS todavía: una sola pantalla en el iPhone, el companion es un panel deslizable sobre el juego y no una segunda pantalla fingida; este ajuste se guarda pero nada lo lee aún. El tamaño del panel de cada juego sí manda en la vista previa y sobre el juego real.")
            Picker("Juegos sin companion", selection: $tienda.ajustes.juegoSinCompanion) {
                ForEach(Self.sinCompanion, id: \.self) {
                    Text($0).tag($0)
                }
            }
            nota("Sin frame companion, el panel enseña lo elegido: estadísticas en vivo, la carátula o nada, como el original.")
            Toggle("Igualar brillo de la pantalla principal",
                   isOn: $tienda.ajustes.igualarBrilloCompanion)
            // r240 (r238 02-7): en el iPhone el panel va sobre
            // la misma pantalla que el juego, asi que ya
            // comparte su brillo por construccion; no hay una
            // segunda pantalla cuyo brillo igualar ni se debe
            // tocar el de todo el telefono. Se guarda para
            // paridad con el original.
            nota("En el iPhone el panel va sobre la misma pantalla que el juego y ya comparte su brillo; el ajuste se guarda como en el original.")
            // Filas de Pantallas del original sin
            // equivalente en una sola pantalla: se
            // declaran una a una (conflicto declarado,
            // no paridad fingida con una segunda
            // pantalla inventada).
            LabeledContent("Pantalla inferior",
                           value: "Panel en el juego")
            LabeledContent("Intercambiar pantallas",
                           value: "No existe en iOS")
            LabeledContent("Companion en una TV",
                           value: "Aún no en iOS")
            LabeledContent("TV y monitores",
                           value: "AirPlay es espejo")
            LabeledContent("Organizar pantallas",
                           value: "No existe en iOS")
            nota("En el iPhone hay una sola pantalla y el companion es un panel sobre el juego: pantalla inferior, intercambiar y organizar pantallas no existen como tales en iOS. Companion en una TV y TV/monitores tampoco están: AirPlay solo espeja la pantalla entera.")
        }
        Section("Imagen") {
            Picker("Forma", selection: $tienda.ajustes.formaPantalla) {
                ForEach(Self.formasPantalla, id: \.self) {
                    Text($0).tag($0)
                }
                if tienda.ajustes.formaPantalla == "Rellenar" {
                    Text("Rellenar (guardado, sin efecto en iOS)")
                        .tag("Rellenar")
                }
            }
            // En columna en tamanos accesibles
            // (r248-07.3): etiqueta, deslizador
            // y % en fila dejaban el recorrido
            // del deslizador en nada.
            let disposicionTamano = tamanoTexto
                .isAccessibilitySize
                ? AnyLayout(VStackLayout(
                    alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout())
            disposicionTamano {
                // % ligado una vez (r186-07.10):
                // normalizado y la interpolación
                // se montaban dos veces por
                // render (VoiceOver y texto),
                // además del get vivo del
                // deslizador. Mismo %.
                let porcentajeTamano =
                    "\(Int(TamanoImagen.normalizado(tienda.ajustes.tamanoPantalla) * 100)) %"
                // La etiqueta del deslizador ya lo
                    // anuncia (r114-07.5, gemelo del %
                    // de r113-07.7): este texto era una
                    // parada igual antes que él.
                Text("Tamaño")
                    .accessibilityHidden(true)
                Slider(value: Binding(
                    get: { TamanoImagen.normalizado(
                        tienda.ajustes.tamanoPantalla) },
                    set: { tienda.ajustes.tamanoPantalla =
                        TamanoImagen.normalizado($0) }),
                       in: TamanoImagen.minimo...TamanoImagen.maximo,
                       step: TamanoImagen.paso)
                    .accessibilityLabel("Tamaño de la imagen")
                    .accessibilityValue(porcentajeTamano)
                    // Rango y paso (r119-07.10):
                    // la nota los dice en
                    // pantalla y en VoiceOver
                    // solo se oía el %.
                    .accessibilityHint(
                        "De 50 a 100 %, de 5 en 5; "
                        + "por debajo del 60 % el "
                        + "front lo deja en 60 %")
                Text(porcentajeTamano)
                    .monospacedDigit()
                    // El deslizador ya anuncia su valor
                    // (r113-07.7): este % suelto era una
                    // segunda parada igual en VoiceOver.
                    .accessibilityHidden(true)
            }
            Picker("Posición", selection: $tienda.ajustes.posicionPantalla) {
                ForEach(Self.posicionesPantalla, id: \.self) {
                    Text($0).tag($0)
                }
            }
            nota("Estos son los valores «Predeterminado» de cada juego: en su página, en Gráficos, cada uno puede fijar forma, tamaño y posición propios, como el Display del original. Tamaño en los pasos del original (50–100 % de 5 en 5) y posición mandan en vivo y al arrancar; por debajo del 60 % el front lo deja en 60 %. La forma no tiene lector en iOS (sin efecto en iOS): Estirar se guarda sin cambiar la imagen; rellenar de verdad es «Forma de la pantalla» en Relación de aspecto de cada juego, en los que traen plan o cámara.")
        }
        Section("Pantalla") {
            // Las 4 del original (Prefs.ROTATION_NAMES), en su
            // orden; Horizontal es el defecto.
            Picker("Rotación de pantalla", selection: $tienda.ajustes.rotacionPantalla) {
                ForEach(Self.rotacionesPantalla, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Toggle("Mantener pantalla encendida preparando",
                   isOn: $tienda.ajustes.pantallaEncendidaPreparando)
            nota("Mantener pantalla encendida preparando manda al construir y escanear: apagado, el autobloqueo de iOS sigue puesto. La rotación aún no tiene lector en iOS y se guarda. Intercambiar pantallas y TV como tal no existen en iOS; AirPlay es espejo.")
        }
    }

    @ViewBuilder private var usuarios: some View {
        Section("Usuarios") {
            NavigationLink("Usuarios (\(numeroEspanol(tienda.superficie.usuarios.count)))") {
                UsuariosView()
            }
            .accessibilityHint("Abre la lista de usuarios.")  // r126-07.9
            NavigationLink("Miis (\(numeroEspanol(tienda.superficie.miis.count)))") {
                MiisView()
            }
            .accessibilityHint("Abre la lista de Miis.")  // r126-07.9
            Toggle("Preguntar «¿Quién juega?» al abrir",
                   isOn: $tienda.superficie.preguntarQuienJuega)
        }
        Section("amiibo") {
            Toggle("amiibo", isOn: $tienda.ajustes.amiiboGlobal)
            NavigationLink("Colección amiibo (\(numeroEspanol(tienda.superficie.amiibos.count)))") {
                AmiiboColeccionView()
            }
            .accessibilityHint("Abre tu colección de amiibo virtuales.")  // r126-07.9
            nota("Apagado por defecto, como el original. amiibo virtual por juego, sin NFC fingido.")
        }
    }

    @ViewBuilder private var app: some View {
        Section("Para tus juegos") {
            LabeledContent("Kits de construcción (.pnk)",
                           value: textoCantidad(
                        // Solo con archivo (r110-07.8):
                        // un registro cuyo .pnk se borró
                        // seguía sumando como importado.
                        // Sin array intermedio por
                        // render (r147-07.7).
                        tienda.ajustes.kitsImportados
                            .reduce(0) {
                                $0 + (existeKitRegistrado($1)
                                      ? 1 : 0)
                            },
                        "importado", "importados"))
            Toggle("Buscar kits nuevos", isOn: $buscarKitsFeed)
                .onChange(of: buscarKitsFeed) { _, nuevo in
                    // Solo si difiere (r110-07.9): releer
                    // el espejo al aparecer disparaba el
                    // onChange y permitir(mismo valor)
                    // reprogramaba el BGTask aplazándolo.
                    if FeedKits.permitido != nuevo {
                        FeedKits.permitir(nuevo)
                    }
                }
            nota("Una vez al día en una red sin coste ni datos reducidos (Wi-Fi normal; un punto de acceso personal cuenta como datos), desde peanuts-kits en GitHub: en segundo plano si iOS lo permite (BGTask; en LiveContainer puede no correr) y al abrir la app si toca. Cada kit se comprueba antes de usarlo; si no viene firmado, te pedirá otro sí antes de instalarlo. Apagado: nada se busca solo; «Buscar kits ahora» sí busca a petición tuya, y cada kit sigue pidiendo tu sí. También se importan desde la pestaña Importar.")
            if buscarKitsFeed {
                Picker("Kits por adelantado",
                       selection: $modoKitsFeed) {
                    Text("Para mis juegos").tag("mine")
                    Text("Para todos los juegos").tag("all")
                    Text("Solo al construir").tag("build")
                }
                .onChange(of: modoKitsFeed) { _, nuevo in
                    if FeedKits.modo != nuevo {
                        FeedKits.modo = nuevo
                        // «Solo al construir» cancela la
                        // tarea de fondo y salir de ese
                        // modo la vuelve a pedir
                        // (r112-08.17): sin esto quedaba
                        // la pedida de antes, o ninguna.
                        FeedKits.programarTareaFondo()
                    }
                }
            }
            Toggle("Kits para la próxima versión", isOn: $kitsSiguientes)
                .onChange(of: kitsSiguientes) { _, nuevo in
                    if FeedKits.boolEstricto(
                        "pnk_feed.kits_next",
                        defecto: true) != nuevo {
                        UserDefaults.standard.set(
                            nuevo, forKey: "pnk_feed.kits_next")
                    }
                }
            Toggle("Companions automáticos",
                   isOn: $companionsAutomaticos)
                .onChange(of: companionsAutomaticos) { _, nuevo in
                    if FeedKits.boolEstricto(
                        "pnk_feed.companions_auto") != nuevo {
                        UserDefaults.standard.set(
                            nuevo,
                            forKey: "pnk_feed.companions_auto")
                    }
                }
            if buscarKitsFeed || companionsAutomaticos {
                Toggle("Usar datos móviles",
                       isOn: $datosMovilesFeed)
                    .onChange(of: datosMovilesFeed) { _, nuevo in
                        if FeedKits.datosMoviles != nuevo {
                            FeedKits.datosMoviles = nuevo
                        }
                    }
            }
            nota("Como el original: los kits que esperan a la próxima versión de la app también se bajan por adelantado (encendido por defecto), y los companions se instalan y actualizan solos una vez al día. Sin efecto en iOS todavía: se guardan, pero la descarga de iOS aún no los lee. «Usar datos móviles» es la puerta de ambos: apagado, lo automático solo va por una red sin coste ni datos reducidos —un punto de acceso personal no cuenta como Wi-Fi a estos efectos—, también los companions; encendido, también va con datos reducidos.")
            if trabajoKits.buscando {
                // En columna en tamaños
                // accesibles (r258-08.4).
                let disposicionBuscando =
                    tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(
                        alignment: .leading,
                        spacing: 8))
                    : AnyLayout(HStackLayout(
                        spacing: 8))
                disposicionBuscando {
                    ProgressView()
                    Text("Buscando kits…")
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Buscando kits")
            }
            Button(trabajoKits.buscando
                   ? "Buscando…" : "Buscar kits ahora") {
                // Ya busca el fondo (r111-07.9):
                // encender «Buscando…»/«Cancelar
                // búsqueda» aquí era falso, el cancelar
                // no paraba la de fondo y al instante
                // volvía a ofrecerse.
                if FeedKits.hayBusquedaEnCurso {
                    aviso = "Ya hay una búsqueda de "
                        + "kits en curso."
                    return
                }
                trabajoKits.buscando = true
                focoKits = "cancelar-busqueda"
                trabajoKits.tareaBusqueda = Task {
                    let resultado = await FeedKits.sincronizar(
                        aPeticionDelJugador: true)
                    // Ya buscaba otro (fondo u otra
                    // instancia): su respuesta es la
                    // guardada con error y pisaba la
                    // instantánea enseñada (r110-08.18).
                    // Ni al cancelar (r112-07.7): la
                    // respuesta es la guardada con el
                    // aviso de cancelada y pisaba la
                    // instantánea enseñada, más nueva.
                    // Si se aplica o se descarta
                    // (r250-08.1): el anuncio de
                    // abajo decía el error/conteo
                    // del resultado descartado,
                    // no lo que queda en la lista.
                    let aplicado = feedKits == nil
                        || (resultado.error
                            != "Ya hay una búsqueda de kits en curso."
                            && resultado.error
                            != "Búsqueda cancelada: se queda la instantánea anterior.")
                    if aplicado {
                        feedKits = resultado
                    }
                    trabajoKits.marcaFeedCargado =
                        FeedKits.ultimaBusqueda?
                        .timeIntervalSince1970 ?? 0
                    trabajoKits.buscando = false
                    trabajoKits.tareaBusqueda = nil
                    // Fin anunciado (r248-08.4): el
                    // resultado (o el error) solo
                    // aparecia en la lista y con
                    // VoiceOver habia que recorrerla
                    // para saber si la busqueda
                    // termino o fallo; el foco ya
                    // vuelve al boton (r240-08.1).
                    AccessibilityNotification
                        .Announcement(
                            aplicado
                            ? (resultado.error.map {
                                "Búsqueda de kits "
                                    + "terminada con "
                                    + "error: " + $0
                            } ?? "Búsqueda de kits "
                                + "terminada: "
                                + textoCantidad(
                                    resultado.entradas
                                        .count,
                                    "kit", "kits")
                                + " en la lista.")
                            : (resultado.error
                                == "Búsqueda cancelada: se queda la instantánea anterior."
                                ? "Búsqueda de kits "
                                    + "cancelada: se "
                                    + "queda la lista "
                                    + "anterior."
                                : "Ya hay una búsqueda "
                                    + "de kits en curso: "
                                    + "se queda la lista "
                                    + "anterior."))
                        .post() // r250-08.1
                }
            }
            .disabled(trabajoKits.buscando)
            // Sin parada duplicada en VoiceOver
            // (r112-07.8): mientras busca ya se
            // anuncia «Buscando kits» arriba.
            .accessibilityHidden(trabajoKits.buscando)
            .accessibilityHint("Busca kits nuevos a petición; no descarga nada sin tu permiso en cada kit.")  // r127-07.6
            .accessibilityFocused($focoKits,
                                  equals: "buscar-kits")
            if trabajoKits.buscando {
                Button("Cancelar búsqueda") {
                    trabajoKits.tareaBusqueda?.cancel()
                }
                .accessibilityHint("Para la búsqueda de kits en curso.")  // r127-07.6
                .accessibilityFocused(
                    $focoKits,
                    equals: "cancelar-busqueda")
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .onAppear {
                // Fuera del hilo principal (r108-08.19):
                // leerla hashea y parsea hasta ~40 MiB.
                // Solo si no se cargó o la última búsqueda
                // cambió desde lo enseñado (r218-07.2): sin
                // caché, feedKits quedaba nil y cada
                // aparición releía/podaba en disco; y con
                // caché, una búsqueda de fondo en este
                // proceso dejaba la lista vieja enseñada
                // hasta reabrir la app.
                let marca = FeedKits.ultimaBusqueda?
                    .timeIntervalSince1970 ?? 0
                if !cargandoFeedGuardado,
                   trabajoKits.marcaFeedCargado != marca {
                    cargandoFeedGuardado = true
                    // Marca de al empezar a leer
                    // (r244-07.2): la guarda de
                    // r229 miraba «!= marca», pero
                    // una búsqueda manual que
                    // terminaba mientras se leía
                    // ponía su marca nueva, también
                    // distinta de la vieja, y la
                    // guardada vieja pisaba su
                    // resultado igual. Solo se
                    // aplica si nadie tocó la marca
                    // mientras se leía.
                    let marcaAlEmpezar =
                        trabajoKits.marcaFeedCargado
                    Task {
                        let guardada = await FeedKits
                            .instantaneaGuardadaEnFondo()
                        if trabajoKits.marcaFeedCargado
                            == marcaAlEmpezar {
                            if let guardada {
                                feedKits = guardada
                            }
                            trabajoKits.marcaFeedCargado
                                = marca
                        }
                        cargandoFeedGuardado = false
                    }
                }
            }
            // Estado del feed (r115-07.10): la
            // instantánea guardada se veía como
            // actual sin su fecha, y el último error
            // guardado no tenía lector en la UI, así
            // que una búsqueda de fondo fallida
            // dejaba la lista vieja sin decirlo.
            if let estado = textoEstadoFeed(feedKits) {
                nota(estado)
            }
            if let feed = feedKits {
                if let error = feed.error {
                    nota(error)
                }
                if feed.entradas.isEmpty {
                    if feed.error == nil {
                        nota("El feed no trae kits para esta app todavía.")
                    }
                } else {
                    // Veredictos indexados una vez
                    // (r146-07.1), no por fila.
                    let veredictos = veredictosKitsFeed()
                    // Base del jugador una vez por
                    // render (r147-07.1), no dos
                    // veces por fila.
                    let baseJugador = baseJugadorFeed()
                    // Tema y veredicto una vez
                    // (r159-07.5): el diccionario
                    // se hasheaba dos veces por
                    // fila y el tema se releía
                    // dentro de cada una.
                    let temaFeed = tema
                    ForEach(feed.entradas) { entrada in
                        let veredicto =
                            veredictos.veredicto(entrada)
                        filaKitFeed(
                            entrada,
                            firmaVerificada:
                                feed.firmaVerificada,
                            yaInstalado: veredicto
                                .yaInstalado,
                            hayRegistrado: veredicto
                                .hayRegistrado,
                            baseJugador: baseJugador,
                            tema: temaFeed)
                    }
                    nota("Solo se bajan archivos de kit; ningún juego cambia hasta que lo actualizas o lo construyes. Nada se descarga sin tu sí en cada kit.")
                }
            }
            nota("Los companions se instalan desde archivo en la página de cada juego, en Pantalla compañera; el panel ya está en cada juego. Los automáticos se guardan arriba, aún sin efecto en iOS.")
        }
        Section("Aspecto") {
            Picker("Vista de inicio", selection: $tienda.ajustes.vistaInicio) {
                ForEach(Self.vistasInicio,
                        id: \.self) { Text($0).tag($0) }
            }
            // Orden del original (Themes.shown): Invierno
            // primero si está desbloqueado, Personalizado al
            // final. Sin desbloquear, Invierno no sale.
            // Invierno sin desbloquear (o un nombre desconocido)
            // lee como Clásico: el selector enseña el efectivo,
            // no una selección vacía.
            // Nombre visible una vez
            // (r191-07.9): el get del
            // Picker y la nota lo buscaban
            // dos veces por render.
            let nombreTema =
                TemaPeanuts.nombreVisible(tienda.ajustes)
            Picker("Tema", selection: Binding<String>(
                get: { nombreTema },
                set: { tienda.ajustes.tema = $0 })) {
                ForEach(TemaPeanuts.nombresEnOrden(
                    inviernoDesbloqueado:
                        tienda.ajustes.temaInviernoDesbloqueado),
                        id: \.self) { nombre in
                    Text(nombre).tag(nombre)
                }
            }
            nota(TemaPeanuts.descripcion(nombreTema))
            if tienda.ajustes.tema == "Personalizado" {
                Picker("Fondo", selection: $tienda.ajustes.temaFondoPersonalizado) {
                    ForEach(TemaPeanuts.fondosPersonalizados, id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Picker("Color de fondo",
                       selection: $tienda.ajustes.temaColorPersonalizado) {
                    ForEach(TemaPeanuts.coloresPersonalizados
                                .indices, id: \.self) { indice in
                        Text(TemaPeanuts
                                .coloresPersonalizados[indice].nombre)
                            .tag(TemaPeanuts
                                .coloresPersonalizados[indice].nombre)
                    }
                }
                // ThemePage: el slider nace en la mínima
                // que el texto necesita y va de 1 en 1 %;
                // desde 0 de 5 en 5 la etiqueta enseñaba
                // un % que no mandaba (r61).
                let minimaAtenuacion = TemaPeanuts
                    .atenuacionMinima(
                        fondo: tienda.ajustes
                            .temaFondoPersonalizado,
                        color: tienda.ajustes
                            .temaColorPersonalizado)
                // Porcentaje una vez
                // (r191-07.9): se montaba para
                // VoiceOver y para el texto,
                // como el tamaño de r190.
                let porcentaje =
                    porcentajeAtenuacion(
                        minima: minimaAtenuacion)
                // En columna en tamanos
                // accesibles (r248-07.3), como
                // el tamano de la imagen.
                let disposicionAtenuacion =
                    tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(
                        alignment: .leading,
                        spacing: 8))
                    : AnyLayout(HStackLayout())
                disposicionAtenuacion {
                    Text("Atenuación")
                        .accessibilityHidden(
                            minimaAtenuacion < 0.95)
                    if minimaAtenuacion < 0.95 {
                        Slider(value: Binding(
                            get: { valorAtenuacion(
                                minima:
                                    minimaAtenuacion) },
                            set: { tienda.ajustes
                                .temaAtenuacionPersonalizado = $0 }),
                               in: minimaAtenuacion...0.95,
                               step: 0.01)
                            .accessibilityLabel("Atenuación")
                            .accessibilityValue(
                                "\(porcentaje) %")
                            // Mínima (r119-07.10):
                            // como el tamaño, el
                            // suelo que la nota
                            // explica no se oía.
                            .accessibilityHint(
                                "Solo puede subir "
                                + "desde la atenuación "
                                + "mínima que el texto "
                                + "necesita para "
                                + "leerse")
                    }
                    Text("\(porcentaje) %")
                        .monospacedDigit()
                        // Con deslizador, su valor ya se
                        // anuncia (r113-07.7); sin él
                        // (mínima en el tope) este % es
                        // la única lectura y se queda.
                        .accessibilityHidden(
                            minimaAtenuacion < 0.95)
                }
                nota("El color se atenúa hacia el fondo al menos lo que el texto necesita para leerse; la atenuación solo puede subir desde ahí, como en el original. La imagen de fondo y los paneles/esquinas/foco del personalizado aún no están en iOS.")
                Picker("Acento", selection: $tienda.ajustes.temaAcentoPersonalizado) {
                    ForEach(TemaPeanuts.acentosPersonalizados, id: \.self) {
                        Text($0).tag($0)
                    }
                }
            }
            Button("Importar tema…") { importandoTema = true }
                // Mientras se lee el elegido
                // (r244-07.1) no se abre otro
                // selector cuya elección se
                // descartaría.
                .disabled(leyendoTema)
                // Motivo en la etiqueta
                // (r255-07.4), como r254-08.5:
                // leyendo el tema anterior solo
                // se oía el título en gris.
                .accessibilityLabel(
                    leyendoTema
                    ? "Importar tema: espera a que "
                        + "termine de leerse el "
                        + "archivo anterior"
                    : "Importar tema")
                // r124-07.10: el efecto solo estaba en la nota.
                .accessibilityHint("Toma el archivo que desbloquea el tema limitado Invierno. Exportar e importar el tema personalizado aún no están.")
            nota("Importar toma el archivo que desbloquea el tema limitado (Invierno), como en el original. Exportar e importar el tema personalizado aún no están.")
        }
        Section("Sensación") {
            Toggle("Vibración", isOn: $tienda.ajustes.vibracionApp)
            Toggle("Movimiento reducido", isOn: $tienda.ajustes.movimientoReducido)
            Toggle("Sonidos de menú", isOn: $tienda.ajustes.sonidosMenu)
            nota("La vibración y el movimiento reducido ya mandan en la app. La vibración de aquí no apaga la del juego o el mando: esa va por juego, en su página, en Controles. Los sonidos de menú, sin efecto en iOS todavía: se guardan y aún no hay sonidos que reproducir.")
        }
        Section("Avisos emergentes") {
            Toggle("Avisos emergentes", isOn: $tienda.ajustes.avisosEmergentes)
            // Los 6 lugares del original (Popups.PLACES), en su
            // orden; Centro arriba es el defecto.
            Picker("Lugar en los juegos", selection: $tienda.ajustes.avisosEnJuegos) {
                ForEach(Self.posicionesAvisos, id: \.self) {
                    Text($0).tag($0)
                }
            }
            // Tiempos del original (Popups.TIMES): 2, 3, 5 u
            // 8 segundos, no un deslizador libre.
            Picker("Tiempo del aviso",
                   selection: $tienda.ajustes.tiempoAviso) {
                ForEach(Self.segundosAvisos, id: \.self) { segundos in
                    Text(plural(Int(segundos), "segundo", "segundos"))
                        .tag(segundos)
                }
            }
            Picker("Tamaño del aviso", selection: $tienda.ajustes.tamanoAviso) {
                ForEach(Self.tamanosMenu, id: \.self) { Text($0).tag($0) }
            }
            // A la vez (Popups.AT_ONCE): hasta cuatro, hasta
            // dos o de uno en uno.
            Picker("Avisos a la vez",
                   selection: $tienda.ajustes.avisosALaVez) {
                Text("Hasta cuatro").tag(4)
                Text("Hasta dos").tag(2)
                Text("De uno en uno").tag(1)
            }
            Toggle("Sonido del aviso", isOn: $tienda.ajustes.sonidoAviso)
            // Muestra condicionada en su nota
            // (r116-07.8): solo sale al cambiar un
            // ajuste con los avisos encendidos.
            nota("Sin efecto en iOS todavía sobre el juego: al cambiar un ajuste de aquí con los avisos emergentes encendidos se muestra la muestra de aquí abajo, como en el original, pero ningún aviso se dibuja aún sobre el juego en marcha ni en la app, y el sonido del aviso tampoco suena; todo se guarda.")
            if muestraAvisos && tienda.ajustes.avisosEmergentes {
                // La muestra del original (Popups.sample): cada
                // tipo una vez, uno con segunda línea y el que
                // espera su turno, según cuántos caben a la vez.
                let cuentaMuestra = cuentaMuestraPopups
                // Tamaño una vez (r192-07.10):
                // cada fila de la muestra lo
                // releía dos veces por render.
                // Misma fuente por fila.
                let tamanoMuestra =
                    tienda.ajustes.tamanoAviso
                ForEach(0..<cuentaMuestra,
                        id: \.self) { indice in
                    let fila = indice
                        < cuentaMuestra - 1
                        || cuentaMuestra == 1
                        ? Self.muestraPopupsTodas[indice]
                        : Self.muestraPopupEspera
                    VStack(alignment: .leading, spacing: 2) {
                        Label(fila.0, systemImage: fila.2)
                        if let segunda = fila.1 {
                            Text(segunda).font(.caption)
                                .foregroundStyle(tema.texto2)
                        }
                    }
                    // Una parada (r118-07.4),
                    // como los progresos
                    // combinados: la segunda
                    // línea era otra parada
                    // suelta tras su aviso.
                    .accessibilityElement(
                        children: .combine)
                    .accessibilityLabel(
                        fila.0
                        + (fila.1.map {
                            ". " + $0 } ?? ""))
                    .font(tamanoMuestra == "Pequeño"
                          ? .caption
                          : tamanoMuestra == "Grande"
                            ? .body : .subheadline)
                }
            }
        }
        Section("Panel en el juego") {
            Toggle("Pestaña de mods", isOn: $tienda.ajustes.pestanaMods)
            nota("Manda en la vista previa y en el menú rápido sobre el juego real.")
        }
        Section("Actualizaciones") {
            Button("Comprobar actualizaciones") {
                aviso = "Sin efecto en iOS todavía: este botón aún no comprueba nada. En LiveContainer un IPA no se autoactualiza como el APK; cuando haya una versión nueva se reinstala el IPA sin perder tus datos. Nada se descarga sin tu permiso."
            }
            // r124-07.10: el efecto solo estaba en el aviso.
            .accessibilityHint("Sin efecto en iOS todavía: no comprueba nada ni descarga nada sin tu permiso.")
            Button("Novedades") { mostrandoCambios = true }
                .accessibilityHint("Abre las novedades de la v0.2.3-1.")
            Toggle("Actualizaciones beta", isOn: $tienda.ajustes.actualizacionesBeta)
            nota("Sin efecto en iOS todavía: se guarda; en LiveContainer no hay autoactualización que pueda usarlo.")
        }
        Section("Cuenta") {
            LabeledContent("Cuenta",
                           value: "peanuts-native.dev")
            // Cuenta cacheada por
            // generación (r183-07.10): el
            // reduce recorría la biblioteca
            // (10 000) en cada render de App
            // solo para el número; la lista
            // de destino sigue filtrando una
            // vez al abrirse. Mismo número.
            NavigationLink("Mis informes (\(tienda.informesBiblioteca))") {
                misInformes
            }
            .accessibilityHint("Abre tus informes de juegos.")  // r126-07.9
            Toggle("Avisos de informes",
                   isOn: $tienda.ajustes.avisosInformes)
            Toggle("Enviar informes",
                   isOn: $tienda.ajustes.envioInformes)
            nota("Sin cuenta obligatoria, como en el original. «Mis informes» son los que guardas en la página de cada juego, en Ayuda. Sin efecto en iOS todavía: los avisos (comprobación diaria opcional en el original) y el envío (apagado por defecto) se guardan, pero sin la pieza de cuenta nada se comprueba ni se envía, y nada se enviará sin tu permiso.")
        }
        Section("Extras") {
            // Experiencia suave (SmoothItems): un interruptor y,
            // encendido, una parte por cosa que quita, todas
            // elegidas por defecto. Apagado no cambia nada.
            Toggle("Experiencia suave", isOn: $tienda.ajustes.experienciaSuave)
            nota(lineaSuave)
            if tienda.ajustes.experienciaSuave {
                Toggle("Pantalla de inicio",
                       isOn: $tienda.ajustes.suavePantallaInicio)
                nota("La carátula del juego y un cacahuete en vez de líneas de registro, hasta que el juego se ve. Sin efecto en iOS todavía: se guarda.")
                Toggle("Aviso de preparación de gráficos",
                       isOn: $tienda.ajustes.suavePreparandoGraficos)
                nota("Sin aviso mientras el juego hace gráficos en segundo plano. En la primera partida puede faltar parte de la imagen un momento. Sin efecto en iOS todavía: se guarda.")
                Toggle("Aviso del driver de gráficos",
                       isOn: $tienda.ajustes.suaveDriverGraficos)
                nota("Sin aviso cuando el driver dejó fuera parte de la imagen. Sin efecto en iOS todavía: se guarda.")
            }
            Picker("Pantalla de inicio", selection: $tienda.ajustes.pantallaInicio) {
                ForEach(Self.destinosReabrir, id: \.self) {
                    Text($0).tag($0)
                }
            }
            Toggle("Jugar con el sonido de otras apps",
                   isOn: $tienda.ajustes.sonidoOtrasApps)
            nota("La pantalla de inicio (Biblioteca o Importar) ya manda al abrir. La experiencia suave y el sonido de otras apps, sin efecto en iOS todavía: se guardan y se aplicarán con la pantalla de arranque y el audio del motor.")
        }
    }

    @ViewBuilder private var ayuda: some View {
        Section("Comprobaciones") {
            Button("Comprobación de preparación") {
                // Presente de verdad, no solo
                // bookmark guardado (r231-07.1):
                // borrado o movido salía «sí».
                let configuracion = tienda.configuracion
                let claves: String = configuracion
                    .recursoPresente(
                        configuracion.bookmarkClaves)
                    ? "sí" : "faltan"
                let firmware: String = configuracion
                    .recursoPresente(
                        configuracion.bookmarkFirmware)
                    ? "sí" : "falta"
                let carpeta: String = configuracion
                    .recursoPresente(
                        configuracion
                            .bookmarkCarpetaJuegos)
                    ? "elegida" : "sin elegir"
                aviso = "Claves: \(claves) · Firmware: \(firmware) · "
                    + "Carpeta: \(carpeta) · Juegos: \(numeroEspanol(juegosEncontrados(tienda))). " // r267-07.1
                    + "Motor: \(PuenteMotor.estadoTexto). La memoria ampliada "
                    + "y el JIT se comprueban en LiveContainer al jugar."
            }
            // r125-07.9: el efecto solo estaba en el aviso.
            .accessibilityHint("Comprueba claves, firmware, carpeta, juegos, motor, memoria ampliada y JIT.")
            Button("Autoprueba de gráficos") {
                aviso = "Autoprueba de gráficos: \(PuenteMotor.estadoTexto) "
                    + "(original \(PuenteMotor.versionOriginal)). "
                    + "No se finge un resultado."
            }
            .accessibilityHint("Dice el estado del motor sin fingir un resultado.")  // r125-07.9
        }
        Section("Sonda JIT y memoria") {
            Button("Sonda JIT y memoria") {
                resultadoSonda = PuenteMotor.sonda()
            }
            .accessibilityHint("Comprueba si el código reescrito se puede ejecutar y cuánta memoria hay, sin matar la app.")  // r125-07.9
            if let sonda = resultadoSonda {
                LabeledContent("JIT ejecutable",
                               value: sonda.jitEjecutable ? "Sí" : "No")
                LabeledContent("Arena del loader",
                               value: sonda.arenaOK ? "Sí" : "No")
                LabeledContent("Resellado tras ejecutar",
                               value: sonda.reselladoOK ? "Sí" : "No")
                LabeledContent("Alias escribible (vm_remap)",
                               value: sonda.aliasRW ? "Sí" : "No")
                LabeledContent("Alias de página RX",
                               value: sonda.aliasRxRW ? "Sí" : "No")
                LabeledContent("Memoria disponible",
                               value: Self.megas(sonda.memoriaDisponible))
                LabeledContent("Huella física",
                               value: Self.megas(sonda.huellaFisica))
                LabeledContent("Techo aproximado",
                               value: Self.megas(sonda.techoAproximado))
                Text(sonda.texto)
                    .font(.caption).foregroundStyle(tema.texto2)
                ShareLink(item: textoSonda(sonda)) {
                    Label("Compartir resultado de la sonda",
                          systemImage: "square.and.arrow.up")
                }
                .accessibilityHint("Abre la hoja de compartir con el resultado de la sonda.")  // r127-07.7
            } else {
                nota("Comprueba en este iPhone, dentro de LiveContainer, si el código reescrito se puede ejecutar (JIT) y cuánta memoria hay. Sin matar la app si el JIT no está.")
            }
        }
        Section("Preguntas y registros") {
            Button("Preguntas y respuestas") { mostrandoAyuda = true }
                .accessibilityHint("Abre la ayuda de preguntas y respuestas.")  // r125-07.9
            // Bajo demanda: ShareLink(item:) copiaba el
            // registro entero (hasta 4 MB) en cada render.
            Button {
                registroCompartido = textoRegistro
                exportandoRegistro = true
            } label: {
                Label("Compartir registro",
                      systemImage: "square.and.arrow.up")
            }
            .accessibilityHint("Abre la hoja de compartir con el registro.")  // r126-07.9
            // Send log del original, adaptación iOS: la
            // misma hoja de compartir (Correo incluido);
            // tú eliges destino y nada sale sin tu sí.
            Button {
                registroCompartido = textoRegistro
                exportandoRegistro = true
            } label: {
                Label("Enviar registro",
                      systemImage: "paperplane")
            }
            .accessibilityHint("Abre la hoja de compartir para enviar el registro; nada se envía sin tu permiso.")  // r126-07.9
            nota("El registro de cada juego está en su página, en Ayuda. «Enviar registro» abre la hoja de compartir de iOS para que elijas destino (por ejemplo Correo); nada se envía sin tu permiso.")
        }
    }

    private static func megas(_ bytes: UInt64) -> String {
        if bytes == 0 { return "—" }
        // Por debajo de 1 MiB no es «0 MB»
        // (r114-07.10): una huella de 400 KB salía
        // como cero en la sonda y en su texto
        // compartido.
        if bytes < 1_048_576 {
            return textoTamanoArchivo(Int64(bytes))
        }
        // Y por arriba (r115-07.6), gemelo de
        // r114-07.10 en el otro extremo: varios GiB
        // salían «6144 MB» en fila y texto
        // compartido; textoTamanoArchivo ya sube a
        // GB desde ~1 GiB.
        if bytes >= 1_073_689_395 {
            return textoTamanoArchivo(
                Int64(min(bytes, UInt64(Int64.max))))
        }
        // Y en el tramo medio (r117-07.10),
        // gemelo de r114-07.10/r115-07.6 en lo
        // que quedaba: 1,5 MiB salía «2 MB» y
        // 2,4 MiB «2 MB» con cero decimales,
        // mientras los extremos ya usan el
        // formato de un decimal.
        return textoTamanoArchivo(Int64(bytes))
    }

    private func textoSonda(_ sonda: PuenteMotor.Sonda) -> String {
        """
        Peanuts Native iOS 0.2.3-1 — Sonda JIT y memoria
        JIT ejecutable: \(sonda.jitEjecutable ? "sí" : "no")
        Arena del loader: \(sonda.arenaOK ? "sí" : "no")
        Resellado tras ejecutar: \(sonda.reselladoOK ? "sí" : "no")
        Alias escribible (vm_remap): \(sonda.aliasRW ? "sí" : "no")
        Alias de página RX: \(sonda.aliasRxRW ? "sí" : "no")
        Memoria disponible: \(Self.megas(sonda.memoriaDisponible))
        Huella física: \(Self.megas(sonda.huellaFisica))
        Techo aproximado: \(Self.megas(sonda.techoAproximado))
        Motor: \(PuenteMotor.estadoTexto)

        \(sonda.texto)
        """
    }

    private var textoRegistro: String {
        let registroMotor = PuenteMotor.registro()
        return """
        Peanuts Native iOS 0.2.3-1
        Juegos encontrados: \(numeroEspanol(juegosEncontrados(tienda)))
        Motor: \(PuenteMotor.estadoTexto)

        Registro del motor:
        \(registroMotor.isEmpty ? "Sin registro del motor." : registroMotor)
        """
    }

    @ViewBuilder private var desarrollador: some View {
        Section("Pruebas") {
            NavigationLink("Avanzado (interruptores DM_)") {
                InterruptoresView(titulo: "Avanzado",
                                  valores: $tienda.ajustes.interruptoresGlobales,
                                  mostrarDesarrollador: tienda.ajustes.mostrarOpcionesDesarrollador,
                                  esGlobal: true)
            }
            .accessibilityHint("Abre los interruptores DM_ globales.")  // r127-07.7
            Toggle("Mostrar opciones de desarrollador",
                   isOn: $tienda.ajustes.mostrarOpcionesDesarrollador)
            Toggle("Vista de desarrollador", isOn: Binding(
                get: { tienda.ajustes.vistaDesarrollador },
                set: { nuevo in
                    tienda.ajustes.vistaDesarrollador = nuevo
                    if nuevo { tienda.ajustes.mostrarOpcionesDesarrollador = true }
                }))
            nota("La vista de desarrollador enciende también las opciones de desarrollador de cada juego; por sí sola, sin efecto en iOS todavía: nada más la lee.")
            nota("El control por ADB de Android no existe en iOS: será control por red local. Peanuts Online: Apagado también en Android: Nextendo cerró sus servidores.")
        }
    }

    /// Caducidad de la firma de esta copia: la fecha del
    /// perfil de aprovisionamiento embebido, si lo hay. En
    /// LiveContainer la invitada puede no traerlo: entonces
    /// manda la firma de LiveContainer/SideStore y se dice,
    /// sin inventar una fecha.
    /// La fecha no cambia con la copia instalada: se lee
    /// una vez, no en cada render de Acerca de (r34;
    /// nombrado en r33). Los días que quedan sí se
    /// calculan al pintar, con la fecha de hoy.
    /// Hay perfil embebido aunque no se haya podido leer
    /// su fecha (pasa de 1 MiB, plist ilegible): decir
    /// «sin perfil (LiveContainer)» mandaba a renovar
    /// donde no era.
    private static let hayPerfilEmbebido: Bool =
        Bundle.main.url(forResource: "embedded",
                        withExtension: "mobileprovision") != nil

    private static let caducidadFirma: Date? = {
        guard let url = Bundle.main.url(
                forResource: "embedded",
                withExtension: "mobileprovision"),
              let datos = url.datosSiNoPasaDe(1 << 20),
              let texto = String(data: datos, encoding: .isoLatin1),
              let inicio = texto.range(of: "<?xml"),
              // El cierre se busca tras la apertura: un
              // «</plist>» en el binario anterior hacía un
              // rango al revés y crasheaba Acerca de (r34).
              let fin = texto.range(
                  of: "</plist>",
                  range: inicio.upperBound..<texto.endIndex),
              let plist = texto[inicio.lowerBound..<fin.upperBound]
                  .data(using: .isoLatin1)
        else { return nil }
        // Profundidad antes de parsear (r219-07.3):
        // era el único parser de la UI sin la guarda
        // de anidamiento que el JSON ya lleva; un
        // perfil artesanal de 1 MiB anidaba ~90 000
        // <dict> y PropertyListSerialization lo
        // recorría recursivo al abrir Acerca de. Un
        // perfil real no pasa de unos pocos niveles.
        var profundidad = 0
        var i = plist.startIndex
        while i < plist.endIndex {
            guard plist[i] == 60 else {  // <
                i = plist.index(after: i)
                continue
            }
            let resto = plist[i...]
            if resto.starts(with: [60, 47, 100, 105,
                                   99, 116, 62])
                || resto.starts(with: [60, 47, 97, 114,
                                       114, 97, 121,
                                       62]) {
                // r277 (07-2): cierres falsos antes
                // bajaban el contador bajo cero y
                // luego 90 000 <dict> anidaban sin
                // pasar de 64; suelo en cero, como
                // anidamientoExcesivo del .pnc.
                profundidad = max(0, profundidad - 1)
            } else if resto.starts(with: [60, 100, 105,
                                          99, 116, 62])
                || resto.starts(with: [60, 97, 114, 114,
                                       97, 121, 62]) {
                profundidad += 1
                guard profundidad <= 64 else {
                    return nil
                }
            }
            i = plist.index(after: i)
        }
        guard let objeto = try? PropertyListSerialization
                  .propertyList(from: plist, format: nil),
              let dict = objeto as? [String: Any]
        else { return nil }
        return dict["ExpirationDate"] as? Date
    }()

    private var textoFirma: String {
        guard let caduca = Self.caducidadFirma else {
            if Self.hayPerfilEmbebido {
                return "Esta copia trae perfil embebido, pero "
                    + "no se ha podido leer su fecha de "
                    + "caducidad: mírala y renuévala en "
                    + "SideStore/LiveContainer antes de que "
                    + "caduque o la app dejará de abrir."
            }
            return "Sin perfil embebido (LiveContainer): la "
                + "caducidad es la de la firma de "
                + "LiveContainer/SideStore; mírala y renuévala "
                + "allí antes de que caduque o la app dejará "
                + "de abrir."
        }
        // Un calendario y un ahora (r154-07.10):
        // Calendar.current se pedía tres veces
        // y Date() dos (días y caducada), y a
        // medianoche los dos ahoras podían
        // discrepar entre «hoy» y «caducó».
        let calendario = Calendar.current
        let ahora = Date()
        let dias = calendario.dateComponents(
            [.day], from: calendario.startOfDay(for: ahora),
            to: calendario.startOfDay(for: caduca)).day ?? 0
        // En español como el resto de fechas de pantalla:
        // formatted(date:time:) sigue el idioma del
        // teléfono y con el iPhone en inglés esta fecha
        // salía en inglés en medio de la UI en español.
        let fecha = Self.fechaLegible(caduca,
                                      conHora: false)
        // Caducada esta misma mañana: por días salía
        // «caduca hoy, renueva antes» con la firma ya
        // vencida; manda la hora, no el día.
        if caduca <= ahora {
            return "Caducó el \(fecha): renueva la firma en "
                + "SideStore/LiveContainer para seguir abriendo "
                + "la app; tus packs y partidas no se pierden."
        }
        return "Caduca el \(fecha) ("
            + (dias == 0 ? "hoy" : dias == 1 ? "mañana"
               : "quedan \(numeroEspanol(dias)) días")
            + "): renueva la firma en SideStore/LiveContainer "
            + "antes de esa fecha o la app dejará de abrir; "
            + "tus packs y partidas no se pierden."
    }

    /// Tus informes guardados (My reports del
    /// original): los de la página de cada juego, en
    /// Ayuda. Sin cuenta no salen del iPhone.
    // Por índices (r161-07.8): el filter
    // copiaba cada JuegoBiblioteca con
    // informe (hasta 10 000) en cada render
    // de la lista; la fila lee el suyo.
    private var informesPropios: [Int] {
        // Del resumen cacheado
        // (r184-07.2): el filter
        // recorría los hasta 10 000
        // juegos en cada render.
        // Mismos índices y orden.
        tienda.indicesInformesBiblioteca
    }

    private var misInformes: some View {
        // Una sola filtración (r136-07.3):
        // vacío y lista la recorrían dos veces.
        let informes = informesPropios
        return List {
            if informes.isEmpty {
                Text("Todavía no has informado de ningún juego. En la página de cada juego, en Ayuda, puedes decir cómo funciona.")
                    .foregroundStyle(tema.texto2)
            } else {
                ForEach(informes, id: \.self) { indice in
                    let juego = tienda.biblioteca[indice]
                    LabeledContent(
                        juego.catalogo.nombre,
                        value: juego.ajustes
                            .informeFuncionamiento ?? "")
                }
            }
            Section {
                nota("Se guardan en tu iPhone. Nada se envía sin tu permiso; el envío de informes está apagado por defecto, como en el original.")
            }
        }
        .temaFormulario()
        .navigationTitle("Mis informes")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Créditos y licencias legibles en la app
    /// (About del original): el NOTICE, la LICENSE y
    /// el OFL.txt que ya viajan en el bundle, con
    /// tope de lectura. Si el recurso no viene, se
    /// dice en vez de enseñar una página vacía.
    private func textoLicencia(titulo: String,
                               recurso: String,
                               extensionArchivo ext: String?)
        -> some View {
        VistaTextoLicencia(titulo: titulo,
                           recurso: recurso,
                           extensionArchivo: ext)
    }

    /// El texto se lee al empujar la página, no al
    /// construir Acerca de (r132-07.1): los tres
    /// destinos NavigationLink se construían en cada
    /// render y leían NOTICE/LICENSE/OFL enteros
    /// (~42 KB) aunque nadie los abriera.
    private struct VistaTextoLicencia: View {
        let titulo: String
        let recurso: String
        let extensionArchivo: String?
        @State private var texto: String?

        var body: some View {
            ScrollView {
                Text(texto ?? "Cargando…")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .padding(16)
            }
            // Con el tema, como Mis informes
            // (r137-07.2): el destino empujado no
            // hereda el fondo del Form y la página
            // salía con el fondo del sistema.
            .temaFormulario()
            .navigationTitle(titulo)
            .navigationBarTitleDisplayMode(.inline)
            .task {
                guard texto == nil else { return }
                guard let url = Bundle.main.url(
                        forResource: recurso,
                        withExtension: extensionArchivo),
                      let datos = url.datosSiNoPasaDe(1 << 20),
                      let leido = String(data: datos,
                                         encoding: .utf8),
                      !leido.isEmpty
                else {
                    texto = "Este texto no viene en esta copia de la app."
                    return
                }
                texto = leido
            }
        }
    }

    @ViewBuilder private var acercaDe: some View {
        Section("Peanuts Native") {
            LabeledContent("Versión", value: "peanuts-native-0.2.3-1")
            nota(textoFirma)
            Button("Juegos con perfil (\(numeroEspanol(tienda.catalogoCompleto.count)))") {
                mostrandoCatalogo = true
            }
            .accessibilityHint("Abre la lista de juegos con perfil.")  // r126-07.9
            nota("Juegos de Switch 1 que ya tienes, reescritos para correr nativos en tu iPhone con gráficos Metal. No es un emulador. Solo tus propios archivos; la app no contiene ni descarga claves, firmware ni juegos.")
        }
        Section("Créditos y licencias") {
            nota("Peanuts Native (GPL-3.0), sobre nxnative/DmIOS. Traducción a iOS con los mismos menús y comportamiento, textos en español.")
            NavigationLink("Créditos") {
                textoLicencia(titulo: "Créditos",
                              recurso: "NOTICE", extensionArchivo: nil)
            }
            .accessibilityHint("Abre el texto de créditos.")  // r126-07.9
            NavigationLink("Licencias") {
                textoLicencia(titulo: "Licencias",
                              recurso: "LICENSE", extensionArchivo: nil)
            }
            .accessibilityHint("Abre el texto de licencias.")  // r126-07.9
            NavigationLink("Licencia de la fuente (OFL)") {
                textoLicencia(titulo: "Licencia de la fuente",
                              recurso: "OFL", extensionArchivo: "txt")
            }
            .accessibilityHint("Abre el texto de la licencia de la fuente.")  // r126-07.9
            // «Peanuts cracked» del original (contador
            // interno): su regla exacta no está en este
            // árbol y no se inventa un contador.
            LabeledContent("Peanuts cracked",
                           value: "Aún no en iOS")
        }
    }
}

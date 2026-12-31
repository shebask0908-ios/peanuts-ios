import BackgroundTasks
import Dispatch // r131 (06-4): DispatchQueue abajo, no vía Foundation/Network
// r130-08.11: sin CryptoKit: ningún símbolo suyo se usa aquí
// (el SHA-256 va por ModKits.sha256Hex, que sí lo importa).
import Foundation
import Network

/// Feed de kits `.pnk` firmados, como el original
/// (`dev.peanuts.build.PnkFeedClient` + `KitsAhead`): nada se descarga
/// sin el sí del jugador.
///
/// - Permiso: apagado hasta que el jugador responde en la
///   configuración inicial (paso 5) o en Ajustes › App › Kits de
///   construcción. Un «ahora no» cuenta como no. (El original en
///   compilaciones no-release lo trae encendido hasta responder; esta
///   traducción es la que juega Sebastián, así que nace apagado y se
///   declara.)
/// - Solo HTTPS, también en cada redirección; topes de tamaño del
///   original (feed 16 MiB, firma 4 KiB, delegaciones/revocaciones
///   4 MiB, kit 64 MiB); reintentos 2; anti-rollback por serial y por
///   fecha; la firma la verifica el verificador Rust ya enlazado
///   (`KitsPnk.verificarFeed`) contra las claves raíz del bundle y las
///   delegaciones/revocaciones descargadas.
/// - La comprobación diaria del original (JobScheduler, Wi-Fi salvo
///   «Usar datos móviles») en iOS es un BGAppRefreshTask declarado
///   y su puerta juzga por coste/datos reducidos, no por tipo
///   de red (r108-08.18, declarado en la nota de Ajustes):
///   en Info.plist (`BGTaskSchedulerPermittedIdentifiers` +
///   `UIBackgroundModes: fetch`): se programa solo con el sí del
///   jugador, iOS decide cuándo corre (en LiveContainer puede no
///   correr nunca: por eso también se comprueba al abrir la app si
///   toca, una vez al día) y con «Buscar ahora». Solo se bajan
///   archivos de kit; ningún juego cambia hasta que el jugador lo
///   actualiza o lo construye, y un kit descargado no se instala solo.
enum FeedKits {
    static let urlBasePorDefecto =
        "https://github.com/davdxpx/peanuts-kits/releases/latest/download/"
    static let maxFeed = 16 << 20
    static let maxFirma = 4096
    static let maxConfianza = 4 << 20
    static let maxKit = 64 << 20

    private static let preferencias = UserDefaults.standard
    private enum Clave {
        static let permitido = "pnk_feed.feed_allowed"
        static let respondido = "pnk_feed.feed_prompt_seen"
        static let urlBase = "pnk_feed.feed_base_url"
        static let ultimoSerial = "pnk_feed.last_feed_serial"
        static let ultimoSerialDelegaciones =
            "pnk_feed.last_delegations_serial"
        static let ultimoSerialRevocaciones =
            "pnk_feed.last_revocations_serial"
        static let ultimaFecha = "pnk_feed.last_generated_at"
        static let ultimaBusqueda = "pnk_feed.last_fetched_ms"
        static let ultimoError = "pnk_feed.last_error"
        static let fondoDesde = "pnk_feed.fondo_desde_ms"
        static let datosMoviles = "pnk_feed.kits_mobile"
        static let modo = "pnk_feed.kits_ahead"   // mine / all / build
    }

    // MARK: Permiso del jugador

    /// Booleano de verdad, no convertido: `bool(forKey:)`
    /// da true para la cadena «true»/«YES» y para el
    /// número 1, así que una preferencia restaurada o
    /// tocada con otro tipo encendía el permiso sin el
    /// sí del jugador (r83). En el plist el booleano es
    /// un tipo propio y se distingue del entero/cadena.
    /// `defecto` solo si la clave falta (r108-07.3):
    /// presente con otro tipo («true», 1) no es el sí
    /// que esta app escribió y vale false, también en
    /// los interruptores con defecto encendido.
    static func boolEstricto(_ clave: String,
                             defecto: Bool = false) -> Bool {
        guard let objeto = preferencias.object(forKey: clave)
        else { return defecto }
        // Tipo por byte (r152-08.2), como
        // KitsPnk.tipoJSON de r151-08.4: los
        // sitios que quedaban en FeedKits
        // construían el String del objCType
        // y un array literal por lectura
        // (boolEstricto se lee por render).
        // Tipo una vez (r190-08.5): se
        // leía dos veces por lectura.
        guard let numero = objeto as? NSNumber else {
            return false
        }
        let tipo = KitsPnk.tipoJSON(numero)
        guard tipo == 99 || tipo == 66
        else { return false }
        return numero.boolValue
    }

    /// Cadena de verdad, no convertida: `string(forKey:)`
    /// da el texto de un número guardado («20260101» como
    /// fecha suelo, que no parsea y se saltaba) y una
    /// preferencia restaurada/tocada con otro tipo no es
    /// la que esta app escribió (r84, gemelo del booleano
    /// estricto de r83 en los suelos anti-rollback).
    private static func cadenaEstricta(_ clave: String)
        -> String? {
        preferencias.object(forKey: clave) as? String
    }

    /// Entero de verdad para el serial suelo:
    /// `integer(forKey:)` convierte la cadena «0», el
    /// booleano true (1) y un doble truncado, así que el
    /// suelo anti-rollback caía a casi nada con solo
    /// cambiar el tipo en la preferencia restaurada.
    /// nil si está presente con otro tipo: eso no es
    /// «sin suelo», es un suelo que no se puede juzgar.
    private static func serialGuardado(
        _ clave: String = Clave.ultimoSerial,
        disco: SueloDisco? = nil) -> Int64? {
        var suelo: Int64 = 0
        if let objeto = preferencias.object(forKey: clave) {
            // Tipo una vez y sin literal
            // (r190-08.5), como enteroJSON
            // en r189-08.6. Mismo rechazo.
            guard let numero = objeto as? NSNumber
            else { return nil }
            let tipo = KitsPnk.tipoJSON(numero)
            switch tipo {
            case 99, 66, 100, 102: return nil
            default: break
            }
            suelo = tipo == 81
                && numero.uint64Value > UInt64(Int64.max)
                ? Int64.max : numero.int64Value
            // Negativo = ilegible (r238-08.6), como
            // el suelo de disco (serial >= 0 o
            // bloquea): esta app nunca guarda un
            // serial negativo, y aceptarlo como
            // suelo −5 dejaba además que
            // guardarSuelosEnDisco lo escribiera en
            // disco, donde ya sí bloqueaba. Nil:
            // no juzgable, nunca «sin suelo».
            guard suelo >= 0 else { return nil }
        }
        // Suelo también en disco junto a la confianza
        // (r103-08.13): restaurar una copia antigua de
        // preferencias bajaba el suelo; el de disco no
        // viaja en esa copia y manda el mayor. Presente
        // pero ilegible = no juzgable, como en
        // preferencias: nunca «sin suelo».
        if clave == Clave.ultimoSerialDelegaciones
            || clave == Clave.ultimoSerialRevocaciones {
            switch disco ?? sueloEnDisco(clave) {
            case .ausente: break
            case .ilegible: return nil
            case .valor(let enDisco):
                suelo = max(suelo, enDisco)
            }
        }
        return suelo
    }

    private enum SueloDisco {
        case ausente, ilegible, valor(Int64)
    }

    /// ¿El suelo ilegible es el de disco
    /// (r115-08.12)? Sin nombrarlo, cada búsqueda
    /// moría con «el serial guardado no es un
    /// entero» sin decir qué archivo quitar, y
    /// guardarSuelosEnDisco no lo reponía buscando
    /// de nuevo (serialGuardado nil).
    private static var suelosDiscoIlegibles: Bool {
        // Una lectura (r190-08.4): el
        // archivo se leía y parseaba dos
        // veces, una por clave.
        let suelos = suelosEnDisco()
        if case .ilegible = suelos.delegaciones {
            return true
        }
        if case .ilegible = suelos.revocaciones {
            return true
        }
        return false
    }

    private static var mensajeSuelosIlegibles: String {
        suelosDiscoIlegibles
            ? "Los suelos de confianza guardados "
                + "(suelos-confianza.json) no se pueden "
                + "leer: quita ese archivo y busca "
                + "kits de nuevo para reponerlos."
            : "El serial guardado de delegaciones/"
                + "revocaciones no es un entero"
    }

    private static func sueloEnDisco(
        _ clave: String) -> SueloDisco {
        let suelos = suelosEnDisco()
        return clave
            == Clave.ultimoSerialRevocaciones
            ? suelos.revocaciones
            : suelos.delegaciones
    }

    /// Los dos suelos de disco en una
    /// lectura (r190-08.4): cada clave
    /// releía y reparseaba el mismo
    /// archivo, carpetaCache() se
    /// reconstruía tres veces y esEnlace
    /// se juzgaba dos. Mismos veredictos
    /// por clave: enlace o ilegible para
    /// los dos, ausente para los dos, y
    /// cada serial juzgado por su lado.
    private static func suelosEnDisco()
        -> (delegaciones: SueloDisco,
            revocaciones: SueloDisco) {
        let carpeta = carpetaCache()
        let archivo = carpeta
            .appendingPathComponent("suelos-confianza.json")
        // Enlace roto también (r137-08.11), como
        // confianzaGuardada: fileExists lo sigue,
        // dice que no hay nada y el suelo de disco
        // contaba ausente en vez de ilegible.
        if PartidasJuegoView.esEnlace(archivo) {
            return (.ilegible, .ilegible)
        }
        guard FileManager.default.fileExists(
            atPath: archivo.path)
        else { return (.ausente, .ausente) }
        guard !enlaceEnRuta(carpeta),
              let datos = archivo.datosSiNoPasaDe(4096),
              // Profundidad (r205-08.3): un
              // suelos plantado de 4 KiB
              // anidaba ~2 000 niveles sin la
              // guarda del resto del feed.
              jsonAcotado(datos),
              let objeto = try? JSONSerialization
                  .jsonObject(with: datos) as? [String: Any]
        else { return (.ilegible, .ilegible) }
        func suelo(_ clave: String) -> SueloDisco {
            guard let serial =
                    KitsPnk.enteroJSON(objeto[clave]),
                  serial >= 0
            else { return .ilegible }
            return .valor(serial)
        }
        return (suelo(Clave.ultimoSerialDelegaciones),
                suelo(Clave.ultimoSerialRevocaciones))
    }

    /// Escribe los dos suelos de confianza en disco, sin
    /// bajar nunca el que ya hubiera. Si la carpeta es
    /// un enlace no se escribe: el suelo de preferencias
    /// sigue mandando y el de disco queda como estaba.
    /// Devuelve si el disco quedó diciendo estos suelos
    /// (r244-08.3): la escritura iba con try? y quien
    /// aceptaba el feed daba el anti-rollback por
    /// persistido aunque no hubiera quedado; con enlace
    /// manda preferencias, como dice arriba, y no es
    /// un fallo de escritura.
    @discardableResult
    private static func guardarSuelosEnDisco() -> Bool {
        // Una lectura de disco
        // (r190-08.4): serialGuardado por
        // clave y la comparación de abajo
        // leían y parseaban el archivo
        // cuatro veces por guardado
        // (verificar/instalar cada kit).
        let disco = suelosEnDisco()
        guard !enlaceEnRuta(carpetaCache())
        else { return true }
        guard let delegaciones = serialGuardado(
                  Clave.ultimoSerialDelegaciones,
                  disco: disco.delegaciones),
              let revocaciones = serialGuardado(
                  Clave.ultimoSerialRevocaciones,
                  disco: disco.revocaciones)
        else { return false }
        // Sin reescribir lo mismo (r137-08.13):
        // persistirSerialesConfianza corre en cada
        // aplicarConfianzaGuardada (verificar e
        // instalar cada kit) y la escritura atómica
        // se repetía aunque el disco ya dijera
        // estos suelos. Si falta o dice menos, se
        // escribe como antes.
        if case .valor(let discoDelegaciones) =
                disco.delegaciones,
           discoDelegaciones == delegaciones,
           case .valor(let discoRevocaciones) =
                disco.revocaciones,
           discoRevocaciones == revocaciones {
            return true
        }
        let objeto: [String: Any] = [
            Clave.ultimoSerialDelegaciones: delegaciones,
            Clave.ultimoSerialRevocaciones: revocaciones,
        ]
        guard let datos = try? JSONSerialization.data(
            withJSONObject: objeto) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: carpetaCache(),
                withIntermediateDirectories: true)
            guard !enlaceEnRuta(carpetaCache())
            else { return true }
            try datos.write(
                to: carpetaCache().appendingPathComponent(
                    "suelos-confianza.json"),
                options: .atomic)
        } catch {
            return false
        }
        // Releído, no dado por escrito
        // (r244-08.3): el disco tiene que
        // decir estos suelos al volver.
        let releido = suelosEnDisco()
        guard case .valor(let discoDelegaciones) =
                releido.delegaciones,
              discoDelegaciones == delegaciones,
              case .valor(let discoRevocaciones) =
                releido.revocaciones,
              discoRevocaciones == revocaciones
        else { return false }
        return true
    }

    /// ¿Puede la app buscar kits nuevos? Solo con el sí del jugador.
    static var permitido: Bool {
        boolEstricto(Clave.permitido)
    }

    /// ¿Ya respondió sí o no (configuración inicial o Ajustes)?
    static var respondido: Bool {
        boolEstricto(Clave.respondido)
    }

    /// La respuesta del jugador, sí o no; queda guardada.
    static func permitir(_ si: Bool) {
        // Respondido primero (r217-08.2): al revés, un
        // corte entre los dos set dejaba permitido sin
        // responder y la comprobación diaria corría
        // con el paso 5 aún sin contestar.
        preferencias.set(true, forKey: Clave.respondido)
        preferencias.set(si, forKey: Clave.permitido)
        if si { programarTareaFondo() }
        else { BGTaskScheduler.shared.cancel(
            taskRequestWithIdentifier: identificadorTareaFondo) }
    }

    /// «Ahora no» en el paso 5: cuenta como no, como el original.
    /// Usar datos móviles además de la red sin coste ni datos
    /// reducidos (apagado por defecto). Encendido también va
    /// con datos reducidos: es lo que la nota declara.
    static var datosMoviles: Bool {
        get { boolEstricto(Clave.datosMoviles) }
        set { preferencias.set(newValue, forKey: Clave.datosMoviles) }
    }

    /// Qué kits se guardan por adelantado: «mine» (los de mis juegos),
    /// «all» (todos) o «build» (solo al construir), como el original.
    static var modo: String {
        get {
            let guardado = cadenaEstricta(Clave.modo) ?? "mine"
            // Sin literal (r190-08.5).
            switch guardado {
            case "mine", "all", "build":
                return guardado
            default: return "mine"
            }
        }
        set { preferencias.set(newValue, forKey: Clave.modo) }
    }

    // Conjunto de recorte una vez
    // (r152-08.3): la unión con el BOM se
    // construía en cada lectura de urlBase
    // (por render/lista del feed) y al fijar.
    private static let recorteBase =
        CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(
                charactersIn: "\u{FEFF}"))
    // Blancos del saneado una vez
    // (r184-08.10): textoNoVacio y
    // limpio reconstruían el conjunto
    // por campo de cada entrada del
    // feed (hasta 5 000). Mismo
    // saneado.
    private static let blancosFeed =
        CharacterSet.whitespacesAndNewlines

    /// Base recortada sin copiar si no
    /// hay nada que recortar
    /// (r192-08.7): trimmingCharacters
    /// copiaba la base (hasta 2 048
    /// bytes) en cada lectura de urlBase
    /// y al fijarla, también ya
    /// recortada, que es lo normal. Con
    /// un borde de un solo escalar fuera
    /// del conjunto el recorte es la
    /// identidad; cualquier otro borde
    /// manda el recorte de siempre.
    /// Mismo texto, trim() de Java
    /// incluido.
    private static func recortarBaseTexto(
        _ texto: String) -> String {
        if let primero = texto.first,
           let ultimo = texto.last,
           primero.unicodeScalars.count == 1,
           ultimo.unicodeScalars.count == 1,
           let p = primero.unicodeScalars.first,
           let u = ultimo.unicodeScalars.first,
           !recorteBase.contains(p),
           !recorteBase.contains(u) {
            return ModKits.recortarJava(texto)
        }
        return ModKits.recortarJava(
            texto.trimmingCharacters(
                in: recorteBase))
    }

    static var urlBase: String {
        // Y trim() de Java (r59): un U+0001 pegado se
        // guardaba, urlHTTPS lo recortaba al validar y
        // el anfitrión del jugador salía nil de la base
        // cruda, así que su feed privado se rechazaba.
        // Sin copiar megas (r85): una preferencia
        // restaurada enorme se copiaba entera en cada
        // lectura; pasada la longitud que fijarUrlBase
        // admite no es una base suya y manda la oficial,
        // no una truncada a otro destino.
        let cruda = cadenaEstricta(Clave.urlBase) ?? ""
        // Topes por prefijo (r175-08.2):
        // utf8.count recorría entera una
        // preferencia/base pegada de megas
        // en cada lectura de urlBase y al
        // fijarla. Mismos rechazos.
        let guardada = cruda.utf8.prefix(2049).count > 2048
            ? ""
            : recortarBaseTexto(cruda)
        // Juzgada también al leer (r110-08.13): una
        // base restaurada http o con query/fragmento
        // concedía su anfitrión como «del jugador» para
        // bajar kits sin haber pasado la puerta HTTPS,
        // y los documentos se pegaban tras la query.
        let base = guardada.isEmpty
            || !Self.esBaseValida(guardada)
            ? urlBasePorDefecto : guardada
        return base.hasSuffix("/") ? base : base + "/"
    }

    private static func esBaseValida(_ base: String)
        -> Bool {
        guard let url = URL(string: base),
              url.scheme == "https",
              // Host de verdad y puerto usable
              // (r111-08.12): «https:///» y «:0» pasaban
              // y la excepción del jugador concedía un
              // puerto que no es ningún servicio.
              url.host.map({ !$0.isEmpty }) ?? false,
              url.port.map({ (1...65535).contains($0) })
                  ?? true,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil
        else { return false }
        return true
    }

    /// Cambia la dirección del feed; solo HTTPS.
    static func fijarUrlBase(_ texto: String) throws {
        // Tope antes de recortar (r91): pegar megas
        // —aunque fuera relleno alrededor de una URL
        // válida— se copiaba y transformaba entero
        // antes del rechazo por longitud, como el
        // getter ya evita con la preferencia guardada.
        guard texto.utf8.prefix(8193).count <= 8192 else {
            throw ErrorFeed.mensaje(
                "La dirección del feed es demasiado larga.")
        }
        // Pegada con salto/BOM al final o al principio:
        // la URL no casaba y el feed propio se rechazaba.
        let limpia = recortarBaseTexto(texto)
        let base = limpia.isEmpty ? urlBasePorDefecto
            : (limpia.hasSuffix("/") ? limpia : limpia + "/")
        // Sin megas en la preferencia (r85): se leía y
        // copiaba en cada búsqueda.
        guard base.utf8.prefix(2049).count <= 2048 else {
            throw ErrorFeed.mensaje(
                "La dirección del feed es demasiado larga.")
        }
        _ = try urlHTTPS(base)
        guard esBaseValida(base) else {
            // Con todo lo que esBaseValida juzga
            // (r114-08.18): un puerto 0 o un usuario
            // en la dirección se rechazaban diciendo
            // solo «sin consulta ni fragmento», y se
            // corregía lo que no era.
            throw ErrorFeed.mensaje(
                "La dirección del feed tiene que ser "
                + "HTTPS, con anfitrión y puerto "
                + "válidos, sin usuario, consulta ni "
                + "fragmento.")
        }
        preferencias.set(base, forKey: Clave.urlBase)
    }

    static var ultimoError: String? {
        // Acotado al enseñar (r85): una preferencia
        // restaurada de megas se pintaba entera.
        // Saneado, no solo acotado (r116-07.9):
        // una preferencia restaurada con bidi/Cf
        // se pintaba disfrazada en la nota del
        // estado del feed.
        let error = KitsPnk.textoFicha(
            cadenaEstricta(Clave.ultimoError) ?? "",
            maximo: 512)
        return error.isEmpty ? nil : error
    }

    static var ultimaBusqueda: Date? {
        // Doble de verdad: double(forKey:) convierte una
        // cadena con un epoch y bloqueaba la comprobación
        // diaria un día sin búsqueda real (r84).
        guard let numero = preferencias.object(
                forKey: Clave.ultimaBusqueda) as? NSNumber
        else { return nil }
        // Tipo una vez (r190-08.5).
        let tipo = KitsPnk.tipoJSON(numero)
        guard tipo != 99, tipo != 66
        else { return nil }
        let ms = numero.doubleValue
        guard ms.isFinite, ms > 0 else { return nil }
        let fecha = Date(timeIntervalSince1970: ms / 1000)
        // Una fecha futura (reloj adelantado al guardar y
        // corregido después, o preferencia tocada) dejaba
        // la comprobación diaria bloqueada hasta ese día:
        // el intervalo negativo siempre era «< 24 h» y el
        // BGTask se pedía para dentro de meses. Pasada una
        // hora de margen, no cuenta como búsqueda.
        guard fecha <= Date().addingTimeInterval(3600)
        else { return nil }
        return fecha
    }

    // MARK: Lo que el feed dice

    struct Entrada: Identifiable, Equatable, Sendable {
        let titleID: String
        let nombre: String
        let version: String
        let urlDescarga: String
        let sha256: String
        let tamano: Int64
        let usable: Bool
        let versionMinimaApp: String?
        /// Nivel que el feed firmado declara (`tier` del original):
        /// 0 oficial, 1 creador de confianza, 2 sin firmar. Es lo que
        /// el diálogo enseña antes de descargar; el que manda al
        /// instalar es el del verificador sobre el archivo bajado.
        let nivelConfianza: Int
        /// `action` del verificador: install / update / up_to_date /
        /// downgrade_blocked / requires_newer_app / incompatible_epoch.
        let accion: String
        let versionInstalada: String?
        var id: String { titleID }
    }

    struct Instantanea: Sendable {
        let firmaVerificada: Bool
        let canal: String
        let generadoEl: String
        let serial: Int64
        let entradas: [Entrada]
        let error: String?
    }

    /// La última instantánea verificada guardada, sin red.
    /// La firma se reverifica al leerla, como la lista de
    /// mod kits: se confiaba en el «signature_verified»
    /// del eval guardado, así que un feed/eval sustituido
    /// o restaurado de una copia vieja (o la pareja a
    /// medias de un corte entre las escrituras de
    /// guardarCache) salía como verificado y ofrecía
    /// descargar sus kits, y el anti-rollback de serial/
    /// fecha solo corría al bajar, nunca sobre lo
    /// guardado. Sin reverificar, la instantánea se
    /// enseña pero no manda descargar nada.
    private static let cerrojoFirmaGuardada = NSLock()
    private static var selloFirmaVerificada = ""
    /// Captura/escritura del trío feed/firma/eval
    /// (r109-08.11): leerlo a mitad de guardarCache
    /// daba una instantánea rasgada que se enseñaba
    /// como no verificada y ya no se recargaba. Solo
    /// se mantiene al capturar/escribir los archivos,
    /// nunca al analizar ni al tomar el cerrojo de
    /// confianza (guardarCache va dentro de ese:
    /// mantener este al tomarlo sería invertir el
    /// orden y colgar los dos).
    private static let cerrojoCache = NSLock()
    // Formateadores Retry-After por patrón
    // (r151-08.2): cada respuesta reintentable
    // creaba un DateFormatter y le cambiaba el
    // dateFormat hasta ~70 veces (cada cambio
    // recompila el patrón en ICU) hasta casar.
    // Uno por patrón, creado al primer uso y
    // con cerrojo: DateFormatter no es seguro
    // entre hilos. Mismo orden de patrones.
    private static let cerrojoFormatoRetry = NSLock()
    nonisolated(unsafe) private static var
        formatosRetry: [String: DateFormatter] = [:]
    // Tablas de reintento una vez
    // (r154-08.8/08.9): meses, zonas,
    // patrones de fecha (~70) y los
    // conjuntos de códigos definitivos
    // (URL/Cocoa/POSIX, ~190 valores) se
    // construían como literales en cada
    // respuesta reintentable y en cada
    // error juzgado. Mismos valores y
    // mismo orden de patrones.
    private static let mesesEnterosRetry: [(String, String)] = [("January", "Jan"),
                                ("February", "Feb"),
                                ("March", "Mar"),
                                ("April", "Apr"),
                                ("June", "Jun"),
                                ("July", "Jul"),
                                ("August", "Aug"),
                                ("September", "Sep"),
                                ("October", "Oct"),
                                ("November", "Nov"),
                                ("December", "Dec")]
    private static let zonasRetry: [String] = [" GMT", " UTC", " UT", " Z"]
    private static let mesesCortosRetry: [String] = ["Jan", "Feb", "Mar", "Apr", "May",
            "Jun", "Jul", "Aug", "Sep", "Oct",
            "Nov", "Dec"]
    private static let patronesRetry: [String] = ["EEE, dd MMM yyyy HH:mm:ss zzz",
                       "EEEE, dd-MMM-yy HH:mm:ss zzz",
                       "EEE MMM d HH:mm:ss yyyy",
                       "EEE MMM dd HH:mm:ss yyyy",
                       // asctime rellena el día de un
                       // dígito con un espacio más
                       // (r112-08.19) y el IMF-fixdate
                       // puede traer GMT literal.
                       "EEE MMM  d HH:mm:ss yyyy",
                       "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
                       // Día de un dígito y zona
                       // UTC/UT/Z (r119-08.12),
                       // gemelo de r112-08.19:
                       // reintentaban a 1 s/2 s
                       // contra lo pedido.
                       "EEE, d MMM yyyy HH:mm:ss zzz",
                       "EEE, dd MMM yyyy HH:mm:ss 'UTC'",
                       "EEE, dd MMM yyyy HH:mm:ss 'UT'",
                       "EEE, dd MMM yyyy HH:mm:ss 'Z'",
                       "EEEE, d-MMM-yy HH:mm:ss zzz",
                       // Día de un dígito con
                       // UTC/UT/Z, RFC 850 con
                       // esas zonas y offset
                       // numérico (r120-08.13),
                       // gemelo de r119-08.12:
                       // «Wed, 1 Jan 2027 …
                       // UTC» y «… +0000» aún
                       // reintentaban a 1 s/2 s
                       // contra lo pedido.
                       "EEE, d MMM yyyy HH:mm:ss 'UTC'",
                       "EEE, d MMM yyyy HH:mm:ss 'UT'",
                       "EEE, d MMM yyyy HH:mm:ss 'Z'",
                       "EEEE, dd-MMM-yy HH:mm:ss 'UTC'",
                       "EEEE, dd-MMM-yy HH:mm:ss 'UT'",
                       "EEEE, dd-MMM-yy HH:mm:ss 'Z'",
                       "EEEE, d-MMM-yy HH:mm:ss 'UTC'",
                       "EEEE, d-MMM-yy HH:mm:ss 'UT'",
                       "EEEE, d-MMM-yy HH:mm:ss 'Z'",
                       "EEE, dd MMM yyyy HH:mm:ss Z",
                       "EEE, d MMM yyyy HH:mm:ss Z",
                       "EEE, dd MMM yyyy HH:mm:ss ZZZZZ",
                       "EEE, d MMM yyyy HH:mm:ss ZZZZZ",
                       // Nombre entero, año de
                       // cuatro dígitos en la
                       // RFC 850 y sin segundos
                       // (r121-08.13), gemelo de
                       // r120-08.13.
                       "EEEE, dd MMM yyyy HH:mm:ss zzz",
                       "EEE, dd MMMM yyyy HH:mm:ss zzz",
                       "EEEE, dd-MMM-yyyy HH:mm:ss zzz",
                       "EEE, dd MMM yyyy HH:mm zzz",
                       "EEE, d MMM yyyy HH:mm zzz",
                       // Sin segundos en RFC 850/
                       // asctime y fracción en
                       // IMF-fixdate (r125-08.20),
                       // gemelo de r121-08.13.
                       "EEEE, dd-MMM-yy HH:mm zzz",
                       "EEE MMM d HH:mm yyyy",
                       "EEE MMM dd HH:mm yyyy",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS zzz",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS 'GMT'",
                       // Las que faltaban
                       // (r126-08.18), gemelo de
                       // r125-08.20: asctime con
                       // doble espacio sin segundos,
                       // RFC 850 de un dígito sin
                       // segundos y fracción con
                       // UTC/UT/Z/offset/nombre
                       // entero.
                       "EEE MMM  d HH:mm yyyy",
                       "EEEE, d-MMM-yy HH:mm zzz",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS 'UTC'",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS 'UT'",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS 'Z'",
                       "EEE, d MMM yyyy HH:mm:ss.SSS zzz",
                       "EEE, dd MMM yyyy HH:mm:ss.SSS Z",
                       "EEE, dd MMMM yyyy HH:mm:ss.SSS zzz",
                        "EEEE, dd-MMM-yy HH:mm:ss.SSS zzz",
                        "EEE MMM d HH:mm:ss.SSS yyyy",
                       // Las de r127-08.17 tal cual,
                       // además de normalizadas
                       // arriba: IMF de dos dígitos,
                       // asctime con zona y RFC 850
                       // con el mes entero.
                       "EEE, dd MMM yy HH:mm:ss zzz",
                       "EEE, d MMM yy HH:mm:ss zzz",
                       "EEE MMM d HH:mm:ss yyyy zzz",
                       "EEE MMM  d HH:mm:ss yyyy zzz",
                       "EEE MMM dd HH:mm:ss yyyy zzz",
                       "EEEE, dd-MMMM-yy HH:mm:ss zzz",
                       "EEEE, d-MMMM-yy HH:mm:ss zzz",
                       // Sin día de semana ni coma
                       // (r128-08.17), gemelo de
                       // r127-08.17: «01 Jan 2027
                       // … GMT» y «Wed 01 Jan 2027
                       // … GMT» no casaban.
                       "dd MMM yyyy HH:mm:ss zzz",
                       "d MMM yyyy HH:mm:ss zzz",
                       "EEE dd MMM yyyy HH:mm:ss zzz",
                       "EEE d MMM yyyy HH:mm:ss zzz",
                       "EEEE dd MMM yyyy HH:mm:ss zzz",
                       "dd MMM yyyy HH:mm:ss 'GMT'",
                       "EEE dd MMM yyyy HH:mm:ss 'GMT'",
                       // Sin zona y con GMT/UTC
                       // seguido de offset
                       // (r129-08.19), gemelo de
                       // r128-08.17: «Wed, 01 Jan
                       // 2027 00:00:00» a secas y
                       // «… GMT+00:00» no casaban
                       // y se reintentaba a 1 s/2 s
                       // contra lo pedido. Sin zona
                       // manda el GMT del formato.
                       "EEE, dd MMM yyyy HH:mm:ss",
                       "EEE, d MMM yyyy HH:mm:ss",
                       "dd MMM yyyy HH:mm:ss",
                       "EEE, dd MMM yyyy HH:mm:ss 'GMT'ZZZZZ",
                       "EEE, d MMM yyyy HH:mm:ss 'GMT'ZZZZZ",
                       "EEE, dd MMM yyyy HH:mm:ss 'UTC'ZZZZZ",
                       "EEE, d MMM yyyy HH:mm:ss 'UTC'ZZZZZ"]
    private static let codigosURLDefinitivos: Set<URLError.Code> = [.badURL, .unsupportedURL,
            // Definitivos que faltaban (r114-08.14):
            // datos no permitidos, roaming apagado,
            // llamada activa y redirecciones que no
            // llevan a ningún sitio se pedían tres
            // veces igual que el 404 de r105.
            .dataNotAllowed, .internationalRoamingOff,
            .callIsActive, .httpTooManyRedirects,
            .redirectToNonExistentLocation,
            .secureConnectionFailed,
            .serverCertificateHasBadDate,
            .serverCertificateUntrusted,
            .serverCertificateHasUnknownRoot,
            .serverCertificateNotYetValid,
            .clientCertificateRejected,
            .userAuthenticationRequired,
            .userCancelledAuthentication,
            // Definitivos que faltaban (r115-08.18):
            // ATS, archivo que no existe/es carpeta,
            // sin permiso de lectura y datos que no
            // se pueden decodificar.
            .appTransportSecurityRequiresSecureConnection,
            .fileDoesNotExist, .fileIsDirectory,
            .noPermissionsToReadFile,
            .cannotDecodeRawData,
            // Los que faltaban (r116-08.14):
            // contenido/respuesta que no se puede
            // decodificar ni parsear no sale a la
            // segunda.
            .cannotDecodeContentData,
            .cannotParseResponse,
            .downloadDecodingFailedMidStream,
            .downloadDecodingFailedToComplete,
            // Los de archivo que faltaban
            // (r117-08.13): crear/abrir/escribir/
            // borrar/mover y el tope de datos no
            // salen a la segunda.
            .cannotCreateFile, .cannotOpenFile,
            .cannotCloseFile, .cannotWriteToFile,
            .cannotRemoveFile, .cannotMoveFile,
            .dataLengthExceedsMaximum,
            .clientCertificateRequired,
            // Sesión de fondo imposible
            // (r118-08.14), gemelo de
            // r117-08.13 en los que
            // faltaban.
            .backgroundSessionRequiresSharedContainer,
            .backgroundSessionInUseByAnotherProcess,
            .backgroundSessionWasDisconnected,
            // Los que faltaban
            // (r120-08.15), gemelo de
            // r118-08.14: recurso no
            // disponible, no se puede
            // cargar de la red y cuerpo
            // de petición agotado no
            // salen a la segunda.
            .resourceUnavailable,
            .cannotLoadFromNetwork,
            .requestBodyStreamExhausted]
    private static let codigosCocoaDefinitivos: Set<Int> = [CocoaError.fileWriteNoPermission.rawValue,
            CocoaError.fileReadNoPermission.rawValue,
            CocoaError.fileWriteFileExists.rawValue,
            CocoaError.fileWriteVolumeReadOnly.rawValue,
            CocoaError.fileWriteInvalidFileName.rawValue,
            CocoaError.fileReadCorruptFile.rawValue,
            // Los que faltaban (r117-08.13):
            // demasiado grande, esquema no
            // soportado y codificación imposible.
            CocoaError.fileReadTooLarge.rawValue,
            CocoaError.fileReadUnsupportedScheme
                .rawValue,
            CocoaError
                .fileReadInapplicableStringEncoding
                .rawValue,
            CocoaError.fileWriteUnsupportedScheme
                .rawValue,
            CocoaError
                .fileWriteInapplicableStringEncoding
                .rawValue,
            CocoaError.fileReadUnknownStringEncoding
                .rawValue,
            // No existe / cancelado por el usuario
            // (r114-08.14): 4 = fileNoSuchFile,
            // 260 = fileReadNoSuchFile,
            // 3072 = userCancelled.
            // Y los que faltaban
            // (r118-08.14): 258 nombre
            // inválido al leer, 3328 no
            // soportado, 3584-3588
            // ejecutable, 3840-3842/
            // 3851-3852 plist, 4354 cuota
            // iCloud, 4864-4866 coder.
            // Y los que faltaban
            // (r119-08.13): 256/512
            // desconocido al leer/
            // escribir, 640 cerrojo,
            // 768 desmontar, 1024
            // validación, 1280 formato,
            // 1536-1538 plist y 4352 XPC
            // no salen a la segunda.
            // Y los que faltaban
            // (r120-08.20), gemelo de
            // r119-08.13: 1025-1038
            // validación y 4096-4099
            // XPC no salen a la
            // segunda.
            4, 255, 256, 258, 260, 512, 640,  // r122-08.16: 255 cerrojo
            768, 1024, 1025, 1026, 1027,
            1028, 1029, 1030, 1031, 1032, 1033,  // r121-08.16: 1029 y 4353
            1034, 1035, 1036, 1037, 1038,
            4096, 4097, 4098, 4099,
            1280, 1536, 1537,
            1538, 3072, 3328, 4352,
            3584, 3585, 3586, 3587, 3588,
            3840, 3841, 3842, 3851, 3852,
            4353, 4354, 4864, 4865, 4866,
            // Rangos Cocoa que faltaban
            // (r123-08.16), gemelo de
            // r122-08.16: formato (2048),
            // handoff (4608), proveedor de
            // archivos (5120), compartir en
            // la nube (5376) y compresión
            // (5632) no salen a la segunda.
            2048, 4608, 4609, 4610, 4611,
            4612, 5120, 5376, 5632]
    private static let codigosPOSIXDefinitivos: Set<Int> = [1, 2, 3, 6, 7, 8, 9, 10, 11, 12, 16, 23, 24, 26, 32, 40,  // r122-08.15; 26 ETXTBSY faltaba (r125-08.19)
            13, 14, 15, 17, 18, 19, 20,
            21, 22, 25, 26, 29, 33, 34,
            38, 39, 41, 42, 43, 44, 46,
            47, 58, 70, 71, 90, 91, 94,
            95, 96, 97, 98, 99, 100, 101,
            27, 30, 31, 45, 62, 63, 66, 67, 68,
            69, 72, 73, 74, 75, 76, 77, 78, 79,
            80, 81, 82, 83, 84, 85, 86, 87, 88,
            89, 92, 93, 102, 103, 104, 105,
            106]

    private static func fechaRetry(
        patron: String, texto: String) -> Date? {
        cerrojoFormatoRetry.lock()
        defer { cerrojoFormatoRetry.unlock() }
        let formato: DateFormatter
        if let guardado = formatosRetry[patron] {
            formato = guardado
        } else {
            formato = DateFormatter()
            formato.calendar =
                Calendar(identifier: .gregorian)
            formato.locale =
                Locale(identifier: "en_US_POSIX")
            formato.timeZone =
                TimeZone(secondsFromGMT: 0)
            formato.dateFormat = patron
            formatosRetry[patron] = formato
        }
        return formato.date(from: texto)
    }

    static func instantaneaGuardada() -> Instantanea? {
        // Mantenimiento de la caché al abrir Ajustes/kits:
        // la preparación vieja de Application Support y
        // los temporales de instalación abandonados se
        // podan aquí, y la caché del feed queda fuera de
        // la copia (abajo).
        // r239 (05-2): antes de podar, una instalación
        // cortada entre sus dos mitades se completa o se
        // revierte; podar primero se llevaba su respaldo.
        recuperarKitsPendientes()
        podarTemporalesKits()
        // kits-feed como enlace: podar la preparación
        // vieja borraba dentro de la carpeta apuntada y
        // excluirDeCopia marcaba sus feed.json/.sig/.eval
        // fuera de la copia; la confianza guardada también
        // saldría de ahí. Sin instantánea hasta quitarlo.
        // Con kits-feed enlace/archivo, error con
        // el nombre a quitar (r116-08.16), como
        // sincronizar antes de descargar: nil sin
        // motivo dejaba la lista vacía en Ajustes
        // y el nombre solo salía al buscar.
        if enlaceEnRuta(carpetaCache()) {
            return Instantanea(
                firmaVerificada: false, canal: "",
                generadoEl: "", serial: 0,
                entradas: [],
                error: "La carpeta kits-feed de la "
                    + "app es un enlace simbólico: "
                    + "quítalo y busca kits de nuevo.")
        }
        if let mensaje = archivoDondeVaCarpeta(
            carpetaCache(), nombre: "kits-feed") {
            return Instantanea(
                firmaVerificada: false, canal: "",
                generadoEl: "", serial: 0,
                entradas: [], error: mensaje)
        }
        podarPreparacionVieja()
        // feed.json/.sig/.eval son caché regenerable
        // buscando de nuevo (el suelo anti-rollback vive
        // en las preferencias, que sí se copian): fuera
        // de la copia, también los que ya hubiera de
        // antes. Las delegaciones/revocaciones NO: son
        // el suelo de confianza y sin ellas un kit
        // revocado volvería a salir de confianza tras
        // restaurar.
        for nombre in ["feed.json", "feed.json.sig",
                       "feed.eval.json"]
        where !PartidasJuegoView.esEnlace(
            archivoCache(nombre)) {
            // Como enlace, excluirDeCopia marcaba el
            // archivo apuntado fuera de la copia.
            RutasJuego.excluirDeCopia(archivoCache(nombre))
        }
        // Trío como enlace/carpeta con su nombre
        // (r117-08.12), gemelo de r116-08.16 en
        // los archivos: feed.json enlace se leía
        // de la carpeta apuntada y como carpeta
        // la instantánea era nil sin motivo, con
        // la lista vacía en Ajustes.
        for nombre in ["feed.json", "feed.json.sig",
                       "feed.eval.json"] {
            let archivo = archivoCache(nombre)
            let esCarpeta = (try? archivo
                .resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey]))
                .map({ $0.isDirectory == true
                    && $0.isSymbolicLink != true })
                == true
            if PartidasJuegoView.esEnlace(archivo)
                || esCarpeta {
                return Instantanea(
                    firmaVerificada: false, canal: "",
                    generadoEl: "", serial: 0,
                    entradas: [],
                    error: "Hay "
                        + (esCarpeta
                           ? "una carpeta"
                           : "un enlace simbólico")
                        + " donde va la caché del "
                        + "feed (\(nombre)): quítalo "
                        + "y busca kits de nuevo.")
            }
        }
        // Con tope: una caché enorme se cargaba entera en
        // cada apertura de Ajustes/kits. El trío se
        // captura bajo cerrojoCache (r109-08.11).
        cerrojoCache.lock()
        let evalCapturado = archivoCache("feed.eval.json")
            .datosSiNoPasaDe(maxFeed)
        let feedCapturado = archivoCache("feed.json")
            .datosSiNoPasaDe(maxFeed)
        let firmaCapturada = archivoCache("feed.json.sig")
            .datosSiNoPasaDe(maxFirma)
        cerrojoCache.unlock()
        guard let eval = evalCapturado,
              let feed = feedCapturado
        else {
            // Presente pero ilegible o pasado del
            // tope no es «nunca se buscó»
            // (r117-08.12): nil mudo dejaba la
            // lista vacía sin decir qué quitar.
            for (nombre, capturado) in [
                ("feed.json", feedCapturado),
                ("feed.eval.json", evalCapturado)]
            where capturado == nil
                && FileManager.default.fileExists(
                    atPath: archivoCache(nombre).path) {
                return Instantanea(
                    firmaVerificada: false, canal: "",
                    generadoEl: "", serial: 0,
                    entradas: [],
                    error: "La caché del feed "
                        + "(\(nombre)) no se pudo "
                        + "leer o pasa de 16 MB: "
                        + "quita ese archivo y busca "
                        + "kits de nuevo.")
            }
            return nil
        }
        // Feed parseado una vez (r153-08.1):
        // serialDe lo acotaba y parseaba entero
        // (hasta 16 MiB) y analizar lo volvía a
        // acotar y parsear para los kits, en
        // cada apertura de Ajustes.
        let feedParseado = objetoFeedDe(feed)
        let instantanea = analizar(
            feed: feed, evaluacion: eval,
            serial: serialDe(
                objetoFeed: feedParseado.objeto),
            objetoFeed: .some(feedParseado.objeto),
            feedAcotado: feedParseado.acotado)
        // Firma presente pero ilegible o
        // pasada de 4 KiB, con su nombre
        // (r118-08.12), gemelo de
        // r117-08.12 en feed/eval: caía
        // al genérico «no se puede
        // reverificar» sin decir qué
        // quitar.
        let firmaIlegible = firmaCapturada == nil
            && FileManager.default.fileExists(
                atPath: archivoCache(
                    "feed.json.sig").path)
        guard instantanea.firmaVerificada,
              rechazoRollback(
                  serial: instantanea.serial,
                  generadoEl: instantanea.generadoEl) == nil,
              firmaGuardadaValida(feed: feed, evaluacion: eval,
                                  firmaCruda: firmaCapturada,
                                  instantanea: instantanea)
        else {
            return Instantanea(
                firmaVerificada: false,
                canal: instantanea.canal,
                generadoEl: instantanea.generadoEl,
                serial: instantanea.serial,
                entradas: instantanea.entradas,
                error: firmaIlegible
                    ? "La caché del feed "
                        + "(feed.json.sig) no se "
                        + "pudo leer o pasa de "
                        + "4 KiB: quita ese archivo "
                        + "y busca kits de nuevo."
                    : instantanea.error
                        ?? "La instantánea guardada del feed ya "
                        + "no se puede reverificar (firma, serial "
                        + "o fecha): busca kits de nuevo.")
        }
        return instantanea
    }

    /// La guardada, leída fuera del hilo principal
    /// (r108-08.19): el sello hashea feed/eval y
    /// delegaciones/revocaciones enteros y `analizar`
    /// parsea los dos JSON antes de poder reusar el
    /// «válido» cacheado; al abrir Ajustes eso corría
    /// en onAppear y congelaba la vista con un feed
    /// grande aunque nada hubiera cambiado. El sello
    /// por contenido no se debilita a tamaño+fecha:
    /// sustituir el eval conservándolos reutilizaría
    /// el «válido» de otro contenido.
    static func instantaneaGuardadaEnFondo()
        async -> Instantanea? {
        await Task.detached(priority: .userInitiated) {
            instantaneaGuardada()
        }.value
    }

    /// ¿El feed guardado casa con su firma, con la
    /// confianza guardada y con el eval que lo acompaña?
    /// Cacheado por sello con la huella del contenido:
    /// tamaño y fecha no bastan, porque sustituir el
    /// eval (o la firma/confianza) conservándolos
    /// reutilizaba el «válido» de otro contenido.
    private static func firmaGuardadaValida(
        feed: Data, evaluacion: Data,
        firmaCruda: Data?,
        instantanea: Instantanea) -> Bool {
        func selloDe(_ nombre: String, maximo: Int) -> String {
            let archivo = archivoCache(nombre)
            let valores = try? archivo
                .resourceValues(forKeys: [
                    .fileSizeKey, .contentModificationDateKey])
            let huella = archivo.datosSiNoPasaDe(maximo)
                .map { sha256Hex($0) } ?? "ilegible"
            // Enlace en el sello (r110-08.17): un enlace
            // a un archivo con el mismo contenido,
            // tamaño y fecha reutilizaba el «válido»
            // sin pasar por aplicarConfianzaGuardada,
            // que sí rechaza el enlace.
            let enlace = PartidasJuegoView.esEnlace(archivo)
                || enlaceEnRuta(carpetaCache())
            return "\(valores?.fileSize ?? -1)\u{1}"
                + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                + "\u{1}\(huella)\u{1}\(enlace)"
        }
        let sello = sha256Hex(feed) + "\u{1}"
            + sha256Hex(evaluacion) + "\u{1}"
            // La firma capturada con el trío
            // (r109-08.11), no releída de disco.
            + (firmaCruda.map { sha256Hex($0) }
                ?? "ilegible")
            + "\u{1}" + selloDe("delegations.toml",
                                maximo: maxConfianza)
            + "\u{1}" + selloDe("revocations.toml",
                                maximo: maxConfianza)
            + "\u{1}\(instantanea.serial)"
            + "\u{1}\(instantanea.generadoEl)"
        cerrojoFirmaGuardada.lock()
        if selloFirmaVerificada == sello {
            cerrojoFirmaGuardada.unlock()
            return true
        }
        cerrojoFirmaGuardada.unlock()
        // El eval tiene que ser de este feed: un corte
        // entre escribir feed/firma y eval dejaba las
        // entradas del anterior con el serial del nuevo.
        func objeto(_ datos: Data) -> [String: Any]? {
            guard jsonAcotado(datos) else { return nil }
            return (try? JSONSerialization.jsonObject(with: datos))
                as? [String: Any]
        }
        guard let objetoFeed = objeto(feed),
              let objetoEval = objeto(evaluacion)
        else { return false }
        // Recortado como al analizar (r113-08.14):
        // un generated_at con espacios alrededor se
        // aceptaba al sincronizar y aquí, crudo, no
        // casaba con el recortado de la instantánea
        // y la guardada salía sin reverificar.
        if let generadoFeed = textoOpt(objetoFeed["generated_at"]),
           campoMaquina(generadoFeed, maximo: 64)
               != instantanea.generadoEl {
            return false
        }
        if let serialEval = KitsPnk.enteroJSON(
            objetoEval["serial"])
            ?? KitsPnk.enteroJSON(objetoEval["version"]),
           serialEval != instantanea.serial {
            return false
        }
        guard let firmaCruda,
              let firmaHex = try? normalizarFirma(firmaCruda),
              let feedTexto = String(data: feed,
                                     encoding: .utf8)
        else { return false }
        // Aplicar la guardada y verificar, en la misma
        // sección (KitsPnk.cerrojoConfianza): una
        // sincronización concurrente no puede cambiar
        // la confianza global entre medias.
        let resultado: KitsPnk.Resultado
        do {
            resultado = try { () throws -> KitsPnk.Resultado in
                KitsPnk.tomarCerrojoConfianza()
                defer { KitsPnk.soltarCerrojoConfianza() }
                let confianza = try aplicarConfianzaGuardada()
                guard confianza.esCorrecto else {
                    throw ErrorFeed.mensaje(
                        confianza.errorTexto
                        ?? "No se pudo aplicar la confianza guardada.")
                }
                return KitsPnk.verificarFeed(
                    feedJson: feedTexto, firmaHex: firmaHex,
                    clavePublicaHex: "", instaladosJson: "[]")
            }()
        } catch { return false }
        guard let datos = resultado.json.data(using: .utf8),
              let objetoResultado = objeto(datos),
              // Booleano exacto, no `as? Bool`: un 1 JSON
              // puentea a true y la reverificación daba
              // por firmado lo que el verificador no
              // firmó (la clase que KitsPnk ya cerró).
              KitsPnk.esBoolJSON(
                  objetoResultado["signature_verified"], true),
              KitsPnk.esBoolJSON(objetoResultado["ok"], true),
              textoOpt(objetoResultado["generated_at"])
                  .map({
                      campoMaquina($0, maximo: 64)
                          == instantanea.generadoEl
                  })
                  ?? true
        else { return false }
        if let serialResultado = KitsPnk.enteroJSON(
                objetoResultado["serial"])
                ?? KitsPnk.enteroJSON(objetoResultado["version"]),
           serialResultado != instantanea.serial {
            return false
        }
        // El eval guardado tiene que decir lo mismo que
        // la reverificación de este feed: serial y fecha
        // iguales no atan las entradas, y un eval
        // sustituido ofrecía otra URL/huella/versión (un
        // kit viejo firmado, por ejemplo) como si el
        // feed firmado lo dijera. Solo difieren acción y
        // versión instalada, que dependen de los
        // instalados con los que se evaluó al guardar.
        // Sin reparsear (r153-08.1): feed y
        // resultado ya están parseados arriba
        // (objetoFeed/objetoResultado, con su
        // guarda de profundidad) y analizar los
        // acotaba y parseaba otra vez enteros.
        let reverificada = analizar(
            feed: feed, evaluacion: datos,
            serial: instantanea.serial,
            objetoEvaluacion: objetoResultado,
            objetoFeed: .some(objetoFeed),
            feedAcotado: true)
        // Esenciales sin copias (r154-08.1):
        // esenciales() copiaba las dos listas
        // enteras (hasta 5 000 Entrada cada
        // una) en cada reverificación al
        // abrir Ajustes, solo para comparar
        // campo a campo sin acción ni versión
        // instalada. Mismo veredicto: misma
        // cuenta y cada pareja igual en esos
        // nueve campos.
        // Por índices (r197-08.1): el zip
        // copiaba cada Entrada de las dos
        // listas (hasta 5 000 cada una)
        // en cada reverificación para
        // leer sus campos.
        guard reverificada.canal == instantanea.canal,
              reverificada.entradas.count
                == instantanea.entradas.count,
              reverificada.entradas.indices
                .allSatisfy({ indice in
                  reverificada.entradas[indice]
                      .titleID
                      == instantanea.entradas[indice]
                          .titleID
                      && reverificada.entradas[indice]
                          .nombre
                          == instantanea
                              .entradas[indice].nombre
                      && reverificada.entradas[indice]
                          .version
                          == instantanea
                              .entradas[indice].version
                      && reverificada.entradas[indice]
                          .urlDescarga
                          == instantanea
                              .entradas[indice]
                              .urlDescarga
                      && reverificada.entradas[indice]
                          .sha256
                          == instantanea
                              .entradas[indice].sha256
                      && reverificada.entradas[indice]
                          .tamano
                          == instantanea
                              .entradas[indice].tamano
                      && reverificada.entradas[indice]
                          .usable
                          == instantanea
                              .entradas[indice].usable
                      && reverificada.entradas[indice]
                          .versionMinimaApp
                          == instantanea
                              .entradas[indice]
                              .versionMinimaApp
                      && reverificada.entradas[indice]
                          .nivelConfianza
                          == instantanea
                              .entradas[indice]
                              .nivelConfianza
                      // Una pasada (r180-08.8): el
                      // veredicto de acción recorría
                      // las dos listas otra
                      // vez (5.000 entradas) tras
                      // esta. Mismo veredicto.
                      && ((reverificada
                              .entradas[indice].accion
                              != "downgrade_blocked"
                          && reverificada
                              .entradas[indice].accion
                              != "requires_newer_app"
                          && reverificada
                              .entradas[indice].accion
                              != "incompatible_epoch")
                          || reverificada
                              .entradas[indice].accion
                              == instantanea
                                  .entradas[indice]
                                  .accion)
              })
        else { return false }
        // La acción no va en esenciales porque depende
        // de los instalados con los que se evaluó al
        // guardar, pero un bloqueo de la reverificación
        // no lo puede tapar un eval sustituido con
        // «install» (r107-08.16): si reverificar dice
        // downgrade_blocked/requires_newer_app/
        // incompatible_epoch, la guardada tiene que
        // decir lo mismo. Queda abierto el downgrade
        // que solo se ve con la lista de instalados,
        // que la reverificación no recibe («[]»).
        cerrojoFirmaGuardada.lock()
        selloFirmaVerificada = sello
        cerrojoFirmaGuardada.unlock()
        return true
    }

    // MARK: Sincronizar (solo con permiso, o a petición expresa)

    /// Busca kits nuevos. Sin permiso no toca la red, salvo que el
    /// jugador lo pida ahora mismo (`aPeticionDelJugador`, el botón
    /// «Buscar ahora» de Ajustes, como `syncFeedManual` del original).
    /// `instaladosJSON` es la lista de kits instalados en el formato
    /// del verificador; vacía si aún no hay ninguno.
    // Una sincronización a la vez: al abrir, BGTask y el
    // botón manual podían solaparse y la vieja terminar
    // después pisando caché/confianza/serial de la nueva.
    private static let cerrojoSincronizar = NSLock()
    private static var sincronizando = false
    private static var kitsDescargando: Set<String> = []
    // r230 (08-3): generación de cada preparado por
    // ruta, bajo cerrojoSincronizar. Sustituye a la
    // fecha al descartar: con el reloj atrasado entre
    // dos preparados, el toque del nuevo no era
    // posterior al sello del viejo y su descarte
    // tardío borraba el archivo del nuevo.
    private static var generacionesPreparado: [String: Int] = [:]
    private static var siguienteGeneracionPreparado = 0
    // La confianza del verificador es estado global
    // (KitsPnk.fijarConfianza): aplicar y juzgar tienen
    // que ir en la misma sección crítica, y esa sección
    // es KitsPnk.cerrojoConfianza, el compartido: con un
    // cerrojo propio de este archivo, un llamador de
    // fuera (aplicarConfianzaGuardada + verificar en
    // otra pantalla, o el constructor eligiendo kit)
    // podía colarse entre verificar la candidata aquí
    // y activarla, y la sincronización activaba sobre
    // otra confianza (y al revés: una instalación
    // juzgaba a mitad de la activación). La candidata
    // no se activa hasta que el feed pasa
    // (r108-08.11) y el cerrojo también es el de Rust,
    // que excluye al packer por ctypes (r108-08.12).
    // Es recursivo: fijarConfianza/verificarFeed/
    // instalar lo vuelven a tomar dentro. Nunca se
    // mantiene a través de una descarga: la
    // sincronización baja todo primero y solo lo toma
    // para verificar, activar y guardar.

    /// ¿Ya hay una sincronización corriendo (fondo u
    /// otra instancia)? Para no ofrecer «Buscar
    /// ahora»/«Cancelar» falsos (r111-07.9).
    static var hayBusquedaEnCurso: Bool {
        cerrojoSincronizar.lock()
        defer { cerrojoSincronizar.unlock() }
        return sincronizando
    }

    static func sincronizar(aPeticionDelJugador: Bool = false,
                            instaladosJSON: String = "[]") async -> Instantanea {
        cerrojoSincronizar.lock()
        if sincronizando {
            cerrojoSincronizar.unlock()
            // En fondo (r111-08.11): leerla aquí hasheaba
            // y parseaba hasta ~40 MiB en el hilo que
            // llamó, el principal desde el botón.
            if let guardada =
                await instantaneaGuardadaEnFondo() {
                return Instantanea(
                    firmaVerificada: guardada.firmaVerificada,
                    canal: guardada.canal,
                    generadoEl: guardada.generadoEl,
                    serial: guardada.serial,
                    entradas: guardada.entradas,
                    error: "Ya hay una búsqueda de kits en curso.")
            }
            return Instantanea(
                firmaVerificada: false, canal: "", generadoEl: "",
                serial: 0, entradas: [],
                error: "Ya hay una búsqueda de kits en curso.")
        }
        sincronizando = true
        cerrojoSincronizar.unlock()
        defer {
            cerrojoSincronizar.lock()
            sincronizando = false
            cerrojoSincronizar.unlock()
        }
        return await sincronizarInterno(
            aPeticionDelJugador: aPeticionDelJugador,
            instaladosJSON: instaladosJSON)
    }

    private static func sincronizarInterno(
        aPeticionDelJugador: Bool,
        instaladosJSON: String) async -> Instantanea {
        guard permitido || aPeticionDelJugador else {
            return Instantanea(firmaVerificada: false, canal: "",
                               generadoEl: "", serial: 0, entradas: [],
                               error: "La búsqueda de kits nuevos está apagada.")
        }
        // Que el corte fue apagar el permiso, como
        // hecho y no como subcadena del mensaje
        // (r113-08.15): un error del eval/servidor
        // que trajera «se apagó mientras buscaba»
        // en su texto no contaba como intento del
        // día y cada apertura reintentaba entera.
        var permisoApagado = false
        do {
            // Apagar el permiso a mitad detiene lo automático
            // antes de la siguiente descarga y antes de
            // guardar; la petición expresa del jugador sigue.
            func permisoSigue() throws {
                // Cancelada (expiración BGTask o salir de
                // la pantalla) tampoco sigue ni guarda.
                try Task.checkCancellation()
                guard permitido || aPeticionDelJugador else {
                    permisoApagado = true
                    throw ErrorFeed.mensaje(
                        "La búsqueda de kits nuevos se apagó "
                        + "mientras buscaba: no se ha guardado nada.")
                }
            }
            // Carpeta de confianza/caché como
            // archivo y suelos ilegibles, antes de
            // bajar nada (r115-08.13/12): buscar de
            // nuevo repetía la descarga entera para
            // morir al guardar con el genérico.
            if let mensaje = archivoDondeVaCarpeta(
                carpetaCache(), nombre: "kits-feed") {
                throw ErrorFeed.mensaje(mensaje)
            }
            if enlaceEnRuta(carpetaCache()) {
                throw ErrorFeed.mensaje(
                    "La carpeta de confianza del feed es "
                    + "un enlace simbólico: no se busca "
                    + "kits ahí.")
            }
            if suelosDiscoIlegibles {
                throw ErrorFeed.mensaje(
                    mensajeSuelosIlegibles)
            }
            // Confianza guardada ilegible juzgada
            // antes de descargar (r116-08.12),
            // gemelo de r115-08.12 en el documento:
            // delegaciones/revocaciones como
            // enlace, ilegibles o de más de 4 MiB
            // decían «busca kits de nuevo para
            // reponerla», pero la búsqueda bajaba
            // todo y moría en confianzaGuardada
            // antes de guardarConfianza, sin
            // reponerla nunca ni nombrar el
            // archivo a quitar.
            _ = try confianzaGuardada()
            // Trío de caché como carpeta,
            // antes de bajar (r118-08.19),
            // gemelo de la confianza de
            // r116-08.12: guardarCache lo
            // juzgaba tras bajarlo todo y
            // cada búsqueda repetía la
            // descarga para morir igual.
            for nombre in ["feed.json",
                           "feed.json.sig",
                           "feed.eval.json"] {
                let destino = archivoCache(nombre)
                if (try? destino.resourceValues(
                        forKeys: [.isDirectoryKey,
                                  .isSymbolicLinkKey]))
                    .map({ $0.isDirectory == true
                        && $0.isSymbolicLink
                            != true }) == true {
                    throw ErrorFeed.mensaje(
                        "Hay una carpeta donde va "
                        + "la caché del feed "
                        + "(\(nombre)): quítala y "
                        + "busca kits de nuevo.")
                }
            }
            // Sin exigir el máximo antes de
            // bajar (r118-08.16), gemelo de
            // r117-08.20: un feed de KiB se
            // bloqueaba pidiendo 40 MiB
            // libres; el espacio real se
            // juzga con los bytes ya
            // bajados, antes de guardar,
            // abajo.
            let base = try urlHTTPS(urlBase)
            // Delegaciones y revocaciones: solo un 404 es
            // «no hay». Otro fallo aborta la búsqueda
            // (abajo): seguir con la confianza guardada
            // evaluaba y guardaba el feed nuevo con las
            // revocaciones viejas —un kit revocado en el
            // servidor salía de confianza y el serial
            // avanzaba— y con delegaciones que el
            // servidor ya hubiera retirado (r61).
            var notaConfianza: String?
            var delegaciones: Data?
            var revocaciones: Data?
            // Antes de cada descarga (r109-08.14):
            // apagar el permiso en vuelo no bajaba el
            // siguiente documento. Fuera de los do/catch
            // de abajo, que lo leerían como fallo de red.
            try permisoSigue()
            do {
                delegaciones = try await descargarOpcional(
                    base.appendingPathComponent("delegations.toml"),
                    maximo: maxConfianza,
                    aPeticionDelJugador:
                        aPeticionDelJugador,
                    seguir: permisoSigue)
            } catch {
                // Cancelar no es «no se pudieron bajar»:
                // sin esto se pedían también las
                // revocaciones ya cancelado (r72).
                if Task.isCancelled { throw CancellationError() }
                notaConfianza = "No se pudieron bajar las delegaciones: \(texto(error))"
            }
            try permisoSigue()
            do {
                revocaciones = try await descargarOpcional(
                    base.appendingPathComponent("revocations.toml"),
                    maximo: maxConfianza,
                    aPeticionDelJugador:
                        aPeticionDelJugador,
                    seguir: permisoSigue)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let nota = "No se pudieron bajar las revocaciones: \(texto(error))"
                notaConfianza = notaConfianza.map { $0 + "; " + nota } ?? nota
            }
            if let notaConfianza {
                throw ErrorFeed.mensaje(
                    notaConfianza + ": no se ha aceptado "
                    + "esta búsqueda, para no verificar "
                    + "kits con la confianza vieja. Se "
                    + "queda la instantánea anterior.")
            }
            try permisoSigue()
            // El feed y su firma también se bajan ANTES de
            // tocar la confianza global: aplicarla antes de
            // descargar (como se hacía) dejaba las
            // delegaciones aún sin aceptar vigentes durante
            // toda la descarga, y una instalación en otro
            // hilo juzgaba su kit con ellas aunque luego
            // este feed se rechazara.
            let feed = try await descargarConReintentos(
                base.appendingPathComponent("feed.json"),
                maximo: maxFeed,
                aPeticionDelJugador: aPeticionDelJugador,
                seguir: permisoSigue)
            try permisoSigue()
            let firmaCruda = try await descargarConReintentos(
                base.appendingPathComponent("feed.json.sig"),
                maximo: maxFirma,
                aPeticionDelJugador: aPeticionDelJugador,
                seguir: permisoSigue)
            let firmaHex = try normalizarFirma(firmaCruda)
            guard let feedTexto = String(data: feed, encoding: .utf8) else {
                throw ErrorFeed.mensaje("El feed no es texto legible.")
            }
            try permisoSigue()
            // Verificar y guardar en la misma sección
            // (KitsPnk.cerrojoConfianza, también el de
            // Rust que excluye al packer), sin descargas
            // dentro: nadie juzga un kit con la confianza
            // a medias de esta búsqueda.
            return try { () throws -> Instantanea in
                KitsPnk.tomarCerrojoConfianza()
                defer { KitsPnk.soltarCerrojoConfianza() }
                // La confianza nueva NO se activa para
                // verificar (r108-08.11): se pasa como
                // candidata y Rust la juzga sin tocar
                // ACTIVE/MEMORIA. Antes se aplicaba y, si
                // el feed se rechazaba, «restaurar» la
                // anterior fallaba por anti-rollback si
                // el serial había subido, dejando la aún
                // sin aceptar vigente el resto del
                // proceso. Solo se activa y se guarda si
                // el feed pasa (firma y rollback).
                do {
                    // Siempre, también con 404 o fallo en
                    // los dos documentos: sin la guardada
                    // como candidata, el feed se verificaba
                    // con la confianza que hubiera en
                    // memoria (solo raíces al arrancar) y
                    // un kit revocado en disco salía de
                    // confianza en la instantánea devuelta
                    // y en la caché guardada.
                    // Un 404 («no hay») no borra lo guardado
                    // de antes: candidata nil en ese lado
                    // limpiaba las revocaciones vigentes y
                    // el feed se evaluaba sin ellas (un kit
                    // revocado salía de confianza en la
                    // lista).
                    // Y si el verificador rechaza los
                    // documentos candidatos, no se sigue ni
                    // se guardan ni se activan.
                    let guardada = try confianzaGuardada()
                    let delegacionesCandidatas =
                        delegaciones ?? guardada.0
                    let revocacionesCandidatas =
                        revocaciones ?? guardada.1
                    let resultado = try
                        verificarFeedConConfianzaCandidata(
                            feedTexto: feedTexto,
                            firmaHex: firmaHex,
                            instaladosJSON: instaladosJSON,
                            delegaciones:
                                delegacionesCandidatas,
                            revocaciones:
                                revocacionesCandidatas)
                    guard let evaluacion = resultado.json
                              .data(using: .utf8),
                          // Como en analizar (r85): este
                          // parseo del eval no llevaba la
                          // guarda de profundidad.
                          jsonAcotado(evaluacion),
                          let objeto = try? JSONSerialization
                              .jsonObject(with: evaluacion)
                              as? [String: Any]
                    else {
                        throw ErrorFeed.mensaje(
                            "Respuesta del verificador ilegible.")
                    }
                    // Exactos, como arriba: `ok: 1` no es
                    // el sí del verificador.
                    let verificada = KitsPnk.esBoolJSON(
                        objeto["signature_verified"], true)
                    let correcto = KitsPnk.esBoolJSON(
                        objeto["ok"], true)
                    guard verificada && correcto else {
                        // Saneado, no solo acotado
                        // (r112-08.15): el error del eval
                        // se pinta en Ajustes y se guarda
                        // como último error; un bidi o un
                        // salto lo disfrazaba, como ya se
                        // sanea el error de analizar.
                        // Con textoFicha, como el error
                        // de analizar (r114-08.11,
                        // gemelo de r113-08.11 en este
                        // camino): acotar a 512 y
                        // recortar después dejaba el
                        // motivo vacío con 512 espacios
                        // delante y salía el genérico.
                        let motivo = KitsPnk.textoFicha(
                            textoOpt(objeto["error"])
                                ?? "La firma del feed no se pudo verificar.",
                            maximo: 512)
                        throw ErrorFeed.mensaje(
                            motivo.isEmpty
                                ? "La firma del feed no se pudo verificar."
                                : motivo)
                    }
                    // trim() de Java, como el original: un
                    // generated_at con U+0001 delante vale
                    // allí y aquí la fecha no casaba; con
                    // NBSP, al revés.
                    // Sin que el blanco inicial se coma
                    // el acotado (r113-08.13): acotar a
                    // 8.192 y recortar después dejaba la
                    // fecha vacía con 8.192 espacios
                    // delante y el feed firmado se
                    // rechazaba como fecha no válida,
                    // aunque analizar sí la leía.
                    let generadoEl = campoMaquina(
                        textoOpt(objeto["generated_at"])
                            ?? "", maximo: 64)
                    // Parseado una vez (r153-08.1):
                    // serialDe parseaba el feed
                    // entero y analizar lo reparseaba
                    // al final de la sincronización.
                    let feedParseado = objetoFeedDe(feed)
                    let serial = serialDe(
                        objetoFeed: feedParseado.objeto)
                    if let rechazo = rechazoRollback(
                        serial: serial, generadoEl: generadoEl) {
                        throw ErrorFeed.mensaje(rechazo)
                    }
                    try permisoSigue()
                    // Espacio con el tamaño real
                    // (r118-08.16): lo bajado y
                    // su guardado atómico
                    // conviven un momento.
                    // El mayor, no la suma
                    // (r119-08.15): cada
                    // archivo se escribe
                    // atómico por turno y el
                    // pico es su temporal; la
                    // suma bloqueaba un feed
                    // que cabía de sobra.
                    // Crecimiento neto más el
                    // temporal (r121-08.20),
                    // gemelo de r119-08.15:
                    // cada escritura atómica
                    // deja el archivo nuevo
                    // ocupando, así que el
                    // pico es el crecimiento
                    // de las anteriores más
                    // el temporal de la que
                    // toca, no solo el mayor.
                    let escrituras: [(String, Int)] = [
                        ("revocations.toml",
                         revocaciones?.count ?? -1),
                        ("delegations.toml",
                         delegaciones?.count ?? -1),
                        // Suelos también
                        // (r122-08.20), gemelo de
                        // r121-08.20: su escritura
                        // atómica entre confianza
                        // y caché no contaba en
                        // el pico. 256 B acotan
                        // el JSON de dos seriales.
                        ("suelos-confianza.json",
                         256),
                        ("feed.json", feed.count),
                        ("feed.json.sig",
                         firmaHex.utf8.count),
                        ("feed.eval.json",
                         evaluacion.count),
                        // Preferencias también
                        // (r123-08.17), gemelo de
                        // r122-08.20: tras la caché
                        // se guardan serial, fecha,
                        // última búsqueda y error, y
                        // su plist se reescribe; con
                        // libre justo para el pico
                        // calculado ese suelo no se
                        // persistía en silencio.
                        ("preferencias-feed", 4096)]
                    var crecimiento = 0
                    var necesarioReal: Int64 = 0
                    for (nombre, nuevo)
                        in escrituras where nuevo >= 0 {
                        necesarioReal = max(
                            necesarioReal,
                            Int64(crecimiento + nuevo))
                        let viejo = (try? archivoCache(
                                nombre)
                            .resourceValues(forKeys: [
                                .fileSizeKey,
                                .isRegularFileKey,
                                .isSymbolicLinkKey]))
                            .flatMap {
                                $0.isRegularFile == true
                                    && $0.isSymbolicLink
                                        != true
                                    ? $0.fileSize : nil
                            } ?? 0
                        crecimiento += max(0, nuevo - viejo)
                    }
                    if let libre = espacioLibre(
                        en: carpetaCache()),
                       libre < necesarioReal {
                        throw ErrorFeed.mensaje(
                            "No hay espacio para "
                            + "buscar kits nuevos: "
                            + textoEspacioInsuficiente(
                                libre: libre,
                                necesario: necesarioReal)
                            + ". "
                            + "Libera espacio y "
                            + "vuelve a intentarlo.")
                    }
                    // El feed pasó: ahora sí se activa la
                    // candidata, que es el punto de
                    // aceptación. Si activar falla (lo ya
                    // aceptado en el proceso cambió entre
                    // medias), no se guarda nada y la
                    // confianza vigente sigue siendo la
                    // anterior, porque un set_trust
                    // rechazado no toca el store activo.
                    let aplicada = aplicarConfianza(
                        delegaciones: delegacionesCandidatas,
                        revocaciones: revocacionesCandidatas)
                    guard aplicada.esCorrecto else {
                        throw ErrorFeed.mensaje(
                            "El verificador de kits rechazó las "
                            + "delegaciones/revocaciones del feed: "
                            + (aplicada.errorTexto
                               ?? "no se ha aceptado esta búsqueda."))
                    }
                    if delegaciones != nil || revocaciones != nil {
                        // El feed ya pasó: quedan guardadas,
                        // porque instalar un kit de la
                        // instantánea en otra sesión necesita
                        // las mismas delegaciones/revocaciones,
                        // no solo las claves raíz (si no, un
                        // kit firmado por delegado saldría
                        // tier 2). Si no se pueden guardar, se
                        // dice y no se sigue: en otra sesión se
                        // aplicarían las revocaciones viejas y
                        // un kit revocado volvería a salir de
                        // confianza. La candidata ya está
                        // activa en memoria y el guardado
                        // puede dejar las revocaciones
                        // nuevas en disco (van primero):
                        // memoria y disco no divergen a
                        // favor del revocado.
                        try guardarConfianza(
                            delegaciones: delegaciones,
                            revocaciones: revocaciones)
                    }
                    // Suelo anti-rollback de delegaciones/
                    // revocaciones entre sesiones (r102-08.3):
                    // sin persistirlo, una caché sustituida
                    // por documentos firmados más viejos antes
                    // del primer juicio resucitaba una clave
                    // revocada, porque min_serial siempre
                    // valía 0. Solo tras aceptar el feed: si
                    // se rechazara, el suelo nuevo dejaría la
                    // confianza guardada (la vieja) por debajo
                    // del suelo y no se podría reaplicar.
                    // Sin suelos persistidos no se
                    // acepta (r244-08.3), como sin
                    // guardar la confianza: la
                    // candidata ya está activa y
                    // guardada, y la próxima
                    // reaplicación reintenta el
                    // suelo desde esos documentos.
                    guard persistirSerialesConfianza(
                        desde: aplicada) else {
                        throw ErrorFeed.mensaje(
                            "No se pudieron guardar los "
                            + "suelos de confianza del "
                            + "feed: no se ha aceptado "
                            + "esta búsqueda, para no "
                            + "reaplicar delegaciones/"
                            + "revocaciones viejas en la "
                            + "próxima sesión.")
                    }
                    // r268 (05-1): el suelo de serial y
                    // fecha va antes de la cache, como
                    // las revocaciones antes que las
                    // delegaciones: morir tras guardar
                    // el trio y antes de las preferencias
                    // dejaba la instantanea nueva con el
                    // suelo viejo, y la siguiente
                    // busqueda aceptaba un feed anterior
                    // a ella (rollback). Si la cache
                    // falla sin corte, el suelo anterior
                    // vuelve y la instantanea anterior
                    // sigue usable, como dice el aviso;
                    // con corte, el suelo nuevo rechaza
                    // lo anterior y buscar el mismo
                    // feed (serial igual) lo repone.
                    let serialAnterior = preferencias
                        .object(forKey: Clave.ultimoSerial)
                    let fechaAnterior = preferencias
                        .object(forKey: Clave.ultimaFecha)
                    if let guardado = serialGuardado() {
                        preferencias.set(
                            max(guardado, serial),
                            forKey: Clave.ultimoSerial)
                    }
                    preferencias.set(generadoEl,
                                     forKey: Clave.ultimaFecha)
                    do {
                        try guardarCache(feed: feed,
                                         firmaHex: firmaHex,
                                         evaluacion: evaluacion)
                    } catch {
                        if let serialAnterior {
                            preferencias.set(
                                serialAnterior,
                                forKey: Clave.ultimoSerial)
                        } else {
                            preferencias.removeObject(
                                forKey: Clave.ultimoSerial)
                        }
                        if let fechaAnterior {
                            preferencias.set(
                                fechaAnterior,
                                forKey: Clave.ultimaFecha)
                        } else {
                            preferencias.removeObject(
                                forKey: Clave.ultimaFecha)
                        }
                        // Con qué falló (r111-08.18): el
                        // error Cocoa crudo salía como
                        // «iOS lo rechazó» sin decir que
                        // la búsqueda no se guardó, como
                        // ya decía guardarConfianza.
                        throw ErrorFeed.mensaje(
                            "No se pudo guardar la "
                            + "búsqueda de kits: "
                            + texto(error)
                            + ". Se queda la instantánea "
                            + "anterior.")
                    }
                    preferencias.set(
                        Date().timeIntervalSince1970 * 1000,
                        forKey: Clave.ultimaBusqueda)
                    preferencias.set("", forKey: Clave.ultimoError)
                    return analizar(
                        feed: feed, evaluacion: evaluacion,
                        serial: serial,
                        objetoEvaluacion: objeto,
                        objetoFeed: .some(
                            feedParseado.objeto),
                        feedAcotado: feedParseado.acotado)
                } catch {
                    // Feed rechazado o búsqueda cortada
                    // antes de activar: no hay nada que
                    // restaurar, la candidata nunca fue
                    // vigente (r108-08.11).
                    throw error
                }
            }()
        } catch {
            // Cancelada (botón «Cancelar búsqueda» r106 o
            // expiración BGTask): no es un error del feed
            // ni queda como último error guardado.
            let cancelada = Task.isCancelled
                || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            let mensaje = cancelada
                ? "Búsqueda cancelada: se queda la "
                    + "instantánea anterior."
                : texto(error)
            if !cancelada {
                preferencias.set(mensaje,
                                 forKey: Clave.ultimoError)
                // El intento también cuenta para el
                // «una vez al día» (r109-08.15): sin
                // esto, con el servidor caído cada
                // apertura reintentaba la búsqueda
                // entera. «Buscar ahora» no pasa por
                // esa puerta y sigue pudiendo.
                // Salvo apagar el permiso a mitad
                // (r110-08.14): encenderlo otra vez el
                // mismo día no debe esperar 24 h por
                // una búsqueda que el jugador cortó.
                if !permisoApagado {
                    preferencias.set(
                        Date().timeIntervalSince1970 * 1000,
                        forKey: Clave.ultimaBusqueda)
                }
            }
            if let guardada =
                await instantaneaGuardadaEnFondo() {
                return Instantanea(firmaVerificada: guardada.firmaVerificada,
                                   canal: guardada.canal,
                                   generadoEl: guardada.generadoEl,
                                   serial: guardada.serial,
                                   entradas: guardada.entradas, error: mensaje)
            }
            return Instantanea(firmaVerificada: false, canal: "",
                               generadoEl: "", serial: 0, entradas: [],
                               error: mensaje)
        }
    }

    /// La comprobación diaria al abrir: solo con permiso, una vez al
    /// día y en red sin coste ni datos reducidos (salvo datos
    /// móviles permitidos). No descarga
    /// kits, solo el feed; los kits se bajan al construir o a petición.
    /// true si no tocaba o si la búsqueda terminó sin error.
    @discardableResult
    static func comprobarSiToca(instaladosJSON: String = "[]") async -> Bool {
        guard permitido, modo != "build" else { return true }
        if let ultima = ultimaBusqueda,
           Date().timeIntervalSince(ultima) < 24 * 3600 { return true }
        guard await puedeDescargarSinPedir() else { return true }
        // Expirado el BGTask mientras el monitor de red
        // respondía (hasta 5 s, no cancelable): no se
        // empieza la sincronización ya cancelada (r72).
        guard !Task.isCancelled else { return false }
        let instantanea = await sincronizar(instaladosJSON: instaladosJSON)
        // Ya buscaba otro (r111-08.19): no es un fallo
        // de esta comprobación y el BGTask no debe
        // cerrarse como fallido por ello.
        // Apagar el permiso a mitad tampoco es un
        // fallo de esta comprobación (r114-08.19,
        // gemelo de r111-08.19): el BGTask se cerraba
        // como fallido por una decisión del jugador.
        return instantanea.error == nil
            || instantanea.error
                == "Ya hay una búsqueda de kits en curso."
            || instantanea.error
                == "La búsqueda de kits nuevos se apagó "
                    + "mientras buscaba: no se ha "
                    + "guardado nada."
    }

    // MARK: BGTask (comprobación diaria en segundo plano)

    /// El mismo identificador que declara Info.plist en
    /// `BGTaskSchedulerPermittedIdentifiers`.
    static let identificadorTareaFondo = "dev.peanuts.ios.kits-feed"

    /// Se llama una vez al arrancar la app, antes de que termine de
    /// lanzarse. Registrar no descarga nada: el handler solo actúa
    /// con el sí del jugador (`comprobarSiToca` lo comprueba).
    private static var tareaFondoRegistrada = false
    private static var tareaFondoIntentada = false

    @discardableResult
    static func registrarTareaFondo() -> Bool {
        // Una vez por proceso (r218-08.1): el init de la
        // App puede repetirse al recrearse la escena y
        // registrar el mismo identificador otra vez, ya
        // lanzada la app, no es el registro que BGTask
        // espera (antes de terminar de arrancar).
        // r241 (05-1): r240 reintentaba si register
        // devolvía false, pero ese false solo significa
        // que el identificador no está en el Info.plist
        // del contenedor anfitrión (p. ej. LiveContainer):
        // reintentar no lo arregla y, si el segundo init
        // llega ya lanzada la app, registrar fuera de la
        // ventana de arranque lanza
        // NSInternalInconsistencyException y mata la app
        // justo en el caso que se quería cubrir. Un solo
        // intento por proceso y el resultado guardado:
        // quien llama sabe si quedó registrada y ninguna
        // llamada posterior vuelve a registrar.
        guard !tareaFondoIntentada else {
            return tareaFondoRegistrada
        }
        tareaFondoIntentada = true
        let registrada = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identificadorTareaFondo,
            using: nil) { tarea in
            guard let refresco = tarea as? BGAppRefreshTask else {
                tarea.setTaskCompleted(success: false)
                return
            }
            // La siguiente ya queda pedida aunque esta falle.
            programarTareaFondo()
            let trabajo = Task {
                let correcto = await comprobarSiToca()
                refresco.setTaskCompleted(success: correcto)
            }
            refresco.expirationHandler = { trabajo.cancel() }
        }
        tareaFondoRegistrada = registrada
        return registrada
    }

    /// Pide la próxima comprobación (~24 h desde la última búsqueda,
    /// o desde ahora si nunca hubo). Sin permiso, o en modo «solo al
    /// construir», no se pide nada y se cancela lo pendiente. iOS
    /// decide si/cuándo corre; en LiveContainer puede no correr.
    static func programarTareaFondo() {
        guard permitido, modo != "build" else {
            BGTaskScheduler.shared.cancel(
                taskRequestWithIdentifier: identificadorTareaFondo)
            return
        }
        let peticion = BGAppRefreshTaskRequest(
            identifier: identificadorTareaFondo)
        // Sin búsqueda aún, el «desde» queda anclado en la
        // primera petición (r218-08.2): con Date() en cada
        // llamada, pasar a segundo plano a diario aplazaba
        // el BGTask 24 h cada vez y nunca corría mientras
        // la comprobación de arranque no pudiera buscar
        // (sin red, ultimaBusqueda seguía sin ponerse).
        let desde: Date
        if let ultima = ultimaBusqueda {
            desde = ultima
        } else if let numero = preferencias.object(
                      forKey: Clave.fondoDesde) as? NSNumber,
                  numero.doubleValue.isFinite,
                  numero.doubleValue > 0,
                  Date(timeIntervalSince1970:
                       numero.doubleValue / 1000)
                      <= Date().addingTimeInterval(3600) {
            desde = Date(timeIntervalSince1970:
                         numero.doubleValue / 1000)
        } else {
            desde = Date()
            preferencias.set(
                desde.timeIntervalSince1970 * 1000,
                forKey: Clave.fondoDesde)
        }
        // r235 (05-2): sin suelo de «ahora + 1 h»: vencido
        // ya el plazo, cada paso a segundo plano reenviaba
        // la petición una hora más tarde y, abriendo la app
        // a ratos cortos, la comprobación de fondo no
        // llegaba nunca. Vencida, cuanto antes; si no,
        // a las 24 h de la última/ancla, como decía.
        peticion.earliestBeginDate =
            desde.addingTimeInterval(24 * 3600)
        // r276 (08-1): sin exigir red, iOS podia despertar
        // la app a diario sin conexion (o con red cara) solo
        // para que puedeDescargarSinPedir dijera que no y se
        // reprogramara ya vencida. La comprobacion baja el
        // feed: que el sistema la guarde para cuando haya
        // red, como el JobScheduler con Wi-Fi del original.
        peticion.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(peticion)
    }

    /// ¿Puede bajar lo automático sin pedir? Con datos móviles
    /// permitidos, sí; si no, solo un camino no caro ni con
    /// datos reducidos (r108-08.18): un punto de acceso
    /// personal es Wi-Fi pero isExpensive y queda fuera, que
    /// es lo que la nota de Ajustes ahora dice en vez de
    /// prometer «solo Wi-Fi».
    static func puedeDescargarSinPedir() async -> Bool {
        // Con datos móviles también hace falta un
        // camino (r112-08.16): sin red devolvía true,
        // la sincronización fallaba y el intento
        // contaba para el «una vez al día», bloqueando
        // la comprobación cuando volviera la red.
        let respuesta = RespuestaRed()
        // Cancelar reanuda también: al expirar el BGTask
        // el plazo de abajo no corre si el sistema
        // suspende la app (el reloj de Dispatch se para
        // dormido) y la continuación quedaba sin
        // reanudar hasta volver a primer plano, con el
        // trabajo de fondo sin cerrar.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuacion in
                respuesta.guardar(continuacion)
                respuesta.monitor.pathUpdateHandler = { camino in
                    respuesta.responder(
                        camino.status == .satisfied
                            && (datosMoviles
                                || !camino.isExpensive
                            // Datos reducidos de iOS
                            // (r105): lo automático no
                            // baja kits de hasta 64 MiB
                            // con el modo puesto.
                            && !camino.isConstrained))
                }
                respuesta.monitor.start(
                    queue: DispatchQueue(label: "pnk_feed.red"))
                // Sin plazo, un monitor que nunca avisa
                // (permiso de red local denegado,
                // LiveContainer) dejaba la comprobación
                // diaria colgada para siempre. Pasado el
                // plazo, no se baja sin pedir, que es el
                // lado seguro.
                DispatchQueue.global().asyncAfter(
                    deadline: .now() + 5) {
                    respuesta.responder(false)
                }
            }
        } onCancel: {
            respuesta.responder(false)
        }
    }

    // MARK: Descargar un kit (sin instalarlo)

    /// Baja el `.pnk` de una entrada a la carpeta de preparación y
    /// comprueba su SHA-256. No lo instala: eso es
    /// `descargarYVerificarKit` + `instalarKitPreparado`, tras el sí
    /// del jugador. Sin permiso del feed solo baja si el jugador lo
    /// pide ahora.
    static func descargarKit(_ entrada: Entrada,
                             aPeticionDelJugador: Bool = false) async throws -> URL {
        guard permitido || aPeticionDelJugador else {
            throw ErrorFeed.mensaje("La búsqueda de kits nuevos está apagada.")
        }
        guard entrada.usable else {
            throw ErrorFeed.mensaje("Esta versión necesita una app más nueva.")
        }
        // La acción también aquí, no solo en el botón
        // (r108-08.13): una acción futura desconocida se
        // ofrecía y se bajaba como install en vez de
        // fallar cerrada. up_to_date sí baja: si el kit
        // ya está registrado lo apaga la fila, y con la
        // instantánea vieja puede no estarlo. Igual el
        // downgrade_blocked sin kit registrado
        // (r113-07.5): la fila solo lo ofrece entonces.
        guard ["install", "update", "up_to_date",
               "downgrade_blocked"]
            .contains(entrada.accion) else {
            throw ErrorFeed.mensaje(
                "El feed no pide descargar este kit "
                + "(acción «\(textoSeguroAcotado(entrada.accion, maximo: 64))»): "
                + "no se descarga.")
        }
        // Declarado mayor que el tope (r107-08.17): no
        // bajar 64 MiB para morir por tamaño que no casa.
        guard entrada.tamano <= Int64(maxKit) else {
            throw ErrorFeed.mensaje(
                "Este kit pesa más de 64 MB, el máximo "
                + "de un kit: no se descarga.")
        }
        let url = try urlHTTPS(entrada.urlDescarga)
        guard esHex64(entrada.sha256) else {
            throw ErrorFeed.mensaje("El feed no da la huella de este kit.")
        }
        podarPreparacionVieja()
        // Como enlace, la descarga (hasta 64 MiB) se
        // escribía en la carpeta apuntada.
        guard !enlaceEnRuta(carpetaPreparacion()) else {
            throw ErrorFeed.mensaje(
                "La carpeta de preparación de kits es un "
                + "enlace simbólico: no se descarga ahí.")
        }
        // Como archivo, con su nombre (r116-08.13),
        // como kits/kits-feed de r115-08.13: moría
        // con «hay una carpeta o un enlace donde va
        // la preparación», sin decir qué quitar.
        if let mensaje = archivoDondeVaCarpeta(
            carpetaPreparacion(),
            nombre: "preparacion-kits") {
            throw ErrorFeed.mensaje(mensaje)
        }
        let destino = carpetaPreparacion()
            .appendingPathComponent(nombreArchivo(entrada))
        podarPreparacionCaducada(salvo: destino)
        // Destino ocupado por una carpeta/enlace, o la
        // carpeta de preparación es un archivo
        // (r108-08.17): antes se bajaba el kit entero
        // tres veces para morir en la escritura con el
        // mismo error Cocoa reintentable. Como el
        // sitioPnk al instalar: archivo regular o nada.
        guard !destinoPreparacionBloqueado(destino) else {
            throw ErrorFeed.mensaje(
                "Hay una carpeta o un enlace donde va la "
                + "preparación de este kit; quítalo y "
                + "vuelve a intentarlo.")
        }
        cerrojoSincronizar.lock()
        // Ni mientras se instala el mismo kit: la
        // instalación borra el .pnk preparado al
        // terminar y esta descarga devolvía su ruta
        // ya sin archivo (o lo reescribía a mitad).
        guard !kitsDescargando.contains(
                "instalar:" + minusculasASCII(entrada.titleID)),
              kitsDescargando.insert(destino.path).inserted else {
            cerrojoSincronizar.unlock()
            throw ErrorFeed.mensaje(
                "Ese kit ya se está descargando.")
        }
        cerrojoSincronizar.unlock()
        defer {
            cerrojoSincronizar.lock()
            kitsDescargando.remove(destino.path)
            cerrojoSincronizar.unlock()
        }
        if let datos = destino.datosSiNoPasaDe(maxKit),
           // El tamaño declarado también en el acierto
           // (r108-08.16): bajarlo exigía tamaño exacto
           // y en caché se aceptaba el mismo kit con un
           // size firmado que no casa con su huella.
           entrada.tamano <= 0
               || Int64(datos.count) == entrada.tamano,
           sha256Hex(datos) == minusculasASCII(entrada.sha256) {
            // Permiso y cancelación otra vez tras el
            // hash (r110-08.15): apagar el permiso
            // durante el acierto entregaba igual el
            // kit a verificar.
            try Task.checkCancellation()
            guard permitido || aPeticionDelJugador else {
                throw ErrorFeed.mensaje(
                    "La búsqueda de kits nuevos se apagó "
                    + "mientras descargaba: no se ha guardado.")
            }
            // Recién pedido otra vez: su fecha manda en la
            // poda de caducados, y un acierto de caché de
            // hace 8 días se podaba al descargar otro kit
            // mientras este esperaba el sí del jugador.
            if !PartidasJuegoView.esEnlace(destino) {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: destino.path)
            }
            return destino
        }
        var ultimoError: Error?
        // El tamaño declarado manda como tope si es válido.
        let maximoKit = entrada.tamano >= 1
            && entrada.tamano <= Int64(maxKit)
            ? Int(entrada.tamano) : maxKit
        // Espacio antes de bajar (r104): la escritura
        // atómica duplica el kit un momento; sin sitio
        // salía un error genérico a mitad de descarga.
        // Sin tamaño declarado no se exige el
        // máximo (r117-08.20): un kit de 1 MiB
        // sin size se bloqueaba pidiendo
        // 128 MiB libres; el espacio real se
        // juzga con los bytes ya bajados, antes
        // de escribir, abajo.
        // Solo el temporal atómico
        // (r119-08.14): el kit viejo ya
        // ocupa su sitio en disco y
        // exigir el doble bloqueaba con
        // sitio de sobra para el nuevo.
        if entrada.tamano >= 1,
           let libre = espacioLibre(en: carpetaPreparacion()),
           libre < Int64(maximoKit) {
            throw ErrorFeed.mensaje(
                "No hay espacio para descargar este kit: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: Int64(maximoKit)) + ". "
                + "Libera espacio y vuelve a intentarlo.")
        }
        for intento in 0...2 {
            do {
                guard permitido || aPeticionDelJugador else {
                    throw ErrorFeed.mensaje(
                        "La búsqueda de kits nuevos se apagó "
                        + "mientras descargaba: no se ha guardado.")
                }
                let datos = try await descargar(
                    url, maximo: maximoKit,
                    aPeticionDelJugador:
                        aPeticionDelJugador)
                // Guard y mensaje separados
                // (r115-08.20): tamaño que no casa y
                // permiso apagado compartían aviso y
                // se corregía lo que no era, como en
                // el mensaje de base de r114-08.18.
                guard entrada.tamano <= 0
                        || Int64(datos.count)
                            == entrada.tamano else {
                    throw ErrorFeed.mensaje(
                        "El kit descargado no coincide con "
                        + "su tamaño: se ha descartado.")
                }
                guard permitido || aPeticionDelJugador
                else {
                    throw ErrorFeed.mensaje(
                        "La búsqueda de kits nuevos se "
                        + "apagó mientras descargaba: no "
                        + "se ha guardado.")
                }
                guard sha256Hex(datos) == minusculasASCII(entrada.sha256) else {
                    throw ErrorFeed.mensaje(
                        "El kit descargado no coincide con su huella; se ha descartado.")
                }
                try Task.checkCancellation()
                // Espacio con el tamaño real
                // (r117-08.20): la escritura atómica
                // duplica el kit un momento.
                if let libre = espacioLibre(
                    en: carpetaPreparacion()),
                   libre < Int64(datos.count) {
                    throw ErrorFeed.mensaje(
                        "No hay espacio para descargar "
                        + "este kit: "
                        + textoEspacioInsuficiente(
                            libre: libre,
                            necesario: Int64(datos.count))
                        + ". "
                        + "Libera espacio y vuelve a "
                        + "intentarlo.")
                }
                try FileManager.default.createDirectory(
                    at: destino.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try datos.write(to: destino, options: .atomic)
                return destino
            } catch {
                // Cancelado no reintenta: cada reintento
                // creaba otra descarga de hasta 64 MiB
                // que solo se cancelaba al arrancar (r72).
                // Huella/tamaño que no casa o salida de
                // HTTPS tampoco, como fetchTo del
                // original (para en SHA-256/HTTPS): el
                // servidor da otro contenido que el del
                // feed firmado y redescargar hasta
                // 64 MiB dos veces más no lo arregla. Un
                // fallo de red o de la escritura final
                // sí reintenta, también como allí.
                let textoError = texto(error)
                if Task.isCancelled
                    // El destino se bloqueó a mitad
                    // (r108-08.17): redescargar no lo
                    // desbloquea.
                    || destinoPreparacionBloqueado(destino)
                    || !esReintentable(error)
                    || textoError.contains(
                        "no coincide con su huella")
                    || textoError.contains(
                        "no coincide con su tamaño")
                    || textoError.contains("se apagó")
                    || textoError.contains("salió de HTTPS") {
                    throw error
                }
                ultimoError = error
                if intento < 2 {
                    // r276 (08-2): sin tolerancia el
                    // reintento despertaba exacto; es una
                    // espera minima (Retry-After incluido),
                    // 250 ms de margen coalesce sin
                    // adelantarlo nunca.
                    try await Task.sleep(
                        for: .seconds(
                            esperaReintento(error,
                                            intento: intento)),
                        tolerance: .milliseconds(250))
                }
            }
        }
        throw ultimoError ?? ErrorFeed.mensaje("No se pudo descargar el kit.")
    }

    // Huella/title ID en minúsculas ASCII
    // (r152-08.4): lowercased() copiaba la
    // huella (64) y el title ID en cada
    // clave/nombre/comparación, también por
    // fila y render vía nombreArchivo; ya
    // vienen en minúsculas del decode y
    // minusculasASCII devuelve el mismo
    // texto. Un carácter no ASCII que
    // lowercased() bajara a letra (K→k) no
    // es hex ni «fixes», así que ningún
    // veredicto cambia.
    static func nombreArchivo(_ entrada: Entrada) -> String {
        let id = esFixes(entrada.titleID)
            ? "fixes" : mayusculasASCII(entrada.titleID)
        return "\(id)-\(minusculasASCII(entrada.sha256).prefix(12)).pnk"
    }

    /// ¿El sitio de preparación no puede recibir el
    /// kit (r108-08.17)? La carpeta padre existe y no
    /// es carpeta, o el destino existe y no es un
    /// archivo regular sin enlace, como el sitioPnk
    /// al instalar.
    private static func destinoPreparacionBloqueado(
        _ destino: URL) -> Bool {
        let fm = FileManager.default
        let padre = destino.deletingLastPathComponent()
        if fm.fileExists(atPath: padre.path) {
            let valores = try? padre.resourceValues(
                forKeys: [.isDirectoryKey,
                          .isSymbolicLinkKey])
            if valores?.isSymbolicLink == true
                || valores?.isDirectory != true {
                return true
            }
        }
        // Enlace roto también: fileExists lo sigue y
        // dice que no hay nada.
        if PartidasJuegoView.esEnlace(destino) {
            return true
        }
        guard fm.fileExists(atPath: destino.path)
        else { return false }
        let valores = try? destino.resourceValues(
            forKeys: [.isRegularFileKey,
                      .isSymbolicLinkKey])
        return valores?.isSymbolicLink == true
            || valores?.isRegularFile != true
    }

    // MARK: Descargar e instalar un kit del feed (botón, con permiso)

    /// Un kit ya bajado y verificado, a la espera de instalarse (o del
    /// sí del jugador si salió tier 2). Nada de esto corre solo: lo
    /// pide el botón «Descargar e instalar» tras su diálogo de
    /// permiso, como el Get/Update de la fila del original
    /// (`KitRow.start` → `KitWork.bring`).
    struct KitPreparado: Identifiable, Sendable {
        let entrada: Entrada
        /// El `.pnk` en la carpeta de preparación, huella ya casada.
        let archivo: URL
        /// Nivel que el verificador dio al archivo bajado (manda este,
        /// no el que el feed declaraba).
        let nivelConfianza: Int
        let versionKit: String
        /// Generación de este preparado (r230-08.3):
        /// el archivo es de nombre determinista y un
        /// descarte tardío de este preparado no debe
        /// borrar el archivo de uno nuevo del mismo
        /// kit ya a la espera del sí.
        let generacion: Int
        var id: String { entrada.titleID }
    }

    /// Baja el kit de una entrada y lo verifica, sin instalarlo:
    /// feed con firma Ed25519 verificada (la instantánea de la que
    /// salió la entrada), HTTPS y SHA-256 en `descargarKit`, y el
    /// verificador Rust sobre el archivo (es de este juego, qué
    /// nivel tiene, qué le falta a esta app). Un kit que no pasa se
    /// descarta de la preparación y se dice por qué.
    /// `aPeticionDelJugador` es el sí del diálogo del botón: sin él y
    /// sin permiso del feed no se toca la red.
    static func descargarYVerificarKit(
        _ entrada: Entrada,
        firmaFeedVerificada: Bool,
        aPeticionDelJugador: Bool = false
    ) async throws -> KitPreparado {
        guard firmaFeedVerificada else {
            throw ErrorFeed.mensaje(
                "La firma del feed no está verificada: no se descarga ningún kit de él.")
        }
        // El mismo kit no se descarga/verifica dos veces a
        // la vez: descargarKit solo guardaba la descarga,
        // y el rechazo de una verificación borraba el
        // archivo que la otra ya tenía preparado esperando
        // el sí del jugador.
        let claveVerificacion = "verificar:\(entrada.titleID):"
            + minusculasASCII(entrada.sha256)
        cerrojoSincronizar.lock()
        // Ni mientras se instala: el rechazo de esta
        // verificación borraba el .pnk que la
        // instalación estaba desempaquetando, y un
        // preparado nuevo quedaba sin archivo cuando
        // la instalación borraba el suyo al terminar
        // (mismo nombre determinista).
        guard !kitsDescargando.contains(
                "instalar:" + minusculasASCII(entrada.titleID)),
              kitsDescargando.insert(claveVerificacion).inserted
        else {
            cerrojoSincronizar.unlock()
            throw ErrorFeed.mensaje(
                "Ese kit ya se está descargando o verificando.")
        }
        cerrojoSincronizar.unlock()
        defer {
            cerrojoSincronizar.lock()
            kitsDescargando.remove(claveVerificacion)
            cerrojoSincronizar.unlock()
        }
        let archivo = try await descargarKit(
            entrada, aPeticionDelJugador: aPeticionDelJugador)
        func rechazar(_ motivo: String) -> ErrorFeed {
            // Como el staged del original: lo que no pasa, fuera.
            // Solo archivo: una carpeta con ese nombre
            // plantada se borraba recursiva (r56).
            _ = borrarSoloArchivo(archivo)
            return ErrorFeed.mensaje(motivo)
        }
        // Sin la confianza guardada aplicada de verdad no
        // se verifica: con solo las claves raíz del
        // arranque, un kit revocado salía tier 0 y se
        // instalaba sin el sí del jugador. Aplicar y
        // verificar en la misma sección
        // (KitsPnk.cerrojoConfianza):
        // una sincronización concurrente no puede colar
        // sus delegaciones aún sin aceptar entre medias.
        let ficha: KitsPnk.Verificacion
        do {
            ficha = try { () throws -> KitsPnk.Verificacion in
                KitsPnk.tomarCerrojoConfianza()
                defer { KitsPnk.soltarCerrojoConfianza() }
                let aplicada = try aplicarConfianzaGuardada()
                guard aplicada.esCorrecto else {
                    throw ErrorFeed.mensaje(aplicada.errorTexto
                        ?? "No se pudo aplicar la confianza guardada del feed.")
                }
                return KitsPnk.verificarDetallado(
                    ruta: archivo.path)
            }()
        } catch {
            // Fallo de confianza/no enlazado, no del
            // kit (r115-08.15): rechazar() borraba el
            // .pnk preparado y el siguiente intento
            // lo bajaba entero otra vez, aunque al
            // instalar ese mismo fallo lo conserva.
            // Queda en preparación y el reintento es
            // acierto de caché.
            throw ErrorFeed.mensaje(texto(error))
        }
        guard ficha.correcto else {
            throw rechazar(ficha.error
                ?? "El verificador de kits rechazó este kit.")
        }
        // Un nivel fuera de 0…2 (negativo incluido) no
        // es «firmado»: instalarlo sin el sí del jugador
        // era lo que hacía el «< 2» de instalar.
        guard (0...2).contains(ficha.nivelConfianza) else {
            throw rechazar("El verificador dio un nivel de "
                + "confianza imposible para este kit: no se "
                + "instala.")
        }
        let esDeFixes = esFixes(entrada.titleID)
        let esDeEsteJuego = esDeFixes
            ? esFixes(ficha.titleID)
            // ASCII: la entrada ya es hex16 validada, pero
            // una ficha con ligadura («0100…\u{FB00}») subía a
            // «…FF» con uppercased() y el kit de otro
            // juego pasaba como de este (r54).
            : mayusculasASCII(ficha.titleID)
                == mayusculasASCII(entrada.titleID)
        guard esDeEsteJuego else {
            throw rechazar("Este kit no es el de \(entrada.nombre): "
                + "declara ser de \(ficha.titleID.isEmpty ? "otro juego" : ficha.titleID).")
        }
        guard ficha.faltan.isEmpty else {
            // Lista acotada en el aviso (r113-08.20):
            // 64 elementos de 256 salían enteros en
            // la alerta, unos 16.000 caracteres.
            throw rechazar("Este kit pide algo que esta app no tiene: "
                + textoAcotado(
                    KitsPnk.textoFaltan(ficha.faltan), // r247-08.1
                    maximo: 512)
                + ". Espera a una app más nueva.")
        }
        // Recortada una vez (r178-08.7): se
        // recortaba para mirar si quedaba
        // vacía y otra vez para guardarla.
        let versionFicha = ficha.version
            .trimmingCharacters(
                in: blancosFeed)  // r195-08.5
        cerrojoSincronizar.lock()
        siguienteGeneracionPreparado += 1
        let generacion = siguienteGeneracionPreparado
        generacionesPreparado[archivo.path] = generacion
        cerrojoSincronizar.unlock()
        return KitPreparado(entrada: entrada, archivo: archivo,
                            nivelConfianza: ficha.nivelConfianza,
                            // Solo espacios = sin versión
                            // (r109-07.3), como la del feed.
                            versionKit: versionFicha.isEmpty
                                ? entrada.version
                                : versionFicha,
                            generacion: generacion)
    }

    /// r240 (r238-05-4): la pareja ya instalada si es este
    /// mismo kit —el `.installed.json` de la expansión
    /// declara su huella y el `.pnk` de kits/ la casa—.
    /// Nil si no hay pareja o no es este kit: repetir la
    /// instalación tras el éxito (el preparado ya se
    /// borró) responde lo mismo que la primera sin tocar
    /// disco, y cualquier otra ausencia sigue muriendo en
    /// el aviso de «ya no se pudo leer».
    /// r241 (05-2): el nivel no sale solo del meta: entre
    /// la primera instalación y la repetición una
    /// sincronización pudo revocar la delegación, y el
    /// contrato de instalarKitPreparado es devolver el
    /// nivel juzgado al instalar (r110-08.16), como
    /// pack_ios reverifica y se queda con el peor de
    /// meta y ficha. Se reverifica el `.pnk` instalado
    /// bajo el cerrojo de confianza, con la guardada
    /// aplicada; si ya no pasa, o cae a sin firmar sin
    /// el sí, se dice en vez de responder «oficial».
    private static func yaInstalado(
        _ preparado: KitPreparado,
        permitirSinFirmar: Bool
    ) throws -> (archivo: URL, nivelConfianza: Int,
          versionKit: String)? {
        guard !enlaceEnRuta(carpetaKits()),
              !enlaceEnRuta(carpetaKitsInstalados())
        else { return nil }
        let id = esFixes(preparado.entrada.titleID)
            ? "fixes"
            : mayusculasASCII(preparado.entrada.titleID)
        let destino = carpetaKitsInstalados()
            .appendingPathComponent(id, isDirectory: true)
        guard !PartidasJuegoView.esEnlace(destino),
              let datosMeta = destino
                .appendingPathComponent(".installed.json")
                .datosSiNoPasaDe(65_536),
              let objeto = try? JSONSerialization
                .jsonObject(with: datosMeta)
                as? [String: Any],
              let declarada = objeto["sha256"] as? String,
              minusculasASCII(declarada)
                == minusculasASCII(preparado.entrada.sha256),
              let nivel = enteroOptLong(objeto["tier_level"]),
              (0...2).contains(nivel)
        else { return nil }
        let archivoFinal = carpetaKits()
            .appendingPathComponent(
                nombreArchivo(preparado.entrada))
        guard let datos = archivoFinal
                .datosSiNoPasaDe(maxKit),
              sha256Hex(datos)
                == minusculasASCII(preparado.entrada.sha256)
        else { return nil }
        // Reverificación de ahora (r241, 05-2), en la
        // misma sección que al instalar: aplicar la
        // confianza guardada y verificar el .pnk que
        // quedó en kits/, sin tocar disco.
        let ficha: KitsPnk.Verificacion
        do {
            ficha = try { () throws -> KitsPnk.Verificacion in
                KitsPnk.tomarCerrojoConfianza()
                defer { KitsPnk.soltarCerrojoConfianza() }
                let aplicada = try aplicarConfianzaGuardada()
                guard aplicada.esCorrecto else {
                    throw ErrorFeed.mensaje(aplicada.errorTexto
                        ?? "No se pudo aplicar la confianza guardada del feed.")
                }
                return KitsPnk.verificarDetallado(
                    ruta: archivoFinal.path)
            }()
        } catch {
            throw ErrorFeed.mensaje(texto(error))
        }
        let esDeEsteJuego = esFixes(preparado.entrada.titleID)
            ? esFixes(ficha.titleID)
            : mayusculasASCII(ficha.titleID)
                == mayusculasASCII(preparado.entrada.titleID)
        guard ficha.correcto, esDeEsteJuego else {
            throw ErrorFeed.mensaje(
                ficha.error
                    ?? "El verificador ya no da este kit "
                    + "por bueno: no se ha instalado.")
        }
        guard (0...2).contains(ficha.nivelConfianza) else {
            throw ErrorFeed.mensaje(
                "El verificador dio un nivel de "
                + "confianza imposible para este kit: "
                + "no se instala.")
        }
        guard ficha.faltan.isEmpty else {
            throw ErrorFeed.mensaje(
                "Este kit pide algo que esta app no tiene: "
                + textoAcotado(
                    KitsPnk.textoFaltan(ficha.faltan), // r247-08.1
                    maximo: 512)
                + ". Espera a una app más nueva.")
        }
        // El peor de meta y ficha, como pack_ios.
        let nivelAhora = max(Int(nivel),
                             ficha.nivelConfianza)
        guard nivelAhora < 2 || permitirSinFirmar else {
            throw ErrorFeed.mensaje(
                "Este kit no está firmado: hace falta tu sí para instalarlo.")
        }
        // Solo espacios no es versión (r257-08.5):
        // tapaba la del preparado y el aviso salía
        // «versión    (oficial)».
        let versionMeta = (objeto["version"] as? String)
            .map {
                textoAcotado($0, maximo: 128)
                    .trimmingCharacters(in: blancosFeed)
            } ?? ""
        let versionFicha = ficha.version
            .trimmingCharacters(in: blancosFeed)
        return (archivo: archivoFinal,
                nivelConfianza: nivelAhora,
                versionKit: !versionFicha.isEmpty
                    ? versionFicha
                    : versionMeta.isEmpty
                    ? preparado.versionKit : versionMeta)
    }

    /// Instala un kit preparado: el verificador lo desempaqueta (con
    /// su `profile.bin`) en `kits-instalados/<titleID>` —primero a un
    /// temporal, el kit que hubiera queda hasta que el nuevo está
    /// completo, como el original— y el `.pnk` queda en
    /// Application Support/kits, donde el constructor lo encuentra
    /// registrado. Devuelve la ruta del `.pnk` para registrarla
    /// y el nivel/versión juzgados al instalar (r110-08.16).
    /// Tier 2 solo con `permitirSinFirmar`, el sí explícito del
    /// jugador en su diálogo; sin ese sí esto se niega aunque la
    /// vista lo llamara. Ningún juego cambia hasta construirlo.
    static func instalarKitPreparado(
        _ preparado: KitPreparado,
        permitirSinFirmar: Bool
    ) throws -> (archivo: URL, nivelConfianza: Int,
                 versionKit: String) {
        // El mismo kit no se instala dos veces a la vez:
        // temporal, respaldo y destino son los mismos
        // nombres deterministas y dos instalaciones
        // entrelazadas se borraban el temporal y el
        // respaldo la una a la otra, dejando la pareja
        // kits-instalados/.pnk mezclada o sin kit. La
        // verificación ya tenía su cerrojo; la
        // instalación no.
        let claveInstalacion = "instalar:"
            + minusculasASCII(preparado.entrada.titleID)
        // Y la de verificación de este mismo .pnk:
        // registrar las dos en la misma sección deja
        // fuera a una verificación/descarga nueva del
        // mismo kit (su rechazo o su preparado nuevo
        // compartían el archivo que esta instalación
        // borra al terminar), y si ya hay una en curso
        // no se instala encima de ella.
        let claveVerificacion = "verificar:"
            + preparado.entrada.titleID + ":"
            + minusculasASCII(preparado.entrada.sha256)
        cerrojoSincronizar.lock()
        guard !kitsDescargando.contains(claveVerificacion),
              !kitsDescargando.contains(preparado.archivo.path),
              kitsDescargando.insert(claveInstalacion).inserted
        else {
            // Verificando no es instalando (r206-08.7):
            // el aviso decía que ya se instalaba cuando
            // aún se estaba comprobando.
            let verificando = kitsDescargando
                .contains(claveVerificacion)
                || kitsDescargando
                    .contains(preparado.archivo.path)
            cerrojoSincronizar.unlock()
            throw ErrorFeed.mensaje(
                verificando
                ? "Ese kit se está descargando o comprobando: "
                    + "espera a que termine."
                : "Ese kit ya se está instalando.")
        }
        kitsDescargando.insert(claveVerificacion)
        cerrojoSincronizar.unlock()
        defer {
            cerrojoSincronizar.lock()
            kitsDescargando.remove(claveInstalacion)
            kitsDescargando.remove(claveVerificacion)
            cerrojoSincronizar.unlock()
        }
        // Nivel desconocido no es «sin firmar»
        // (r206-08.4): pedía un sí que, dado, volvía
        // al mismo aviso para siempre.
        guard (0...2).contains(preparado.nivelConfianza)
        else {
            throw ErrorFeed.mensaje(
                "Este kit trae un nivel de confianza que "
                + "esta app no conoce: no se instala.")
        }
        guard preparado.nivelConfianza < 2
                || permitirSinFirmar else {
            throw ErrorFeed.mensaje(
                "Este kit no está firmado: hace falta tu sí para instalarlo.")
        }
        // La huella se recasa justo antes de instalar: entre la
        // descarga y el sí del jugador el archivo no pudo cambiar.
        // Causas separadas (r206-08.2): ilegible/ausente
        // salía como «no coincide con su huella» y el
        // «se ha descartado» mentía: el archivo sigue
        // en preparación (nadie lo borra en esta vía).
        guard let datos = preparado.archivo
                .datosSiNoPasaDe(maxKit) else {
            // r240 (r238-05-4): repetir la instalación del
            // mismo preparado tras el éxito moría aquí,
            // porque al terminar se borra el .pnk de
            // preparación, en vez de responder «ya
            // instalado». Si la pareja instalada es este
            // mismo kit (el .installed.json declara su
            // huella y el .pnk de kits/ la casa byte a
            // byte), el resultado es el de la primera
            // instalación y no se toca nada; si no casa,
            // el aviso de siempre.
            if let ya = try yaInstalado(
                preparado,
                permitirSinFirmar: permitirSinFirmar) {
                return ya
            }
            throw ErrorFeed.mensaje(
                "El kit descargado ya no se pudo leer: "
                + "no se ha instalado. Busca kits de "
                + "nuevo y vuelve a pedirlo.")
        }
        guard sha256Hex(datos)
                == minusculasASCII(preparado.entrada.sha256)
        else {
            throw ErrorFeed.mensaje(
                "El kit descargado ya no coincide con su "
                + "huella: no se ha instalado. Busca kits "
                + "de nuevo y vuelve a pedirlo.")
        }
        let fm = FileManager.default
        // kits/ o kits-instalados/ como enlace: instalar
        // movía/borraba .tmp-/.bak-/destino dentro de la
        // carpeta apuntada (p. ej. la partida viva de ese
        // juego). Antes de tocar nada, como carpeta() de
        // los mod kits y carpetaFotos de amiibo.
        guard !enlaceEnRuta(carpetaKits()),
              !enlaceEnRuta(carpetaKitsInstalados()) else {
            throw ErrorFeed.mensaje(
                "La carpeta de kits de la app es un enlace "
                + "simbólico: no se instala ahí.")
        }
        // Como archivo (r115-08.13): se desempaquetaba
        // y sustituía antes de morir creando kits/
        // con el genérico, sin decir qué quitar.
        for (carpeta, nombre) in [
            (carpetaKits(), "kits"),
            (carpetaKitsInstalados(),
             "kits-instalados")] {
            if let mensaje = archivoDondeVaCarpeta(
                carpeta, nombre: nombre) {
                throw ErrorFeed.mensaje(mensaje)
            }
        }
        // Espacio antes de instalar (r104): temporal
        // y copia del .pnk conviven un momento. Sin
        // el triple (r120-08.16), gemelo de
        // r119-08.14: el respaldo es el kit viejo
        // movido, no una copia nueva, y exigir tres
        // veces bloqueaba con sitio de sobra para
        // el temporal y la copia. La expansión
        // declarada manda (r243-08.1): un kit de
        // pocos MiB puede desempaquetar hasta
        // 256 MiB en el temporal y el doble del
        // comprimido no lo cubría; sin total
        // declarado legible, el doble de siempre.
        // 1 MiB cubre meta/marcador atómicos.
        let expansion = ModKits
            .totalDescomprimidoDeclaradoEnZip(
                datos, maximo: 256 << 20)
        let necesarioInstalar = expansion.map {
            Int64(datos.count) + Int64($0) + (1 << 20)
        } ?? Int64(datos.count) * 2
        if let libre = espacioLibre(en: carpetaKits()),
           libre < necesarioInstalar {
            throw ErrorFeed.mensaje(
                "No hay espacio para instalar este kit: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: necesarioInstalar)
                + ". "
                + "Libera espacio y vuelve a intentarlo.")
        }
        let id = esFixes(preparado.entrada.titleID)
            ? "fixes"
            : mayusculasASCII(preparado.entrada.titleID)
        let carpetaInstalados = carpetaKitsInstalados()
        let destino = carpetaInstalados.appendingPathComponent(id, isDirectory: true)
        let temporal = carpetaInstalados.appendingPathComponent(
            ".tmp-\(id)-\(minusculasASCII(preparado.entrada.sha256).prefix(12))",
            isDirectory: true)
        // r239 (05-2): una instalación anterior de este
        // juego cortada entre mitades se resuelve antes
        // de juzgar sitios y respaldos de esta.
        recuperarKitsPendientes(excepto: id)
        // r241 (05-4): si la recuperación no pudo
        // resolverla, su marcador sigue ahí y esta
        // instalación lo sobrescribía con el suyo,
        // perdiendo qué pareja había que completar o
        // revertir (y su respaldo se juzgaba/borraba
        // abajo como si fuera de esta). No se instala
        // encima: el marcador y el respaldo quedan para
        // la próxima recuperación.
        guard !marcadorPendienteValido(id: id) else {
            throw ErrorFeed.mensaje(
                "Una instalación anterior de este kit quedó "
                + "a medias y no se pudo completar ni "
                + "revertir: no se ha instalado nada. "
                + "Vuelve a intentarlo.")
        }
        // El sitio de cada mitad, antes de tocar ningún
        // respaldo: destino como enlace a algo que existe
        // contaba como kit anterior, el .bak- bueno se
        // borraba y el rollback reponía el enlace; y una
        // carpeta (o enlace) en el sitio del .pnk se
        // juzgaba tras borrar su .bak-, así que el
        // rechazo dejaba la pareja sin copia que reponer
        // (r63, gemelo de la poda de r62).
        let sitioPnk = carpetaKits().appendingPathComponent(
            nombreArchivo(preparado.entrada))
        let valoresPnk = try? sitioPnk.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard !PartidasJuegoView.esEnlace(destino),
              valoresPnk?.isSymbolicLink != true,
              !fm.fileExists(atPath: sitioPnk.path)
                  || valoresPnk?.isRegularFile == true else {
            throw ErrorFeed.mensaje(
                "Hay un enlace o una carpeta donde va el "
                + "kit; quítalo y vuelve a instalarlo.")
        }
        // Respaldo como enlace, antes de reparar
        // (r116-08.18): la guarda de arriba no lo
        // miraba y la reparación lo movía a
        // destino/archivoFinal ya tras ella,
        // dejando el enlace repuesto o muriendo
        // en el movimiento sin nombrarlo.
        if PartidasJuegoView.esEnlace(
            carpetaInstalados.appendingPathComponent(
                ".bak-\(id)", isDirectory: true)) {
            throw ErrorFeed.mensaje(
                "Hay un enlace donde va el respaldo "
                + "del kit (.bak-\(id)); quítalo y "
                + "vuelve a instalarlo.")
        }
        if PartidasJuegoView.esEnlace(
            carpetaKits().appendingPathComponent(
                ".bak-\(nombreArchivo(preparado.entrada))")) {
            throw ErrorFeed.mensaje(
                "Hay un enlace donde va el respaldo "
                + "del kit "
                + "(.bak-\(nombreArchivo(preparado.entrada))); "
                + "quítalo y vuelve a instalarlo.")
        }
        // Respaldo/temporal del .pnk como
        // carpeta (r117-08.19), gemelo de
        // r116-08.18: borrarSoloArchivo no la
        // quita y la segunda mitad moría con
        // rollback de la primera y el genérico,
        // sin nombrar qué quitar.
        for nombre in [
            ".bak-\(nombreArchivo(preparado.entrada))",
            ".tmp-\(nombreArchivo(preparado.entrada))"] {
            let sitio = carpetaKits()
                .appendingPathComponent(nombre)
            if (try? sitio.resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey]))
                .map({ $0.isDirectory == true
                    && $0.isSymbolicLink != true })
                == true {
                throw ErrorFeed.mensaje(
                    "Hay una carpeta donde va el "
                    + "respaldo del kit (\(nombre)); "
                    + "quítala y vuelve a instalarlo.")
            }
        }
        try? fm.removeItem(at: temporal)
        try fm.createDirectory(at: temporal, withIntermediateDirectories: true)
        // Igual que al verificar: sin confianza guardada
        // aplicada, el instalador juzgaba el tier con solo
        // las claves raíz y un revocado entraba firmado.
        // Aplicar e instalar en la misma sección
        // (KitsPnk.cerrojoConfianza): el instalador juzga
        // el tier
        // por dentro, y una sincronización concurrente no
        // puede colar delegaciones aún sin aceptar (ni
        // restaurar las anteriores a mitad).
        let resultado: KitsPnk.Resultado
        let fichaInstalado: KitsPnk.Verificacion
        do {
            (resultado, fichaInstalado) = try {
                () throws -> (KitsPnk.Resultado,
                              KitsPnk.Verificacion) in
                KitsPnk.tomarCerrojoConfianza()
                defer { KitsPnk.soltarCerrojoConfianza() }
                let aplicada = try aplicarConfianzaGuardada()
                guard aplicada.esCorrecto else {
                    throw ErrorFeed.mensaje(aplicada.errorTexto
                        ?? "No se pudo aplicar la confianza guardada del feed.")
                }
                let instalado = KitsPnk.instalar(
                    ruta: preparado.archivo.path,
                    destino: temporal.path,
                    permitirSinFirmar: permitirSinFirmar)
                // Ficha en la misma sección (r110-08.16):
                // el nivel que manda en el meta y en el
                // aviso es el de al instalar, no el de
                // la verificación previa; entre medias
                // una sincronización pudo revocar la
                // delegación.
                let ficha = KitsPnk.verificarDetallado(
                    ruta: preparado.archivo.path)
                return (instalado, ficha)
            }()
        } catch {
            try? fm.removeItem(at: temporal)
            throw error
        }
        guard resultado.esCorrecto else {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(resultado.errorTexto
                ?? "El verificador de kits no pudo instalar este kit.")
        }
        let esDeEsteJuego = esFixes(preparado.entrada.titleID)
            ? esFixes(fichaInstalado.titleID)
            : mayusculasASCII(fichaInstalado.titleID)
                == mayusculasASCII(preparado.entrada.titleID)
        // Ficha ya no correcta o de otro juego al
        // instalar (r113-08.19): caía a nivel 2 y,
        // con el sí de sin firmar, se instalaba
        // igual como completo; sin ese sí, el aviso
        // decía «no está firmado» cuando el
        // verificador ya no lo daba por bueno. Al
        // preparar sí era correcto de este juego:
        // si ya no, no se instala.
        guard fichaInstalado.correcto, esDeEsteJuego else {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                fichaInstalado.error
                    ?? "El verificador ya no da este kit "
                    + "por bueno al instalarlo: no se ha "
                    + "instalado.")
        }
        // Nivel imposible al instalar (r114-08.12,
        // gemelo del de preparar): caía a 2 y, con
        // el sí de sin firmar, se instalaba igual;
        // al preparar ese nivel ya se rechaza.
        guard (0...2).contains(
                fichaInstalado.nivelConfianza) else {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                "El verificador dio un nivel de "
                + "confianza imposible para este kit: "
                + "no se instala.")
        }
        let nivelInstalado = fichaInstalado.nivelConfianza
        guard nivelInstalado < 2 || permitirSinFirmar else {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                "Este kit no está firmado: hace falta tu sí para instalarlo.")
        }
        // La versión del meta, solo de una ficha
        // correcta de este juego (r112-08.18): una
        // ficha incorrecta o de otro juego dejaba su
        // versión en el .installed.json y en el aviso
        // aunque el nivel ya cayera a 2. Y si la ficha
        // al instalar pide algo que la app no tiene,
        // no se instala como completo.
        if fichaInstalado.correcto, esDeEsteJuego,
           !fichaInstalado.faltan.isEmpty {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                "Este kit pide algo que esta app no tiene: "
                + textoAcotado(
                    KitsPnk.textoFaltan(
                        fichaInstalado.faltan), // r247-08.1
                    maximo: 512)
                + ". Espera a una app más nueva.")
        }
        let versionInstalada = fichaInstalado.correcto
            && esDeEsteJuego
            ? fichaInstalado.version
                .trimmingCharacters(
                    in: blancosFeed)  // r195-08.5
            : ""
        let versionMeta = versionInstalada.isEmpty
            ? preparado.versionKit : versionInstalada
        // Registro de qué se instaló y con qué nivel: pack_ios.py lo
        // lee para colocar el kit con su tier real (sin esto todo
        // kit del feed construía como sin firmar o ni construía).
        let meta: [String: Any] = [
            "title_id": id, "version": versionMeta,
            "tier_level": nivelInstalado,
            "sha256": minusculasASCII(preparado.entrada.sha256),
        ]
        // Obligatorio, no try?: sin .installed.json el
        // constructor colocaba el kit como sin firmar (o ni
        // construía) y aquí se decía «instalado» con su
        // nivel. Si no se puede escribir, no se instala.
        do {
            let datosMeta = try JSONSerialization.data(
                withJSONObject: meta)
            try datosMeta.write(
                to: temporal.appendingPathComponent(".installed.json"),
                options: .atomic)
        } catch {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                "No se pudo registrar el nivel del kit "
                + "(.installed.json): no se ha instalado nada.")
        }
        // Sustitución con respaldo: antes se borraba el anterior y
        // si el movimiento fallaba no quedaba ningún kit instalado.
        let respaldo = carpetaInstalados.appendingPathComponent(
            ".bak-\(id)", isDirectory: true)
        // r239 (05-2): marcador de las dos mitades, antes
        // de mover nada vivo; sin él no se instala, como
        // sin .installed.json. Se retira al completar o
        // al revertir entero en esta misma llamada.
        let marcadorPendiente = carpetaInstalados
            .appendingPathComponent(".pendiente-\(id)")
        do {
            try Data(
                "\(nombreArchivo(preparado.entrada))\n"
                    .appending(
                        minusculasASCII(
                            preparado.entrada.sha256))
                    .appending("\n").utf8)
                .write(to: marcadorPendiente,
                       options: .atomic)
        } catch {
            try? fm.removeItem(at: temporal)
            throw ErrorFeed.mensaje(
                "No se pudo registrar la instalación del kit: no se ha instalado nada.")
        }
        // Reparación: un corte entre destino->respaldo y
        // temporal->destino dejaba el kit bueno solo en el
        // respaldo, y la siguiente instalación lo borraba
        // aquí sin más. Sin destino, el respaldo vuelve.
        if !fm.fileExists(atPath: destino.path),
           fm.fileExists(atPath: respaldo.path) {
            try? fm.moveItem(at: respaldo, to: destino)
        }
        // Solo con destino: si la reparación no pudo
        // reponerlo, el respaldo es el kit bueno y
        // borrarlo aquí lo perdía antes de instalar.
        if fm.fileExists(atPath: destino.path) {
            try? fm.removeItem(at: respaldo)
        }
        let habiaAnterior = fm.fileExists(atPath: destino.path)
        if habiaAnterior {
            do { try fm.moveItem(at: destino, to: respaldo) } catch {
                try? fm.removeItem(at: temporal)
                _ = borrarSoloArchivo(marcadorPendiente)
                throw ErrorFeed.mensaje(
                    "No se pudo dejar el kit en su sitio: \(motivoErrorArchivo(error))")
            }
        }
        do {
            try fm.moveItem(at: temporal, to: destino)
        } catch {
            if habiaAnterior { try? fm.moveItem(at: respaldo, to: destino) }
            try? fm.removeItem(at: temporal)
            // Solo sin mezcla: si el respaldo no volvió, el
            // marcador se queda para la recuperación.
            if fm.fileExists(atPath: destino.path)
                || !habiaAnterior {
                _ = borrarSoloArchivo(marcadorPendiente)
            }
            throw ErrorFeed.mensaje(
                "No se pudo dejar el kit en su sitio: \(motivoErrorArchivo(error))")
        }
        // El .pnk, junto a los importados a mano: es el que el
        // constructor toma al construir este juego. El
        // respaldo del kit anterior se conserva hasta que
        // esta segunda mitad también sale: antes se borraba
        // y, si guardar el .pnk fallaba, se decía «no se ha
        // instalado» con el kit nuevo ya en kits-instalados
        // y el anterior perdido (pareja mezclada).
        let carpeta = carpetaKits()
        let archivoFinal = carpeta.appendingPathComponent(
            nombreArchivo(preparado.entrada))
        let copiaTemporal = carpeta.appendingPathComponent(
            ".tmp-\(nombreArchivo(preparado.entrada))")
        let copiaRespaldo = carpeta.appendingPathComponent(
            ".bak-\(nombreArchivo(preparado.entrada))")
        do {
            try fm.createDirectory(at: carpeta,
                                   withIntermediateDirectories: true)
            // Solo archivo (r56): .tmp-/.bak-/.pnk son
            // archivos aquí; una carpeta plantada con
            // ese nombre se borraba recursiva al
            // instalar o en el rollback.
            _ = borrarSoloArchivo(copiaTemporal)
            try datos.write(to: copiaTemporal, options: .atomic)
            // Reparación gemela: un corte entre
            // archivoFinal->copiaRespaldo y
            // copiaTemporal->archivoFinal dejaba el .pnk
            // bueno solo en el respaldo y aquí se borraba.
            if !fm.fileExists(atPath: archivoFinal.path),
               fm.fileExists(atPath: copiaRespaldo.path) {
                try? fm.moveItem(at: copiaRespaldo,
                                 to: archivoFinal)
            }
            if fm.fileExists(atPath: archivoFinal.path) {
                _ = borrarSoloArchivo(copiaRespaldo)
            }
            // Una carpeta en el sitio del .pnk no es el
            // kit anterior: moverla a .bak- y borrar el
            // respaldo la borraba recursiva (r56).
            if fm.fileExists(atPath: archivoFinal.path),
               (try? archivoFinal.resourceValues(forKeys: [
                   .isRegularFileKey, .isSymbolicLinkKey]))
                   .map({ $0.isRegularFile != true
                       && $0.isSymbolicLink != true }) == true {
                throw ErrorFeed.mensaje(
                    "Hay una carpeta donde va el kit; "
                    + "quítala y vuelve a instalarlo.")
            }
            let habiaPnk = fm.fileExists(atPath: archivoFinal.path)
            if habiaPnk {
                try fm.moveItem(at: archivoFinal, to: copiaRespaldo)
            }
            do {
                try fm.moveItem(at: copiaTemporal, to: archivoFinal)
            } catch {
                if habiaPnk {
                    try? fm.moveItem(at: copiaRespaldo,
                                     to: archivoFinal)
                }
                throw error
            }
            _ = borrarSoloArchivo(copiaRespaldo)
        } catch {
            _ = borrarSoloArchivo(copiaTemporal)
            // Rollback de la primera mitad: el kit anterior
            // vuelve a su sitio (o ninguno, si no había).
            // r242 (05-1): el marcador solo se retira con la
            // vuelta verificada. Antes bastaba que destino
            // existiera, pero si retirar la expansión nueva
            // fallaba a medias destino era esa expansión
            // dañada (no la anterior repuesta) y el marcador
            // se borraba igual: la pareja quedaba mezclada
            // sin recuperación y la poda se llevaba el
            // respaldo. Igual si el .pnk anterior quedó en
            // su respaldo sin volver a su sitio: con el
            // marcador, la recuperación lo repone.
            let nuevaRetirada =
                (try? fm.removeItem(at: destino)) != nil
                || !fm.fileExists(atPath: destino.path)
            var expansionRepuesta = nuevaRetirada
                && !fm.fileExists(atPath: destino.path)
            if habiaAnterior {
                expansionRepuesta = nuevaRetirada
                    && (try? fm.moveItem(
                        at: respaldo, to: destino)) != nil
                    && fm.fileExists(atPath: destino.path)
                    && !fm.fileExists(atPath: respaldo.path)
            }
            let pnkRepuesto =
                fm.fileExists(atPath: archivoFinal.path)
                || !fm.fileExists(atPath: copiaRespaldo.path)
            if expansionRepuesta, pnkRepuesto {
                _ = borrarSoloArchivo(marcadorPendiente)
            }
            throw ErrorFeed.mensaje(
                "No se pudo guardar el kit en la app: \(motivoErrorArchivo(error))")
        }
        try? fm.removeItem(at: respaldo)
        _ = borrarSoloArchivo(marcadorPendiente)
        _ = borrarSoloArchivo(preparado.archivo)
        // r242 (05-2): instalado, su generación ya no
        // protege nada en preparación; sin retirarla, la
        // poda de caducados saltaba ese nombre el resto
        // del proceso aunque volviera a bajar y caducar.
        cerrojoSincronizar.lock()
        if generacionesPreparado[preparado.archivo.path]
            == preparado.generacion {
            generacionesPreparado[preparado.archivo.path] = nil
        }
        cerrojoSincronizar.unlock()
        return (archivo: archivoFinal,
                nivelConfianza: nivelInstalado,
                versionKit: versionMeta)
    }

    /// El jugador dijo no (p. ej. al diálogo tier 2): la descarga se
    /// descarta y no queda nada instalado a medias.
    static func descartarKitPreparado(_ preparado: KitPreparado) {
        // No borrar el archivo que una verificación o
        // instalación del mismo kit está usando: el
        // nombre es determinista y un descarte tardío
        // se llevaba el preparado nuevo.
        // Comprobar y borrar en la misma sección, como
        // las podas: soltando el cerrojo entre medias,
        // una verificación nueva se registraba, el
        // acierto de caché le devolvía este archivo y
        // el descarte tardío se lo borraba ya preparado.
        cerrojoSincronizar.lock()
        let enUso = kitsDescargando.contains(
            "instalar:"
                + minusculasASCII(preparado.entrada.titleID))
            || kitsDescargando.contains(
                "verificar:\(preparado.entrada.titleID):"
                    + minusculasASCII(preparado.entrada.sha256))
            || kitsDescargando.contains(preparado.archivo.path)
        // Ni el de un preparado nuevo ya terminado
        // (r230-08.3): manda su generación, no la
        // fecha del archivo, que con el reloj
        // atrasado no quedaba después del sello del
        // viejo y el descarte borraba el del nuevo.
        let esElVigente = generacionesPreparado[
            preparado.archivo.path] == preparado.generacion
        if !enUso, esElVigente {
            generacionesPreparado[preparado.archivo.path] = nil
            _ = borrarSoloArchivo(preparado.archivo)
        }
        cerrojoSincronizar.unlock()
    }

    // Carpetas una vez (r153-08.4): cada
    // llamada pagaba fm.urls y construía la
    // URL; instantaneaGuardada pide
    // archivoCache/carpetaCache unas quince
    // veces por apertura y guardarCache,
    // otras tantas por sincronización. La
    // carpeta de la app no cambia en el
    // proceso.
    private static let baseSoporte: URL =
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
    private static let carpetaKitsURL: URL =
        baseSoporte.appendingPathComponent(
            "kits", isDirectory: true)
    private static let carpetaKitsInstaladosURL: URL =
        baseSoporte.appendingPathComponent(
            "kits-instalados", isDirectory: true)
    private static let carpetaCacheURL: URL =
        baseSoporte.appendingPathComponent(
            "kits-feed", isDirectory: true)
    private static let carpetaPreparacionURL: URL =
        (FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask).first
         ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent(
            "preparacion-kits", isDirectory: true)

    /// Donde viven los `.pnk` de la app (importados y del feed).
    static func carpetaKits() -> URL {
        carpetaKitsURL
    }

    private static func carpetaKitsInstalados() -> URL {
        carpetaKitsInstaladosURL
    }

    // MARK: Internos

    enum ErrorFeed: Error, LocalizedError {
        case mensaje(String)
        /// Código y, en 429/503, la espera que el
        /// servidor pide en Retry-After (segundos,
        /// acotada), para no reintentar al segundo
        /// contra su propio «pide esperar» (r107-08.11).
        case http(Int, Int?)

        var errorDescription: String? {
            switch self {
            case .mensaje(let mensaje): return mensaje
            case .http(let codigo, _):
                return Self.textoHTTP(codigo)
            }
        }

        /// HTTP en llano (r104), sin inventar reintento
        /// que el original no documente aquí.
        static func textoHTTP(_ codigo: Int) -> String {
            switch codigo {
            case 404:
                return "No se encontró en el servidor (404): "
                    + "puede que ya no esté publicado."
            case 429:
                return "El servidor pide esperar (429): "
                    + "demasiadas peticiones seguidas."
            // En llano los que faltaban
            // (r119-08.20), gemelo de
            // r104: 401/403/408/410/425
            // salían como un número
            // pelado sin decir qué pasa.
            case 401:
                return "El servidor pide "
                    + "identificarse (401): no "
                    + "se ha descargado nada."
            case 403:
                return "El servidor no deja "
                    + "descargarlo (403): puede "
                    + "que ya no esté publicado."
            case 408:
                return "El servidor tardó "
                    + "demasiado en responder "
                    + "(408): prueba más tarde."
            case 410:
                return "Ya no está publicado "
                    + "en el servidor (410)."
            case 425:
                return "El servidor pide "
                    + "esperar un poco (425): "
                    + "prueba más tarde."
            // Los que faltaban
            // (r120-08.14), gemelo de
            // r119-08.20: el resto de
            // 4xx y la redirección que
            // no se siguió salían como
            // un número pelado.
            case 300...399:
                return "El servidor redirige "
                    + "a otro sitio (\(codigo)) "
                    + "y no se ha seguido: no "
                    + "se ha descargado nada."
            case 400:
                return "El servidor no ha "
                    + "aceptado la petición "
                    + "(400): no se ha "
                    + "descargado nada."
            // 419/420/430/498 también
            // (r128-08.18), gemelo del 440 de
            // r127-08.18. Y el 499 (r129-08.18),
            // gemelo del 498: petición cerrada
            // antes de responder, salía el
            // genérico de 4xx.
            case 419, 420, 421, 424, 430, 440,
                 449, 498, 499:  // r125-08.17; 440 r127-08.18
                return "El servidor pide "
                    + "probar otra vez (\(codigo)): "
                    + "prueba más tarde."
            case 402, 405, 406, 411, 412,
                 414, 415, 416, 417, 418,
                 422, 426, 428,
                 431, 451:
                return "El servidor no lo "
                    + "entrega así (\(codigo)): "
                    + "no se ha descargado "
                    + "nada."
            case 409:
                return "El servidor dice que "
                    + "hay un conflicto (409): "
                    + "prueba más tarde."
            // Los que faltaban
            // (r121-08.14), gemelo de
            // r120-08.14: 407/423 y el
            // resto de códigos salían
            // como un número pelado.
            case 407:
                return "El servidor pide "
                    + "identificarse ante su "
                    + "proxy (407): no se ha "
                    + "descargado nada."
            case 423:
                return "El servidor dice que "
                    + "está bloqueado (423): "
                    + "prueba más tarde."
            // 413 antes del rango
            // (r122-08.14): tras
            // 400...499 era inalcanzable
            // y salía el genérico.
            case 413:
                return "El servidor dice que "
                    + "es demasiado grande "
                    + "(413): no se ha "
                    + "descargado nada."
            case 400...499:
                return "El servidor no lo "
                    + "entrega así (\(codigo)): "
                    + "no se ha descargado "
                    + "nada."
            // 202 en llano (r126-08.17): el
            // servidor aún lo prepara y se
            // reintenta; salía el genérico de
            // «no es la descarga». El 102
            // (r129-08.18), gemelo del 202:
            // aún lo procesa y salía el
            // mismo genérico.
            case 102, 202:
                return "El servidor aún lo está "
                    + "preparando (\(codigo)): prueba "
                    + "más tarde."
            case 100...299, 600...999:
                return "El servidor respondió "
                    + "algo que no es la "
                    + "descarga (\(codigo)): no "
                    + "se ha descargado nada."
            case 500...599:
                return "El servidor falló (\(codigo)): "
                    + "prueba más tarde."
            default:
                // Fuera de 100...999 también en
                // llano (r123-08.12), gemelo de
                // r122-08.14: salía el número
                // pelado sin decir qué pasa.
                return "El servidor respondió "
                    + "algo que no es la "
                    + "descarga (\(codigo)): no "
                    + "se ha descargado nada."
            }
        }
    }

    private static func texto(_ error: Error) -> String {
        switch error {
        case ErrorFeed.mensaje(let mensaje): return mensaje
        case ErrorFeed.http(let codigo, _):
            return ErrorFeed.textoHTTP(codigo)
        // La descarga acotada habla en ErrorKits.mensaje
        // («demasiado grande», «anfitrión no permitido»):
        // sin esto salía «iOS lo rechazó» (r106).
        case ModKits.ErrorKits.mensaje(let mensaje):
            return mensaje
        default: return motivoErrorArchivo(error)
        }
    }

    /// «fixes» como el equalsIgnoreCase del original:
    /// casa también «fixe\u{17F}» y «f\u{131}xes»
    /// (Character.toUpperCase de \u{17F}/\u{131} es
    /// S/I), que con lowercased() no casaban y la
    /// entrada se caía del feed aquí. Por mayúsculas,
    /// como allí, pero con la longitud UTF-16 de allí
    /// (r52): uppercased() expande ligaduras y
    /// «\u{FB01}xes» salía «FIXES» aquí, mientras
    /// equalsIgnoreCase compara unidad a unidad y no
    /// casa (la entrada de fixes se fabricaba de un
    /// title_id que el original rechaza).
    private static func esFixes(_ id: String) -> Bool {
        // Bytes primero (r90): utf16.count recorría
        // entero un title_id de megas del feed/eval
        // (16 MiB, cientos de miles de filas antes
        // de reverificar la firma) en cada fila;
        // 5 unidades UTF-16 son como mucho 15 bytes.
        // Tope por prefijo (r174-08.3):
        // utf8.count recorría entero un
        // title_id de megas por fila del
        // feed solo para pasar de 15.
        // Por escalares (r195-08.6), el
        // juicio compartido de KitsPnk.
        KitsPnk.esFixes(id)
    }

    private static func urlHTTPS(_ texto: String) throws -> URL {
        // trim() de Java, como requireHttpsUrl: una
        // download_url firmada con un espacio delante
        // vale allí y aquí URL(string:) la rechazaba.
        // Causa nombrada (r206-08.5): una HTTPS con
        // usuario/contraseña o sin anfitrión salía
        // como «tiene que ser HTTPS» siéndolo.
        guard let url = URL(string: ModKits.recortarJava(texto))
        else {
            throw ErrorFeed.mensaje(
                "La dirección del feed no es una "
                + "dirección válida.")
        }
        guard url.scheme == "https" else {
            throw ErrorFeed.mensaje("La dirección del feed tiene que ser HTTPS.")
        }
        guard url.host != nil else {
            throw ErrorFeed.mensaje(
                "La dirección del feed no trae servidor.")
        }
        guard url.user == nil, url.password == nil else {
            throw ErrorFeed.mensaje(
                "La dirección del feed trae usuario o "
                + "contraseña: no se usa.")
        }
        return url
    }

    private static func esHex64(_ texto: String) -> Bool {
        // Por bytes: contar grafemas recorría un
        // sha guardado de megas antes de rechazarlo;
        // el hex válido es ASCII, un byte por dígito.
        ModKits.esHexASCII(texto, minimo: 64, maximo: 64)
    }

    private static func sha256Hex(_ datos: Data) -> String {
        ModKits.sha256Hex(datos)
    }

    /// La firma tal cual o en hexadecimal, como la normaliza el
    /// original: texto hex de 128 caracteres o los 64 bytes crudos.
    private static func normalizarFirma(_ datos: Data) throws -> String {
        // 64 bytes crudos que no son todo hex: la firma tal cual.
        if datos.count == 64,
           !datos.allSatisfy({ byte in
               (byte >= 48 && byte <= 57)
                   || (byte >= 65 && byte <= 70)
                   || (byte >= 97 && byte <= 102)
           }) {
            return ModKits.hexMinusculas(datos)
        }
        if let texto = String(data: datos, encoding: .utf8) {
            // trim() de Java, como normalizeSignatureHex:
            // una firma hex con U+0001 delante vale allí y
            // se rechazaba aquí; con NBSP, al revés.
            // BOM delante (r114-08.20): una firma hex
            // guardada con BOM, como la base del feed
            // pegada con él, se rechazaba entera
            // aunque el hex era válido; trim() de
            // Java no lo quita.
            // Y tras blanco o al final (r115-08.16),
            // gemelo de r114-08.20: « \u{FEFF}<hex>»
            // o «<hex>\u{FEFF}» seguían rechazadas
            // enteras; recortarJava no quita el BOM.
            // Recorte por índices en una pasada
            // (r149-08.3): el bucle recortarJava +
            // quitar un BOM copiaba la cadena en
            // cada vuelta, y un patrón alterno
            // blanco/BOM en los 4 096 bytes de la
            // firma lo hacía cuadrático. El bucle
            // elimina cualquier mezcla de blancos
            // Java (<= U+0020) y BOM en ambos
            // extremos sin tocar el interior; esto
            // hace lo mismo sin copiar por vuelta.
            let escalares = texto.unicodeScalars
            var desde = escalares.startIndex
            var hasta = escalares.endIndex
            while desde < hasta,
                  escalares[desde].value <= 0x20
                      || escalares[desde].value
                          == 0xFEFF {
                desde = escalares.index(after: desde)
            }
            while hasta > desde {
                let previo = escalares.index(
                    before: hasta)
                guard escalares[previo].value <= 0x20
                    || escalares[previo].value == 0xFEFF
                else { break }
                hasta = previo
            }
            // Sin copiar si no se recortó
            // nada (r191-08.8), lo normal:
            // String(tramo) copiaba los
            // 4 096 bytes de la firma en
            // cada normalización. Mismo
            // texto juzgado.
            let sinBOM = desde == escalares.startIndex
                && hasta == escalares.endIndex
                ? texto : String(texto[desde..<hasta])
            // Hex ASCII exacto (r151-08.5):
            // lowercased() + count de grafemas
            // sobre los 4 096 bytes para quedarse
            // con 128 hex; ningún carácter no
            // ASCII baja a un dígito hex, así que
            // el veredicto es el mismo por bytes.
            if ModKits.esHexASCII(sinBOM, minimo: 128,
                                  maximo: 128) {
                return minusculasASCII(sinBOM)
            }
        }
        throw ErrorFeed.mensaje("La firma del feed no es una firma Ed25519 válida de 64 bytes.")
    }

    /// optLong de org.json, como el original: un número
    /// se trunca a entero y una cadena se lee con
    /// Long.parseLong («"5"» vale, «"5.9"» no). Con el
    /// entero estricto del verificador, un serial «"5"»
    /// o 5.9 firmado salía 0 y el feed se rechazaba por
    /// serial no positivo aquí y entraba allí.
    private static func enteroOptLong(_ valor: Any?) -> Int64? {
        if let texto = valor as? String {
            // Long.parseLong entero, dígitos Unicode Nd
            // incluidos: Int64(texto) solo ASCII y un
            // serial/tamaño firmado como cadena con
            // dígitos arábigos entraba allí y aquí el
            // feed se rechazaba (r53).
            return ModKits.enteroJava(texto, bits: 64)
        }
        guard let numero = valor as? NSNumber else {
            return nil
        }
        let tipo = KitsPnk.tipoJSON(numero)
        guard tipo != 99, tipo != 66 else { return nil }  // r124-08.11: bool "B" también
        // Saturación como el longValue de org.json: un
        // serial/tamaño mayor que Long.MAX (o 1e30) es
        // Long.MAX allí; int64Value de un UInt64 grande
        // envuelve a negativo y el feed se rechazaba
        // por serial no positivo aquí.
        if tipo == 81,  // Q
           numero.uint64Value > UInt64(Int64.max) {
            return Int64.max
        }
        if tipo == 100 || tipo == 102 {  // d/f
            let d = numero.doubleValue
            if d >= 9.223372036854776e18 { return Int64.max }
            if d <= -9.223372036854776e18 { return Int64.min }
            if d.isNaN { return 0 }
        }
        return numero.int64Value
    }

    /// optString de org.json, como parseSnapshot: una
    /// cadena tal cual, un booleano o número como su
    /// texto («true», «42», «1.5»), un objeto/array
    /// como su JSON (optString es object.toString():
    /// `min_app_version: [1,2]` está presente allí
    /// como «[1,2]» y aquí caía al crudo o a nada), y
    /// null/ausente como nada. Con `as? String` un
    /// `name: 42` o un `min_app_version: 2` firmados
    /// salían ausentes aquí y presentes allí.
    private static func textoOpt(_ valor: Any?) -> String? {
        if let texto = valor as? String { return texto }
        if valor is [Any] || valor is [String: Any] {
            // Presupuesto de salida (r84): un array/objeto
            // de los 16 MiB de la caché (que se analiza
            // antes de reverificar la firma) se serializaba
            // entero —con escapes, varias veces el tamaño—
            // para campos que luego se acotan a ≤512 o se
            // comparan con textos cortos. El principio se
            // conserva tal cual; pasado el presupuesto se
            // corta, que ningún consumidor distingue.
            var presupuesto = 8192
            var salida = ""
            salida.reserveCapacity(8192)
            return escribirJSONOrg(
                valor, profundidad: 0,
                presupuesto: &presupuesto,
                salida: &salida) ? salida : nil
        }
        guard let numero = valor as? NSNumber else {
            return nil
        }
        let tipo = KitsPnk.tipoJSON(numero)
        if tipo == 99 || tipo == 66 {  // c/B, r124-08.11
            return numero.boolValue ? "true" : "false"
        }
        if tipo == 100 || tipo == 102 {  // d/f
            return textoDoubleJava(numero.doubleValue)
        }
        // Entero que no cabe en Long: org.json lo lee
        // como Double y su texto es el científico, no
        // el exacto de NSNumber.
        if tipo == 81,  // Q
           numero.uint64Value > UInt64(Int64.max) {
            return textoDoubleJava(numero.doubleValue)
        }
        return numero.stringValue
    }

    /// El toString de un JSONObject/JSONArray de
    /// org.json: claves entrecomilladas con sus
    /// escapes («/» incluido), números con
    /// numberToString (1.0 sale «1», 1e7 «1.0E7») y
    /// null como «null». El orden de claves del
    /// original es el de su mapa y JSONSerialization
    /// ya lo perdió: ordenadas, que para una clave
    /// (lo firmado real) es el mismo texto. Un
    /// Double no finito dentro hace que el toString
    /// de org.json devuelva null: aquí, nada.
    // Directo sobre una única salida
    // compartida (r182-08.7): cada nivel
    // hacía salida += parte con la
    // cadena ya montada del inferior y
    // un valor anidado hasta
    // profundidad 128 copiaba su texto
    // (presupuesto 8 192) en cada
    // nivel. false es el nil de antes
    // (la salida parcial se descarta);
    // mismo texto y mismo truncado,
    // con la misma contabilidad de
    // presupuesto por nivel.
    private static func escribirJSONOrg(
        _ valor: Any?,
        profundidad: Int,
        presupuesto: inout Int,
        salida: inout String) -> Bool {
        guard profundidad <= 128 else { return false }
        // Presupuesto agotado trunca, no anula el campo.
        if presupuesto <= 0 { return true }
        switch valor {
        case let texto as String:
            // Bytes llevados a mano (r85): salida.utf8.count
            // por escalar recorría lo ya escrito en cada
            // vuelta y el presupuesto se descontaba dos
            // veces (aquí y en el llamador lista/objeto),
            // cortando el principio útil a la mitad.
            salida += "\""
            var bytes = 1
            // Por tramos sin escapar
            // (r196-08.6): append por
            // escalar hasta el presupuesto
            // (8 192) en cada campo; el
            // tramo que pasa se copia de
            // una vez y solo el escape o el
            // corte por presupuesto rompe,
            // con la misma cuenta.
            var inicioTramo =
                texto.unicodeScalars.startIndex
            var indiceEscalar = inicioTramo
            while indiceEscalar
                    < texto.unicodeScalars.endIndex {
                let escalar =
                    texto.unicodeScalars[indiceEscalar]
                if bytes > presupuesto { break }
                // Un switch (r198-08.7): el
                // valor se juzgaba dos veces
                // por escalar hasta el
                // presupuesto (8 192) en cada
                // campo serializado. El tramo
                // se vuelca al escapar, como
                // antes; misma salida y cuenta.
                func volcarTramo() {
                    salida.append(contentsOf:
                        texto[inicioTramo..<indiceEscalar])
                    inicioTramo = texto.unicodeScalars
                        .index(after: indiceEscalar)
                }
                switch escalar.value {
                case 0x22: volcarTramo(); salida += "\\\""; bytes += 2
                case 0x5C: volcarTramo(); salida += "\\\\"; bytes += 2
                case 0x2F: volcarTramo(); salida += "\\/"; bytes += 2
                case 0x08: volcarTramo(); salida += "\\b"; bytes += 2
                case 0x0C: volcarTramo(); salida += "\\f"; bytes += 2
                case 0x0A: volcarTramo(); salida += "\\n"; bytes += 2
                case 0x0D: volcarTramo(); salida += "\\r"; bytes += 2
                case 0x09: volcarTramo(); salida += "\\t"; bytes += 2
                case 0..<0x20, 0x80...0x9F, 0x2000...0x20FF:
                    // JSONObject.quote también escapa
                    // U+0080–009F y U+2000–20FF (r52): sin
                    // esto, un objeto/array con ZWSP o
                    // NBSP salía con el carácter crudo
                    // aquí y con «\\u200b» allí, y el
                    // texto presente no era el mismo.
                    volcarTramo()
                    // Hex a mano (r155-08.4):
                    // String(format:) por escalar
                    // escapado, hasta el
                    // presupuesto entero.
                    salida += "\\u"
                    var desplazamiento = 12
                    while desplazamiento >= 0 {
                        let digito = Int(
                            (escalar.value
                                >> UInt32(desplazamiento))
                                & 0xF)
                        salida.unicodeScalars.append(
                            Unicode.Scalar(UInt8(
                                digito < 10
                                    ? 48 + digito
                                    : 87 + digito)))
                        desplazamiento -= 4
                    }
                    bytes += 6
                default:
                    bytes += escalar.value < 0x80 ? 1
                        : escalar.value < 0x800 ? 2
                        : escalar.value < 0x10000 ? 3 : 4
                }
                indiceEscalar = texto.unicodeScalars
                    .index(after: indiceEscalar)
            }
            salida.append(contentsOf:
                texto[inicioTramo..<indiceEscalar])
            presupuesto -= bytes + 1
            salida += "\""
            return true
        case let lista as [Any]:
            // Directo a la salida (r155-08.3):
            // partes retenía cada elemento y
            // joined + corchetes lo copiaba
            // todo otra vez, en cada nivel.
            // Mismo presupuesto: cada parte
            // descuenta lo suyo y aquí van
            // corchetes y comas.
            salida += "["
            var cuenta = 0
            for elemento in lista {
                if presupuesto <= 0 { break }
                if cuenta > 0 { salida += "," }
                guard escribirJSONOrg(
                    elemento, profundidad: profundidad + 1,
                    presupuesto: &presupuesto,
                    salida: &salida)
                else { return false }
                cuenta += 1
            }
            presupuesto -= cuenta + 1
            salida += "]"
            return true
        case let objeto as [String: Any]:
            // Ordenar todas las claves antes de mirar el
            // presupuesto (r87): un objeto de cientos de
            // miles de claves en la caché de 16 MiB (que
            // se analiza antes de reverificar la firma)
            // se ordenaba entero con el comparador
            // UTF-16 para escribir como mucho 8.192
            // bytes que luego se acotan a ≤512 o se
            // comparan con textos cortos. Pasado el
            // tope basta la llave: el campo sigue
            // presente y no casa con ningún valor
            // válido, como el texto truncado de r84.
            guard objeto.count <= 4096 else {
                presupuesto = 0
                salida += "{"
                return true
            }
            // Directo a la salida (r155-08.3),
            // como la lista: sin partes, sin
            // joined y sin concatenar clave y
            // valor en una cadena intermedia.
            salida += "{"
            var cuenta = 0
            // Orden UTF-16 (r59): el «<» de Swift reordenaba
            // una clave fuera del BMP tras una en U+E000+.
            // Primera sin ordenar todas
            // (r182-08.7): se ordenaban hasta
            // 4 096 claves antes de mirar si
            // el presupuesto daba para más
            // que la primera. La mínima sale
            // en una pasada; solo si queda
            // presupuesto se ordenan las
            // demás. Mismo orden y texto.
            if let primera = objeto.keys
                .min(by: antesUTF16) {
                guard escribirEntradaJSONOrg(
                    clave: primera, objeto: objeto,
                    profundidad: profundidad,
                    presupuesto: &presupuesto,
                    salida: &salida, cuenta: &cuenta)
                else { return false }
                if objeto.count > 1,
                   presupuesto > 0 {
                    // Sin dos arrays
                    // (r189-08.9): filter
                    // materializaba las claves y
                    // sorted las copiaba otra vez
                    // (hasta 4 096 por objeto).
                    // Se quita la primera de la
                    // lista y se ordena en el
                    // sitio; mismo orden y texto.
                    var claves = Array(objeto.keys)
                    // Sin desplazar (r204-08.10):
                    // remove(at:) desplazaba
                    // las claves tras la primera
                    // (hasta 4 096) y el for
                    // copiaba cada clave para
                    // escribirla. La última
                    // ocupa su sitio: el sort
                    // siguiente ordena igual
                    // (claves únicas, orden
                    // total UTF-16) y la copia
                    // solo entra al escribir.
                    // Mismo orden y texto.
                    if let indicePrimera = claves
                        .firstIndex(of: primera) {
                        claves[indicePrimera] =
                            claves[claves.count - 1]
                        claves.removeLast()
                    }
                    claves.sort(by: antesUTF16)
                    for indiceClave in claves.indices {
                        if presupuesto <= 0 { break }
                        guard escribirEntradaJSONOrg(
                            clave: claves[indiceClave],
                            objeto: objeto,
                            profundidad: profundidad,
                            presupuesto: &presupuesto,
                            salida: &salida,
                            cuenta: &cuenta)
                        else { return false }
                    }
                }
            }
            presupuesto -= 2 * cuenta + 1
            salida += "}"
            return true
        case is NSNull:
            presupuesto -= 4
            salida += "null"
            return true
        case let numero as NSNumber:
            // Tipo por byte (r151-08.4), sin
            // asignar el String del objCType.
            let tipo = KitsPnk.tipoJSON(numero)
            if tipo == 99 || tipo == 66 {  // c/B, r124-08.11
                // Valor una vez (r162-08.5): se
                // leía dos veces por número del
                // objeto/array serializado.
                let valorBool = numero.boolValue
                presupuesto -= valorBool ? 4 : 5
                salida += valorBool ? "true" : "false"
                return true
            }
            if tipo == 100 || tipo == 102  // d/f
                || (tipo == 81  // Q
                    && numero.uint64Value
                        > UInt64(Int64.max)) {
                let d = numero.doubleValue
                guard d.isFinite else { return false }
                let texto = textoDoubleJava(d)
                // numberToString recorta el «.0»
                // plano. Por bytes y sin copiar
                // (r195-08.7): hasSuffix/contains
                // por grafemas y String(dropLast)
                // por número serializado; el
                // texto Java es ASCII.
                let recorta = texto.utf8.suffix(2)
                        .elementsEqual([46, 48])
                    && !texto.utf8.contains(69)
                presupuesto -= texto.utf8.count
                    - (recorta ? 2 : 0)
                salida.append(contentsOf:
                    recorta ? texto.dropLast(2)
                            : texto[...])
                return true
            }
            // Texto una vez (r162-08.5):
            // stringValue se construía dos
            // veces por entero serializado.
            let textoNumero = numero.stringValue
            presupuesto -= textoNumero.utf8.count
            salida += textoNumero
            return true
        default:
            return false
        }
    }

    /// Una entrada clave:valor del
    /// objeto, directa a la salida
    /// (r182-08.7).
    private static func escribirEntradaJSONOrg(
        clave: String,
        objeto: [String: Any],
        profundidad: Int,
        presupuesto: inout Int,
        salida: inout String,
        cuenta: inout Int) -> Bool {
        if cuenta > 0 { salida += "," }
        guard escribirJSONOrg(
                clave, profundidad: profundidad + 1,
                presupuesto: &presupuesto,
                salida: &salida)
        else { return false }
        salida += ":"
        guard escribirJSONOrg(
                objeto[clave],
                profundidad: profundidad + 1,
                presupuesto: &presupuesto,
                salida: &salida)
        else { return false }
        cuenta += 1
        return true
    }

    /// Double.toString de Java desde la representación
    /// corta de Swift (mismos dígitos): plano entre
    /// 10^-3 y 10^7 con «.0» si es entero, y científico
    /// «d.dddE<exp>» fuera («1.0E7», «1.0E-4»), donde
    /// Swift escribe «10000000.0» y «0.0001».
    private static func textoDoubleJava(_ valor: Double)
        -> String {
        // Double.toString de los no finitos (un 1e999
        // firmado es Infinity en org.json): sin esto
        // salía «inf.0»/«nan.0».
        if valor.isNaN { return "NaN" }
        if valor.isInfinite {
            return valor > 0 ? "Infinity" : "-Infinity"
        }
        if valor == 0 {
            return valor.sign == .minus ? "-0.0" : "0.0"
        }
        // Todo por bytes (r195-08.1): signo,
        // corte «e», mantisa y exponente se
        // copiaban como String, digitos se
        // montaba como String y el resultado
        // se concatenaba por trozos, por
        // número del JSON serializado del
        // feed (hasta 5 000 entradas). La
        // descripción de Swift es ASCII
        // [-]d[.ddd][e[+-]exp]; mismo texto
        // Java, plano y científico.
        let texto = String(describing: valor)
        var negativo = false
        var digitos: [UInt8] = []
        digitos.reserveCapacity(20)
        var antesDelPunto = -1
        var enExponente = false
        var exponenteNegativo = false
        var exponente = 0
        for byte in texto.utf8 {
            if enExponente {
                if byte == 45 {
                    exponenteNegativo = true
                } else if byte >= 48, byte <= 57 {
                    exponente = exponente * 10
                        + Int(byte - 48)
                }
            } else if byte == 45 {
                negativo = true
            } else if byte == 101 {  // e
                enExponente = true
            } else if byte == 46 {  // .
                antesDelPunto = digitos.count
            } else {
                digitos.append(byte)
            }
        }
        var punto = (exponenteNegativo
                        ? -exponente : exponente)
            + (antesDelPunto >= 0
                ? antesDelPunto : digitos.count)
        var inicio = 0
        while inicio < digitos.count,
              digitos[inicio] == 48 {
            inicio += 1
            punto -= 1
        }
        var fin = digitos.count
        while fin - inicio > 1,
              digitos[fin - 1] == 48 {
            fin -= 1
        }
        let cuenta = fin - inicio
        var salida: [UInt8] = []
        salida.reserveCapacity(cuenta + 16)
        if negativo { salida.append(45) }
        if punto >= -2, punto <= 7 {
            if punto <= 0 {
                salida.append(contentsOf: [48, 46])
                salida.append(contentsOf:
                    repeatElement(48, count: -punto))
                salida.append(contentsOf:
                    digitos[inicio..<fin])
            } else if punto >= cuenta {
                salida.append(contentsOf:
                    digitos[inicio..<fin])
                salida.append(contentsOf:
                    repeatElement(48,
                                  count: punto - cuenta))
                salida.append(contentsOf: [46, 48])
            } else {
                salida.append(contentsOf:
                    digitos[inicio..<(inicio + punto)])
                salida.append(46)
                salida.append(contentsOf:
                    digitos[(inicio + punto)..<fin])
            }
        } else {
            salida.append(digitos[inicio])
            salida.append(46)
            if cuenta > 1 {
                salida.append(contentsOf:
                    digitos[(inicio + 1)..<fin])
            } else {
                salida.append(48)
            }
            salida.append(69)  // E
            salida.append(contentsOf:
                String(punto - 1).utf8)
        }
        return String(decoding: salida, as: UTF8.self)
    }

    /// Profundidad JSON acotada antes de parsear: la
    /// caché se parsea antes de reverificar la firma
    /// y un «[[[[» plantado recursaba (r56-31).
    private static func jsonAcotado(_ datos: Data) -> Bool {
        var profundidad = 0
        var enCadena = false
        var escape = false
        for byte in datos {
            if enCadena {
                if escape { escape = false }
                else if byte == 0x5C { escape = true }
                else if byte == 0x22 { enCadena = false }
            } else if byte == 0x22 { enCadena = true }
            else if byte == 0x5B || byte == 0x7B {
                profundidad += 1
                if profundidad > 128 { return false }
            } else if byte == 0x5D || byte == 0x7D {
                // r277 (08-1): cierres falsos antes
                // bajaban el contador bajo cero y
                // luego un «[[[[» profundo pasaba
                // la guarda y recursaba en
                // JSONSerialization; suelo en
                // cero, como el .pnc (r68).
                profundidad = max(0, profundidad - 1)
            }
        }
        return true
    }

    /// El feed acotado y parseado una vez
    /// (r153-08.1), para serial y analizar.
    /// `acotado` dice si pasó la guarda de
    /// profundidad: sin él, un feed profundo
    /// (ilegible en analizar) y uno ilegible
    /// pero llano (entradas del eval sin
    /// crudo) se confundían al pasar el
    /// objeto ya parseado.
    private static func objetoFeedDe(
        _ feed: Data) -> (objeto: [String: Any]?,
                          acotado: Bool) {
        guard jsonAcotado(feed) else {
            return (nil, false)
        }
        return (try? JSONSerialization
                    .jsonObject(with: feed)
                    as? [String: Any], true)
    }

    private static func serialDe(
        objetoFeed objeto: [String: Any]?) -> Int64 {
        guard let objeto else { return 0 }
        // extractFeedSerial: si «serial» está y no es
        // null manda él, aunque no se pueda leer (0, sin
        // caer a «version»); sin serial, «version».
        if let serial = objeto["serial"], !(serial is NSNull) {
            return enteroOptLong(serial) ?? 0
        }
        return enteroOptLong(objeto["version"]) ?? 0
    }

    /// Anti-rollback del original: serial positivo, nunca menor que el
    /// último aceptado, y fecha nunca anterior.
    private static func rechazoRollback(serial: Int64,
                                        generadoEl: String) -> String? {
        guard serial > 0 else {
            return "El serial del feed tiene que ser un entero positivo."
        }
        guard let fecha = instanteFeed(generadoEl) else {
            return "La fecha del feed no es válida."
        }
        guard let ultimoSerial = serialGuardado() else {
            return "El serial guardado del feed no es un entero: rechazado."
        }
        if serial < ultimoSerial {
            return "Feed anterior al ya aceptado (\(serial) < \(ultimoSerial)): rechazado."
        }
        // Fecha suelo presente pero no cadena o no fecha:
        // saltarla dejaba el suelo de fecha en nada con
        // solo tocar el tipo/texto guardado (r84). La que
        // esta app escribe siempre parsea (se validó
        // antes de guardarla).
        if preferencias.object(forKey: Clave.ultimaFecha)
                != nil {
            guard let ultimaFecha = cadenaEstricta(
                    Clave.ultimaFecha)
            else {
                return "La fecha guardada del feed no es válida: rechazado."
            }
            if !ultimaFecha.isEmpty {
                guard let anterior = instanteFeed(ultimaFecha)
                else {
                    return "La fecha guardada del feed no es válida: rechazado."
                }
                // Exacto en nanosegundos (r236-08.3):
                // como Date, dos fechas a 1 ns se
                // redondeaban al mismo Double y la
                // anterior pasaba por igual.
                if (fecha.dias, fecha.segundos, fecha.nanos)
                    < (anterior.dias, anterior.segundos,
                       anterior.nanos) {
                    return "Feed con fecha anterior al ya aceptado: rechazado."
                }
            }
        }
        return nil
    }

    /// Fecha del feed como OffsetDateTime.parse del
    /// original (ISO_OFFSET_DATE_TIME): segundos
    /// opcionales, fracción de 1 a 9 dígitos tras los
    /// segundos y offset Z, ±HH, ±HH:mm o ±HH:mm:ss.
    /// ISO8601DateFormatter exigía segundos y offset con
    /// dos puntos: un «2026-01-01T00:00Z» firmado se
    /// rechazaba entero como fecha no válida aquí y
    /// entraba allí. Calendario validado (nada de
    /// 30 de febrero ni hora 24), offset ≤ 18:00.
    // Interna para la nota del estado del feed
    // (r116-07.9): enseñaba en crudo las fechas
    // que esta gramática sí acepta.
    private static let diasPorMesFeed =
        [31, 28, 31, 30, 31, 30,
         31, 31, 30, 31, 30, 31]
    private static let nanosPorDigitoFraccion: [Int] = [
        1_000_000_000, 100_000_000, 10_000_000,
        1_000_000, 100_000, 10_000, 1_000, 100, 10, 1,
    ]

    static func fechaFeed(_ textoCrudo: String) -> Date? {
        instanteFeed(textoCrudo).map {
            Date(timeIntervalSince1970:
                Double($0.dias) * 86400
                    + Double($0.segundos)
                    + Double($0.nanos) / 1_000_000_000)
        }
    }

    /// El instante exacto de fechaFeed, en días,
    /// segundos del día UTC y nanosegundos: el
    /// anti-rollback compara sin el redondeo a
    /// Double de Date (r236-08.3).
    private static func instanteFeed(
        _ textoCrudo: String)
        -> (dias: Int, segundos: Int, nanos: Int)? {
        // Una fecha válida ocupa decenas de caracteres
        // (r85): la suelo guardada de megas se copiaba
        // a [UInt8] entera antes de rechazarla.
        // Tope por prefijo (r175-08.3):
        // utf8.count recorría entera una
        // fecha guardada/cabecera de megas
        // para rechazarla por larga; igual
        // el Retry-After de abajo.
        guard textoCrudo.utf8.prefix(129).count <= 128
        else { return nil }
        // trim() de Java antes, como al sincronizar allí.
        let texto = ModKits.recortarJava(textoCrudo)
        let c = Array(texto.utf8)
        func digitos(_ desde: Int, _ cuantos: Int) -> Int? {
            guard desde + cuantos <= c.count else { return nil }
            var valor = 0
            for i in desde..<(desde + cuantos) {
                guard (48...57).contains(Int(c[i])) else { return nil }
                valor = valor * 10 + Int(c[i] - 48)
            }
            return valor
        }
        func es(_ en: Int, _ byte: UInt8) -> Bool {
            en < c.count && c[en] == byte
        }
        // Año como EXCEEDS_PAD de ISO_LOCAL_DATE: sin
        // signo, 4 dígitos; con signo, 4 a 10 y el «+»
        // solo fuera de 0000–9999 («+10000-…» y
        // «-0001-…» valen allí y aquí el feed firmado
        // se rechazaba entero como fecha no válida).
        var base = 0
        var signoAno = 1
        var conSigno = false
        if es(0, 43) || es(0, 45) {                       // + -
            conSigno = true
            signoAno = c[0] == 43 ? 1 : -1
            base = 1
        }
        var digitosAno = 0
        while base + digitosAno < c.count,
              (48...57).contains(Int(c[base + digitosAno])) {
            digitosAno += 1
        }
        guard conSigno ? (4...10).contains(digitosAno)
                       : digitosAno == 4,
              let anoCrudo = digitos(base, digitosAno),
              anoCrudo <= 999_999_999,
              !(conSigno && signoAno > 0 && anoCrudo <= 9999)
        else { return nil }
        let ano = signoAno * anoCrudo
        base += digitosAno
        guard c.count >= base + 13,
              es(base, 45),                                // -
              let mes = digitos(base + 1, 2), es(base + 3, 45),
              let dia = digitos(base + 4, 2),
              es(base + 6, 84) || es(base + 6, 116),       // T/t
              let hora = digitos(base + 7, 2), es(base + 9, 58),
              let minuto = digitos(base + 10, 2)
        else { return nil }
        var i = base + 12
        var segundo = 0
        var nanos = 0
        if es(i, 58) {                                     // :ss
            guard let s = digitos(i + 1, 2) else { return nil }
            segundo = s
            i += 3
            if es(i, 46) {                                 // .fff
                var digitosFraccion = 0
                var valor = 0
                var j = i + 1
                while j < c.count, (48...57).contains(Int(c[j])) {
                    digitosFraccion += 1
                    guard digitosFraccion <= 9 else { return nil }
                    valor = valor * 10 + Int(c[j] - 48)
                    j += 1
                }
                guard digitosFraccion >= 1 else { return nil }
                // Nanosegundos exactos por tabla
                // (r236-08.3): la fracción como
                // Double perdía el último dígito
                // al sumarse al epoch.
                nanos = valor
                    * Self.nanosPorDigitoFraccion[
                        digitosFraccion]
                i = j
            }
        }
        // ISO_OFFSET_DATE_TIME es parseCaseInsensitive
        // y su offset parseLenient: «t»/«z» minúsculas
        // y offset sin dos puntos (+0100, +010000)
        // valen allí; aquí el feed entero se rechazaba
        // como fecha no válida.
        var offsetSegundos = 0
        if es(i, 90) || es(i, 122) {                       // Z/z
            i += 1
        } else if es(i, 43) || es(i, 45) {                 // + -
            let signo = c[i] == 43 ? 1 : -1
            guard let oh = digitos(i + 1, 2) else { return nil }
            i += 3
            var om = 0, os = 0
            if es(i, 58) {
                guard let m = digitos(i + 1, 2) else { return nil }
                om = m
                i += 3
                if es(i, 58) {
                    guard let s = digitos(i + 1, 2) else { return nil }
                    os = s
                    i += 3
                }
            } else if let m = digitos(i, 2) {
                om = m
                i += 2
                if let s = digitos(i, 2) {
                    os = s
                    i += 2
                }
            }
            guard om <= 59, os <= 59 else { return nil }
            offsetSegundos = signo * (oh * 3600 + om * 60 + os)
            guard abs(offsetSegundos) <= 18 * 3600 else { return nil }
        } else {
            return nil
        }
        guard i == c.count,
              (1...12).contains(mes), hora <= 23,
              minuto <= 59, segundo <= 59
        else { return nil }
        let bisiesto = ano % 4 == 0 && (ano % 100 != 0 || ano % 400 == 0)
        // Sin array literal (r193-08.10),
        // como HoraConsola: se construía
        // en cada fechaFeed. Febrero
        // manda con bisiesto.
        let diasMes = mes == 2
            ? (bisiesto ? 29 : 28)
            : Self.diasPorMesFeed[mes - 1]
        guard dia >= 1, dia <= diasMes else { return nil }
        // Días desde 1970-01-01 (algoritmo civil de
        // Hinnant), sin depender del calendario local.
        let y = mes <= 2 ? ano - 1 : ano
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (mes + 9) % 12
        let doy = (153 * mp + 2) / 5 + dia - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        var dias = era * 146097 + doe - 719468
        var segundos = hora * 3600 + minuto * 60
            + segundo - offsetSegundos
        // Segundos del día UTC en 0..<86400, para
        // que la tupla compare en orden.
        while segundos < 0 {
            segundos += 86400
            dias -= 1
        }
        while segundos >= 86400 {
            segundos -= 86400
            dias += 1
        }
        return (dias, segundos, nanos)
    }

    /// Campo de máquina con trim() de Java sin que
    /// el blanco inicial se coma el tope ni copiar
    /// megas al recortar (r112-08.11, compartido
    /// en r113-08.13/14): blanco <= U+0020 fuera
    /// primero, tope de bytes después.
    private static func campoMaquina(_ texto: String,
                                     maximo: Int) -> String {
        guard maximo > 0 else { return "" }
        // Identidad primero (r181-08.5): se
        // reconstruía cada campo escalar a
        // escalar y recortarJava lo copiaba
        // otra vez, por campo y entrada del
        // feed (5 000), también cuando el
        // campo ya venía recortado y dentro
        // del tope, que es lo normal. Sin
        // blanco Java en los bordes y dentro
        // del tope es el mismo texto.
        if let primero = texto.unicodeScalars.first,
           let ultimo = texto.unicodeScalars.last,
           primero.value > 0x20, ultimo.value > 0x20,
           (maximo == Int.max
               || texto.utf8.prefix(maximo + 1).count
                   <= maximo) {
            // r205-08.4: maximo+1 desbordaba
            // con Int.max.
            return texto
        }
        // Por tramos: inicio tras el blanco
        // inicial y fin al llegar al tope de
        // bytes, contando escalares sin
        // anexarlos; el recorte final mueve
        // el fin. Mismo campo resultante,
        // copiado una sola vez al salir.
        let escalares = texto.unicodeScalars
        var inicio = escalares.startIndex
        while inicio < escalares.endIndex,
              escalares[inicio].value <= 0x20 {
            inicio = escalares.index(after: inicio)
        }
        var fin = inicio
        var bytes = 0
        while fin < escalares.endIndex {
            let escalar = escalares[fin]
            // Coste por rango, sin asignar una
            // cadena por escalar (r148-08.6).
            let coste = escalar.value < 0x80 ? 1
                : escalar.value < 0x800 ? 2
                : escalar.value < 0x10000 ? 3 : 4
            guard bytes + coste <= maximo else { break }
            bytes += coste
            fin = escalares.index(after: fin)
        }
        while fin > inicio {
            let previo = escalares.index(before: fin)
            guard escalares[previo].value <= 0x20
            else { break }
            fin = previo
        }
        return String(texto[inicio..<fin])
    }

    /// `objetoEvaluacion` ya parseado y con la
    /// guarda de profundidad pasada (r95):
    /// sincronizar lo parseaba para juzgar
    /// firma/serial y aquí se volvía a
    /// acotar y parsear entero (hasta
    /// 16 MiB) para lo mismo.
    private static func analizar(
        feed: Data, evaluacion: Data,
        serial: Int64,
        objetoEvaluacion: [String: Any]? = nil,
        // Feed ya acotado/parseado por quien
        // llama (r153-08.1), como
        // objetoEvaluacion: doble opcional
        // porque «parseado y salió nil» no es
        // «no parseado». feedAcotado es el
        // veredicto de jsonAcotado(feed) de
        // ese parseo.
        objetoFeed: [String: Any]?? = nil,
        feedAcotado: Bool? = nil
    ) -> Instantanea {
        let objetoParseado: [String: Any]?
        if let objetoEvaluacion {
            objetoParseado = objetoEvaluacion
        } else if jsonAcotado(evaluacion) {
            objetoParseado = try? JSONSerialization
                .jsonObject(with: evaluacion)
                as? [String: Any]
        } else {
            objetoParseado = nil
        }
        guard feedAcotado ?? jsonAcotado(feed),
              let objeto = objetoParseado else {
            return Instantanea(firmaVerificada: false, canal: "",
                               generadoEl: "", serial: serial, entradas: [],
                               error: "Respuesta del verificador ilegible.")
        }
        // El kit crudo del feed firmado, como
        // parseSnapshot: el eval puede no traer size ni
        // min_app_version y salen del kit (con tamano 0
        // la descarga saltaba el chequeo de tamaño).
        // Solo el de los títulos que van a ser entrada
        // (los primeros 5.000 válidos y únicos del eval,
        // el mismo tope de abajo): en 16 MiB caben
        // ~524.000 kits mínimos y el mapa entero retenía
        // medio millón de claves/diccionarios al abrir
        // Ajustes, antes incluso de reverificar la firma
        // de la caché guardada (r83).
        // title_id objeto/array no se serializa (r86):
        // su texto JSON empieza por «{»/«[» y nunca
        // es hex16 ni «fixes», pero `textoOpt` lo
        // serializaba con presupuesto de 8.192 por
        // fila en los dos bucles sin tope de filas
        // de abajo (cientos de miles en la caché
        // antes de reverificar la firma, la clase
        // de r84 en el campo que faltaba). Cadena y
        // número sí, como optString.
        func tituloOpt(_ valor: Any?) -> String? {
            if valor is [Any] || valor is [String: Any] {
                return nil
            }
            return textoOpt(valor)
        }
        var titulosEntrada: Set<String> = []
        // Una sola pasada por entries (r93): la
        // primera recogía títulos y la segunda
        // re-escaneaba las cientos de miles de
        // filas del eval (16 MiB) repitiendo
        // tituloOpt/recorte/esFixes/uppercased por
        // fila para quedarse con los mismos
        // primeros 5.000 válidos únicos. Se guardan
        // esos (≤5.000 referencias) y la segunda
        // pasada va sobre ellos. Sin compactMap
        // ansioso (r89) y esTitleID solo con 16
        // bytes: su count de grafemas recorría
        // entero un title_id de megas por fila.
        var validos: [(clave: String, tid: String,
                       elemento: [String: Any])] = []
        // Reserva acotada (r183-08.7):
        // válidos/títulos/entradas
        // crecían realojando y copiando
        // hasta 5 000 por análisis del
        // feed. Mismas entradas.
        let entradasCrudas =
            objeto["entries"] as? [Any] ?? []
        validos.reserveCapacity(
            min(5000, entradasCrudas.count))
        titulosEntrada.reserveCapacity(
            min(5000, entradasCrudas.count))
        // Por índices (r202-08.9): el for
        // copiaba cada entrada cruda
        // (cientos de miles en la caché
        // sin reverificar) para juzgarla;
        // la copia solo entra si vale.
        for indice in entradasCrudas.indices {
            guard let elemento = entradasCrudas[indice]
                    as? [String: Any],
                  let tid = tituloOpt(elemento["title_id"])
                    .map(ModKits.recortarJava), !tid.isEmpty
            else { continue }
            let esDeFixes = esFixes(tid)
            // Tope por prefijo (r175-08.1):
            // utf8.count recorría entero un
            // title_id de megas por fila del
            // feed/eval artesanal (cientos de
            // miles) para mirar si era hex16;
            // igual en el crudo de respaldo.
            guard esDeFixes
                    || (tid.utf8.prefix(17).count == 16
                        && FormatoPncV2.esTitleID(tid))
            else { continue }
            let clave = esDeFixes ? "fixes"
                : mayusculasASCII(tid)
            guard titulosEntrada.insert(clave).inserted
            else { continue }
            validos.append((clave, tid, elemento))
            if validos.count >= 5000 { break }
        }
        var crudoPorTitulo: [String: [String: Any]] = [:]
        crudoPorTitulo.reserveCapacity(
            validos.count)
        // Sin títulos buscados no se parsea el feed
        // (r92): 16 MiB de JSON se materializaban
        // para un mapa que nadie podía usar.
        if !titulosEntrada.isEmpty,
           // El ya parseado si vino (r153-08.1);
           // si vino nil parseado, no se reparsea
           // para volver a fallar igual.
           let objetoFeed = objetoFeed
               ?? (try? JSONSerialization
                       .jsonObject(with: feed)
                       as? [String: Any]),
           let kits = objetoFeed["kits"] as? [Any] {
            // optJSONArray + optJSONObject del original:
            // un elemento que no es objeto se salta, no
            // tumba el array entero (con el cast a
            // [[String: Any]] un número entre los kits
            // perdía todos los crudos de respaldo).
            // Por índices (r202-08.10): el
            // for copiaba cada kit crudo
            // (cientos de miles) para leer
            // su title_id; la copia solo
            // entra si es el buscado.
            for indice in kits.indices {
                guard let kit = kits[indice]
                        as? [String: Any]
                else { continue }
                // trim() de Java, como parseSnapshot: un
                // title_id con salto vale allí y el crudo
                // no casaba aquí; con NBSP, al revés.
                guard let tid = tituloOpt(kit["title_id"])
                        .map(ModKits.recortarJava),
                      !tid.isEmpty else { continue }
                // Sin subir megas (r90): la clave solo
                // puede casar con «fixes» o un hex16
                // ya validado, y uppercased() copiaba
                // entero un title_id enorme de cada
                // kit (cientos de miles en 16 MiB)
                // antes de mirar si estaba buscado;
                // 64 bytes cubren hasta la ligadura
                // que se expande a hex16.
                let esDeFixesKit = esFixes(tid)
                // Solo hex16 y plegado ASCII
                // (r124-08.17): uppercased() expandía
                // una ligadura y fabricaba el title ID
                // de otro juego para el crudo.
                guard esDeFixesKit
                        || tid.utf8.prefix(17).count == 16
                else { continue }
                let claveCrudo = esDeFixesKit
                    ? "fixes" : mayusculasASCII(tid)
                // El primero manda, como en las
                // entradas (r86): con el título
                // repetido en el feed, el crudo de
                // respaldo (tamaño/versión mínima)
                // salía del último kit y la entrada
                // del primero.
                // Retirar al encontrar (r161-08.5):
                // contains + lectura + escritura
                // hasheaban la clave tres veces por
                // kit candidato (cientos de miles);
                // el primero manda igual porque el
                // título ya no está buscado.
                if titulosEntrada.remove(claveCrudo)
                    != nil {
                    crudoPorTitulo[claveCrudo] = kit
                    // Completo, fuera (r92): el bucle
                    // seguía hasta el último de los
                    // ~524.000 kits mínimos aunque los
                    // ≤5.000 buscados ya estuvieran
                    // (el primero manda, ya guardado).
                    if titulosEntrada.isEmpty { break }
                }
            }
        }
        // Campo de máquina recortado sin que el blanco
        // inicial se coma el tope ni copiar megas al
        // recortar (r112-08.11): la URL con espacios
        // delante se truncaba a 2.048 antes de
        // recortar y moría inválida, y sha256/action/
        // generated_at se recortaban enteros antes de
        // acotar. Blanco de trim() de Java (<= U+0020)
        // fuera primero, tope después.
        func maquina(_ texto: String, maximo: Int)
            -> String {
            campoMaquina(texto, maximo: maximo)
        }
        func textoNoVacio(_ valor: Any?) -> String? {
            // optNullable: número/booleano cuenta como
            // presente con su texto, vacío no. Solo
            // espacios tampoco (r108-07.1): una
            // versionMinimaApp « » salía «necesita la
            // app   o más nueva».
            // Sin copiar (r153-08.7):
            // trimmingCharacters copiaba el
            // campo entero (min_app_version de
            // megas en la caché sin reverificar,
            // por entrada) para mirar si queda
            // algo; queda algo si algún escalar
            // no es blanco, que es lo mismo que
            // el recorte no vacío.
            // Conjunto una vez (r183-08.8):
            // CharacterSet se reconstruía
            // por escalar de un campo de
            // solo blancos de megas, por
            // entrada. Mismo veredicto.
            guard let texto = textoOpt(valor),
                  texto.unicodeScalars.contains(where: {
                      !KitsPnk.esBlancoSaneado($0.value)
                  })
            else { return nil }
            return texto
        }
        // Blanco inicial fuera antes del tope
        // (r110-07.5): acotar y después recortar
        // dejaba el nombre vacío (caía al title ID) o
        // la versión mínima en «» con espacios delante
        // que se comían los 64/128 bytes.
        func limpio(_ texto: String, maximo: Int)
            -> String {
            var salida = ""
            var bytes = 0
            var empezado = false
            var marcasSeguidas = 0
            var puntuacionSeguida = 0  // r128-08.19: contador propio
            var modificadorasSeguidas = 0  // r128-08.20: contador propio
            var numerosSeguidos = 0  // r127-08.19: contador propio, no compartido
            for escalar in texto.unicodeScalars {
                // Tope lleno, fuera (r136-08.11),
                // como textoFicha: los invisibles
                // de detrás se recorrían enteros
                // sin poder añadir ya nada.
                if bytes >= maximo { break }
                // Categoría una vez por escalar
                // (r150-08.1), como textoFicha:
                // hasta cuatro consultas por
                // escalar en campos de megas de
                // invisibles por entrada del feed.
                let categoria =
                    escalar.properties.generalCategory
                if !empezado {
                    // Controles iniciales también
                    // (r113-08.11): se volvían espacios
                    // al sanear y se recortaban, pero
                    // antes se comían el tope y el
                    // texto de detrás salía vacío.
                    // Cf/uso privado/sin asignar/
                    // marca inicial tampoco
                    // (r116-08.11), como textoFicha:
                    // se comían el tope y el nombre
                    // salía vacío.
                    if KitsPnk.esBlancoSaneado(escalar.value)
                    // Como textoFicha
                    // (r118-08.11): los que el
                    // saneado vuelve espacio
                    // no se comen el tope.
                    || [0x2028, 0x2029, 0x115F,
                        0x1160, 0x3164, 0xFFA0,
                        0x034F, 0x17B4, 0x17B5,
                        // Blancos que no son
                        // blanco (r120-08.12),
                        // como textoFicha.
                        0x2800, 0xFFFC,
                        0x2420, 0x2422, 0x2423,
                        0x2400, 0x2401, 0x2402,
                        0x2403, 0x2404, 0x2405,
                        0x2406, 0x2407, 0x2408,
                        0x2409, 0x240A, 0x240B,
                        0x240C, 0x240D, 0x240E,
                        0x240F, 0x2410, 0x2411,
                        0x2412, 0x2413, 0x2414,
                        0x2415, 0x2416, 0x2417,
                        0x2418, 0x2419, 0x241A,
                        0x241B, 0x241C, 0x241D,
                        0x241E, 0x241F, 0x2421,
                        0x2424, 0x2425, 0x2426]  // r122-08.11: resto de dibujos de control
                        .contains(escalar.value)
                        || escalar.value < 0x20
                        || (0x7f...0x9f).contains(
                            escalar.value)
                        || [.format, .privateUse,
                            .unassigned,
                            .nonspacingMark,
                            .spacingMark,
                            .enclosingMark,
                            // Modificadoras y
                            // regionales abriendo
                            // tampoco empiezan el
                            // texto (r123-08.19),
                            // gemelo de las marcas
                            // iniciales: un nombre de
                            // solo banderas/modificadoras
                            // no caía al title ID.
                            .modifierLetter,
                            .modifierSymbol,
                            // Puntuación/símbolos
                            // abriendo tampoco
                            // empiezan (r124-08.19).
                            .connectorPunctuation,
                            .dashPunctuation,
                            .openPunctuation,
                            .closePunctuation,
                            .initialPunctuation,
                            .finalPunctuation,
                            .otherPunctuation,
                            .mathSymbol,
                            .currencySymbol,
                            .otherSymbol]
                            .contains(categoria)
                        || (0x1F1E6...0x1F1FF)
                            .contains(escalar.value) {
                        continue
                    }
                    empezado = true
                }
                // Invisibles internos tampoco se
                // comen el tope (r117-08.11), como
                // textoFicha: un solo espacio y el
                // texto de detrás entra.
                // Blancos repetidos
                // (r119-08.11), como
                // textoFicha. Y marcas
                // combinadas repetidas
                // (r120-08.11): más de
                // cuatro seguidas fuera,
                // sin comerse el tope.
                // Modificadoras repetidas
                // tampoco (r121-08.12),
                // como textoFicha.
                // Regionales repetidos
                // tampoco (r122-08.12),
                // como textoFicha.
                // Contadores propios por categoría
                // (r128-08.19, r128-08.20), gemelo
                // del de números de r127-08.19:
                // marcas, puntuación/símbolos y
                // modificadoras/regionales compartían
                // marcasSeguidas y una categoría
                // gastaba el cupo de 4 de la
                // siguiente («Kit!!!!» + acentos
                // combinados, «Kʰʰʰʰ!!!!»).
                if (0x1F1E6...0x1F1FF)
                        .contains(escalar.value)
                    || [.modifierLetter,
                        .modifierSymbol].contains(
                            categoria) {
                    modificadorasSeguidas += 1
                    marcasSeguidas = 0
                    puntuacionSeguida = 0
                    numerosSeguidos = 0
                    if modificadorasSeguidas > 4 {
                        continue
                    }
                } else if [.nonspacingMark,
                           .spacingMark,
                           .enclosingMark].contains(
                               categoria) {
                    marcasSeguidas += 1
                    puntuacionSeguida = 0
                    modificadorasSeguidas = 0
                    numerosSeguidos = 0
                    if marcasSeguidas > 4 {
                        continue
                    }
                } else if [.connectorPunctuation,
                           .dashPunctuation,
                           .openPunctuation,
                           .closePunctuation,
                           .initialPunctuation,
                           .finalPunctuation,
                           .otherPunctuation,
                           .mathSymbol, .currencySymbol,
                           .otherSymbol].contains(
                               categoria) {
                    puntuacionSeguida += 1
                    marcasSeguidas = 0
                    modificadorasSeguidas = 0
                    numerosSeguidos = 0
                    if puntuacionSeguida > 4 {
                        continue
                    }
                } else if [.decimalNumber,
                           .letterNumber,
                           .otherNumber].contains(
                            categoria) {
                    // Números repetidos tampoco
                    // (r126-08.19), gemelo de
                    // r125-08.18: «K» + 128 «1»
                    // se comían el tope; ocho
                    // dejan pasar una fecha
                    // 20261229 entera. Contador
                    // propio (r127-08.19): compartido
                    // con la puntuación, «Kit!!!!» +
                    // la fecha perdía dígitos y tras
                    // ocho dígitos caía la
                    // puntuación siguiente.
                    numerosSeguidos += 1
                    marcasSeguidas = 0
                    puntuacionSeguida = 0
                    modificadorasSeguidas = 0
                    if numerosSeguidos > 8 {
                        continue
                    }
                } else {
                    marcasSeguidas = 0
                    puntuacionSeguida = 0
                    modificadorasSeguidas = 0
                    numerosSeguidos = 0
                }
                let invisible = escalar.value < 0x20
                    || KitsPnk.esBlancoSaneado(escalar.value)
                    || (0x7f...0x9f).contains(
                        escalar.value)
                    || [0x2028, 0x2029, 0x115F,
                        0x1160, 0x3164, 0xFFA0,
                        0x034F, 0x17B4, 0x17B5,
                        0x2800, 0xFFFC,
                        0x2420, 0x2422, 0x2423,
                        0x2400, 0x2401, 0x2402,
                        0x2403, 0x2404, 0x2405,
                        0x2406, 0x2407, 0x2408,
                        0x2409, 0x240A, 0x240B,
                        0x240C, 0x240D, 0x240E,
                        0x240F, 0x2410, 0x2411,
                        0x2412, 0x2413, 0x2414,
                        0x2415, 0x2416, 0x2417,
                        0x2418, 0x2419, 0x241A,
                        0x241B, 0x241C, 0x241D,
                        0x241E, 0x241F, 0x2421,
                        0x2424, 0x2425, 0x2426]  // r122-08.11: resto de dibujos de control
                        .contains(escalar.value)
                    || (0xfe00...0xfe0f).contains(
                        escalar.value)
                    || (0xe0100...0xe01ef).contains(
                        escalar.value)
                    || (0xe0020...0xe007f).contains(
                        escalar.value)
                    || [.format, .privateUse,
                        .unassigned].contains(
                        categoria)
                    || (salida.unicodeScalars.last
                            == " "
                        && [.nonspacingMark,
                            .spacingMark,
                            .enclosingMark].contains(
                            categoria))
                if invisible {
                    if salida.unicodeScalars.last
                            != " ",
                       bytes + 1 <= maximo {
                        bytes += 1
                        salida.unicodeScalars
                            .append(" ")
                    }
                    continue
                }
                let coste = escalar.value < 0x80 ? 1
                    : escalar.value < 0x800 ? 2
                    : escalar.value < 0x10000 ? 3 : 4
                guard bytes + coste <= maximo else { break }
                bytes += coste
                salida.unicodeScalars.append(escalar)
            }
            // Uso privado/sin asignar fuera
            // (r114-08.15): un nombre de solo U+E000
            // se pintaba con el glifo que la fuente
            // le diera en la fila y el diálogo, y no
            // caía al title ID por no estar vacío.
            // Formato Cf y marca inicial también
            // (r115-08.11), como en textoFicha:
            // U+13430 dentro o un acento abriendo el
            // nombre lo leían como otro.
            var seguro = ""
            // Bandera en vez de recortar lo
            // acumulado por marca (r149-08.2),
            // como textoFicha (r137-08.12):
            // trimmingCharacters copiaba y
            // escaneaba seguro en cada marca
            // combinada, por campo y entrada del
            // feed. Equivale a que lo recortado
            // no quede vacío: solo cuentan los
            // escalares que no son blanco, y los
            // que se vuelven espacio no cuentan.
            var seguroTieneTexto = false
            for escalar in textoSeguroAcotado(
                    salida, maximo: maximo)
                .unicodeScalars {
                switch escalar.properties
                    .generalCategory {
                case .privateUse, .unassigned, .format:
                    seguro.unicodeScalars.append(
                        Unicode.Scalar(UInt8(0x20)))
                case .nonspacingMark, .spacingMark,
                     .enclosingMark
                    where !seguroTieneTexto:
                    seguro.unicodeScalars.append(
                        Unicode.Scalar(UInt8(0x20)))
                default:
                    seguro.unicodeScalars.append(escalar)
                    if !KitsPnk.esBlancoSaneado(escalar.value) {
                        seguroTieneTexto = true
                    }
                }
            }
            // Sin copia sin blanco en los bordes
            // (r177-08.9): trimmingCharacters copiaba
            // el campo saneado por entrada del feed
            // (5 000, varios campos) también sin
            // nada que recortar, lo normal.
            // El conjunto ya montado
            // (r183-08.8), como textoFicha.
            if let primero = seguro.unicodeScalars.first,
               let ultimo = seguro.unicodeScalars.last,
               !KitsPnk.esBlancoSaneado(primero.value),
               !KitsPnk.esBlancoSaneado(ultimo.value) {
                return seguro
            }
            // Conjunto ya montado (r195-08.5).
            return seguro.trimmingCharacters(
                in: FeedKits.blancosFeed)
        }
        var entradas: [Entrada] = []
        entradas.reserveCapacity(validos.count)
        // Sobre los válidos de la primera pasada
        // (r93), en el mismo orden y con la primera
        // de cada título mandando.
        // Por índices (r196-08.7): el
        // for copiaba la tupla y retenía
        // el diccionario de cada válido
        // (hasta 5 000) para leerlos.
        for indiceValido in validos.indices {
            let clave = validos[indiceValido].clave
            let elemento = validos[indiceValido].elemento
            // Fuera de 0…2 no es un nivel que esta app
            // sepa enseñar ni juzgar: como sin firmar,
            // que es el lado que pide el sí.
            // Tier vacío o solo espacio/tab es ausente
            // (r227-08.1): nivelConfianza dejaba mandar
            // al tier_level y un «» con 0 salía oficial,
            // mientras sin tier era «unsigned» y pedía
            // el sí. Vacío no concede más que ausente.
            let nivelCrudo = KitsPnk.nivelConfianza(
                texto: textoOpt(elemento["tier"])
                    .flatMap { tier in
                        tier.utf8.allSatisfy {
                            $0 == 32 || $0 == 9
                        } ? nil : tier
                    } ?? "unsigned",
                nivel: KitsPnk.enteroJSON(
                    elemento["tier_level"])
                    .map { Int(clamping: $0) })
            let crudo = crudoPorTitulo[clave]
            // optLong("size", optLong("size_bytes")) del
            // eval y, si sale 0, del kit crudo; y
            // min_app_version vacío es ausente
            // (optNullable) y también cae al crudo.
            var tamano = max(0, enteroOptLong(elemento["size"])
                ?? enteroOptLong(elemento["size_bytes"]) ?? 0)
            if tamano == 0, let crudo {
                tamano = max(0, enteroOptLong(crudo["size"])
                    ?? enteroOptLong(crudo["size_bytes"]) ?? 0)
            }
            let versionMinima = textoNoVacio(
                elemento["min_app_version"])
                ?? crudo.flatMap {
                    textoNoVacio($0["min_app_version"])
                }
            // Nombre/versión se pintan (lista y diálogo
            // de kit sin firmar): sin sanear, un U+202E
            // los disfrazaba, y prefix(n) conserva entero
            // un grafema de marcas de 200 KB (gemelo
            // r54-ui en el feed, r55). La URL y la acción
            // son de máquina: solo tope de bytes.
            // Nombre vacío o solo controles/espacios tras
            // sanear cae al title ID (r108-07.1), como
            // cuando falta: la fila y los diálogos salían
            // sin nombre (««», kit X»).
            // Recortados (r109-07.3): «kit_version» de
            // solo espacios no es isEmpty y salía
            // «kit    · oficial»; el nombre con
            // espacios alrededor, ««  Kit  »».
            let nombreSaneado = limpio(
                textoOpt(elemento["name"]) ?? "",
                maximo: 128)
            // El title ID normalizado, no el crudo
            // (r114-08.17): un «fixe\u{17F}» o un hex en
            // minúsculas salía tal cual de nombre
            // cuando el feed no traía nombre.
            let nombre = nombreSaneado.isEmpty
                ? clave : nombreSaneado
            entradas.append(Entrada(
                titleID: clave,
                nombre: nombre,
                version: limpio(
                    textoOpt(elemento["kit_version"]) ?? "",
                    maximo: 64),
                urlDescarga: maquina(
                    textoOpt(elemento["download_url"]) ?? "",
                    maximo: 2048),
                // Acotado a 65 (r56): era el único campo
                // de máquina sin tope de r55 y se guardaba
                // entero (megabytes) y se bajaba a
                // minúsculas en cada clave; 65 sigue sin
                // pasar esHex64, no fabrica un válido.
                // Recortada como la URL/title_id
                // (r111-08.13): con un espacio alrededor
                // la huella salía inválida y el botón
                // moría pese a venir en el feed firmado.
                // Sin bajar la ya minúscula ASCII
                // (r178-08.7): lowercased copiaba
                // la huella por fila del feed
                // (hasta 5 000), también en
                // minúsculas, lo normal.
                sha256: {
                    let huella = maquina(
                        textoOpt(elemento["sha256"]) ?? "",
                        maximo: 65)
                    return huella.utf8.allSatisfy({
                        $0 < 128 && !(65...90).contains($0)
                    }) ? huella : huella.lowercased()
                }(),
                tamano: tamano,
                usable: KitsPnk.esBoolJSON(
                    elemento["usable"], true),
                versionMinimaApp: versionMinima.flatMap {
                    let limpia = limpio($0, maximo: 64)
                    return limpia.isEmpty ? nil : limpia
                },
                nivelConfianza: (0...2).contains(nivelCrudo)
                    ? nivelCrudo : 2,
                accion: maquina(
                    textoOpt(elemento["action"]) ?? "",
                    maximo: 64),
                versionInstalada:
                    textoOpt(elemento["installed_version"])
                    .map { limpio($0, maximo: 64) }
                    .flatMap { $0.isEmpty ? nil : $0 }))
            if entradas.count >= 5000 { break }
        }
        return Instantanea(
            firmaVerificada: KitsPnk.esBoolJSON(
                objeto["signature_verified"], true),
            canal: limpio(
                textoOpt(objeto["channel"]) ?? "",
                maximo: 64),
            generadoEl: maquina(
                textoOpt(objeto["generated_at"]) ?? "",
                maximo: 64),
            // Sin repetidos ya (r155-08.2):
            // titleID es la clave única de la
            // primera pasada (titulosEntrada),
            // así que sinDuplicados solo
            // copiaba las 5 000 entradas y
            // hasheaba sus title ID otra vez.
            serial: serial, entradas: entradas,
            // Solo espacios/controles no es un error
            // que enseñar (r111-08.14): suprimía la
            // nota de «sin kits» y dejaba una nota en
            // blanco sobre la lista vacía. Con limpio
            // (r113-08.11): acotar a 512 y recortar
            // después dejaba el error vacío si el
            // blanco inicial se comía el tope y la
            // nota decía «sin kits» en vez del motivo.
            error: textoOpt(objeto["error"])
                .map { limpio($0, maximo: 512) }
                .flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Claves raíz del bundle + delegaciones/revocaciones bajadas, al
    /// verificador. Sin claves raíz todo kit queda tier 2, como antes.
    /// Devuelve el resultado: quien verifica o instala tiene
    /// que mirarlo, no descartarlo.
    /// Guarda como suelo los seriales que el verificador
    /// aceptó (`delegations_serial`/`revocations_serial` de
    /// la respuesta de fijarConfianza), sin bajar nunca el
    /// suelo ya guardado. Un serial ausente o ilegible no
    /// toca el suelo: no se inventa un anti-rollback.
    /// Devuelve si los dos seriales quedaron
    /// persistidos (r244-08.3): un serial ausente o
    /// ilegible en la respuesta, o la escritura de
    /// disco fallida, se tragaban y la búsqueda se
    /// aceptaba con el suelo anti-rollback sin
    /// guardar. Quien reaplica la guardada lo
    /// reintenta en cada juicio y puede ignorarlo;
    /// quien acepta un feed nuevo, no.
    @discardableResult
    private static func persistirSerialesConfianza(
        desde resultado: KitsPnk.Resultado) -> Bool {
        guard resultado.esCorrecto,
              let datos = resultado.json.data(using: .utf8),
              jsonAcotado(datos),
              let objeto = try? JSONSerialization
                  .jsonObject(with: datos) as? [String: Any]
        else { return false }
        var completo = true
        for (campo, clave) in [
            ("delegations_serial",
             Clave.ultimoSerialDelegaciones),
            ("revocations_serial",
             Clave.ultimoSerialRevocaciones),
        ] {
            guard let serial = KitsPnk.enteroJSON(objeto[campo]),
                  serial >= 0,
                  // Suelo presente pero ilegible: no se
                  // sobrescribe con el nuevo (r103-08.13);
                  // taparlo dejaba reaplicar confianza por
                  // debajo de un suelo que no se juzgó.
                  let guardado = serialGuardado(clave)
            else {
                completo = false
                continue
            }
            preferencias.set(
                max(guardado, serial), forKey: clave)
        }
        return guardarSuelosEnDisco() && completo
    }

    /// Suelos anti-rollback persistidos (r102-08.3):
    /// el parámetro min_serial del original dejaba de
    /// valer 0 solo dentro del proceso (MEMORIA en
    /// trust.rs); entre sesiones no había suelo. Un
    /// suelo presente pero ilegible no es «sin suelo»:
    /// nil, y no se aplica ni se juzga candidata
    /// alguna, igual que el serial del feed ilegible
    /// rechaza.
    private static func suelosConfianza() -> (Int64, Int64)? {
        guard let delegaciones = serialGuardado(
                  Clave.ultimoSerialDelegaciones),
              let revocaciones = serialGuardado(
                  Clave.ultimoSerialRevocaciones),
              delegaciones >= 0, revocaciones >= 0
        else { return nil }
        return (delegaciones, revocaciones)
    }

    private static func raizConfianza() -> Data? {
        // Acotada (r219-08.3): era la única
        // lectura entera sin tope de kits; el
        // archivo real mide 201 bytes y Rust
        // rechaza más de 64 claves, pero eso era
        // tras cargar y pasar por FFI un
        // root_keys artesanal de cualquier
        // tamaño. Presente pero ilegible/enorme
        // devuelve vacío presente —Rust lo
        // rechaza al parsear—, no nil, que se
        // leería como «sin raíz» y limpiaría la
        // confianza guardada.
        guard let url = Bundle.main.url(
            forResource: "root_keys",
            withExtension: "toml") else { return nil }
        return url.datosSiNoPasaDe(1 << 20) ?? Data()
    }

    private static func aplicarConfianza(
        delegaciones: Data?,
        revocaciones: Data?
    ) -> KitsPnk.Resultado {
        guard let suelos = suelosConfianza() else {
            // Con el archivo a quitar si es el de
            // disco (r115-08.12), como la carpeta de
            // confianza/caché de r114.
            return KitsPnk.Resultado(
                json: "{\"ok\":false,"
                    + "\"code\":\"serial_confianza_ilegible\","
                    + "\"error\":\""
                    + (suelosDiscoIlegibles
                        ? mensajeSuelosIlegibles
                        : mensajeSuelosIlegibles
                            + ": no se aplica la "
                            + "confianza.")
                    + "\"}")
        }
        return KitsPnk.fijarConfianza(
            clavesRaiz: raizConfianza(),
            delegaciones: delegaciones,
            revocaciones: revocaciones,
            minSerialDelegaciones: suelos.0,
            minSerialRevocaciones: suelos.1)
    }

    /// El feed contra la confianza candidata, sin
    /// activarla (r108-08.11). Lanza si los suelos no
    /// se pueden juzgar o si el verificador rechaza
    /// los documentos; el eval del feed se devuelve
    /// tal cual para que sincronizar juzgue firma y
    /// rollback antes de activar nada.
    private static func verificarFeedConConfianzaCandidata(
        feedTexto: String,
        firmaHex: String,
        instaladosJSON: String,
        delegaciones: Data?,
        revocaciones: Data?
    ) throws -> KitsPnk.Resultado {
        guard let suelos = suelosConfianza() else {
            throw ErrorFeed.mensaje(
                suelosDiscoIlegibles
                    ? mensajeSuelosIlegibles
                    : mensajeSuelosIlegibles
                        + ": no se verifica el feed.")
        }
        let resultado = KitsPnk.verificarFeedConConfianza(
            feedJson: feedTexto, firmaHex: firmaHex,
            instaladosJson: instaladosJSON,
            clavesRaiz: raizConfianza(),
            delegaciones: delegaciones,
            revocaciones: revocaciones,
            minSerialDelegaciones: suelos.0,
            minSerialRevocaciones: suelos.1)
        if resultado.noEnlazado {
            throw ErrorFeed.mensaje(
                resultado.errorTexto
                    ?? "El verificador de kits no está enlazado.")
        }
        // Documentos rechazados: el eval trae el código
        // y no es un fallo de firma del feed.
        if let datos = resultado.json.data(using: .utf8),
           jsonAcotado(datos),
           let objeto = try? JSONSerialization
               .jsonObject(with: datos) as? [String: Any],
           objeto["code"] as? String
               == "confianza_rechazada" {
            throw ErrorFeed.mensaje(
                "El verificador de kits rechazó las "
                + "delegaciones/revocaciones del feed: "
                + (resultado.errorTexto
                   ?? "no se ha aceptado esta búsqueda."))
        }
        return resultado
    }

    /// Delegaciones/revocaciones guardadas. Ausente = nil;
    /// presente pero ilegible o pasado de tope NO es
    /// ausente: tratarlo como nil limpiaba las
    /// revocaciones en memoria y un kit revocado volvía
    /// a salir de confianza. Eso lanza y no se aplica nada.
    private static func confianzaGuardada() throws -> (Data?, Data?) {
        // Como enlace, delegaciones/revocaciones salían
        // de la carpeta apuntada: un suelo de confianza
        // plantado ahí verificaba kits como de confianza.
        guard !enlaceEnRuta(carpetaCache())
        else {
            throw ErrorFeed.mensaje(
                "La carpeta de confianza del feed es un "
                + "enlace simbólico: no se verifica ningún "
                + "kit sin ella.")
        }
        // Como archivo, la confianza se leía como
        // ausente (r115-08.13): fileExists bajo un
        // archivo es falso y las revocaciones se
        // perdían en silencio.
        if let mensaje = archivoDondeVaCarpeta(
            carpetaCache(), nombre: "kits-feed") {
            throw ErrorFeed.mensaje(mensaje)
        }
        func leer(_ nombre: String) throws -> Data? {
            let archivo = archivoCache(nombre)
            // El archivo mismo como enlace: la carpeta se
            // miraba, pero delegaciones/revocaciones se
            // leían de la carpeta apuntada y un suelo de
            // confianza plantado ahí verificaba kits.
            // Antes que fileExists: un enlace roto no
            // «existe» siguiéndolo y se trataba como
            // ausente, perdiendo las revocaciones en
            // silencio (r60).
            guard !PartidasJuegoView.esEnlace(archivo) else {
                throw ErrorFeed.mensaje(
                    "La confianza guardada del feed (\(nombre)) "
                    + "es un enlace simbólico: no se verifica "
                    + "ningún kit sin ella. Quita ese enlace "
                    + "(\(nombre)) y busca kits de nuevo "
                    + "para reponerla.")
            }
            guard FileManager.default.fileExists(
                atPath: archivo.path) else { return nil }
            guard let datos = archivo.datosSiNoPasaDe(maxConfianza)
            else {
                // Una carpeta en su sitio no se repone
                // buscando (r114-08.16): guardar la
                // confianza nueva moría en la escritura
                // con el mensaje genérico y cada
                // búsqueda repetía lo mismo.
                let esCarpeta = (try? archivo
                    .resourceValues(forKeys: [
                        .isDirectoryKey]))?
                    .isDirectory == true
                throw ErrorFeed.mensaje(
                    esCarpeta
                    ? "Hay una carpeta donde va la "
                        + "confianza guardada del feed "
                        + "(\(nombre)): quítala y busca "
                        + "kits de nuevo."
                    : "La confianza guardada del feed (\(nombre)) "
                        + "no se pudo leer o pasa de 4 MB: no se "
                        + "verifica ningún kit sin ella. Quita ese "
                        + "archivo (\(nombre)) y busca kits "
                        + "de nuevo para reponerla.")
            }
            return datos
        }
        return (try leer("delegations.toml"),
                try leer("revocations.toml"))
    }

    /// Las delegaciones/revocaciones de la última sincronización,
    /// guardadas junto al feed. Un 404 («no hay») no borra las de
    /// antes, como el `applyRemote` del original.
    private static func guardarConfianza(delegaciones: Data?,
                                         revocaciones: Data?) throws {
        guard !enlaceEnRuta(carpetaCache())
        else {
            throw ErrorFeed.mensaje(
                "La carpeta de confianza del feed es un "
                + "enlace simbólico: no se ha aceptado esta "
                + "búsqueda.")
        }
        if let mensaje = archivoDondeVaCarpeta(
            carpetaCache(), nombre: "kits-feed") {
            throw ErrorFeed.mensaje(mensaje)
        }
        do {
            try FileManager.default.createDirectory(
                at: carpetaCache(), withIntermediateDirectories: true)
            // Y otra vez tras crear, como carpeta() de
            // ModKits: lo creado no puede ser un enlace.
            guard !enlaceEnRuta(carpetaCache())
            else {
                throw ErrorFeed.mensaje(
                    "La carpeta de confianza del feed es un "
                    + "enlace simbólico: no se ha aceptado esta "
                    + "búsqueda.")
            }
            // Carpeta donde va un documento
            // (r114-08.16): la escritura atómica
            // moría con el genérico de abajo y buscar
            // de nuevo repetía el mismo fallo sin
            // decir qué quitar, como el sitio del
            // .pnk al instalar.
            for nombre in ["revocations.toml",
                           "delegations.toml"] {
                let destino = archivoCache(nombre)
                if (try? destino.resourceValues(
                        forKeys: [.isDirectoryKey,
                                  .isSymbolicLinkKey]))
                    .map({ $0.isDirectory == true
                        && $0.isSymbolicLink != true })
                    == true {
                    throw ErrorFeed.mensaje(
                        "Hay una carpeta donde va la "
                        + "confianza del feed (\(nombre)): "
                        + "quítala y busca kits de nuevo.")
                }
            }
            // Revocaciones primero: un corte entre las dos
            // dejaba delegaciones nuevas con revocaciones
            // viejas, y un kit revocado en el documento
            // nuevo seguía de confianza sin red hasta la
            // próxima búsqueda. Al revés, el corte deja
            // revocaciones nuevas con delegaciones viejas:
            // puede rechazar un kit nuevo, nunca aceptar
            // uno revocado.
            // r267 (05-4): buscar otra vez con los
            // mismos documentos reescribia ambos
            // identicos en cada sincronizacion; el
            // que ya dice lo mismo no se rehace (el
            // orden revocaciones-primero manda en el
            // que si cambia).
            func escribirSiCambia(_ datos: Data,
                                  _ nombre: String) throws {
                let destino = archivoCache(nombre)
                if !PartidasJuegoView.esEnlace(destino),
                   destino.datosSiNoPasaDe(datos.count)
                       == datos {
                    return
                }
                try datos.write(to: destino,
                                options: .atomic)
            }
            if let revocaciones {
                try escribirSiCambia(
                    revocaciones, "revocations.toml")
            }
            if let delegaciones {
                try escribirSiCambia(
                    delegaciones, "delegations.toml")
            }
        } catch let error as ErrorFeed {
            // El motivo concreto de arriba (enlace,
            // carpeta en el sitio) no se tapa con el
            // genérico (r114-08.16).
            throw error
        } catch {
            throw ErrorFeed.mensaje(
                "No se pudieron guardar las delegaciones/"
                + "revocaciones del feed: no se ha aceptado "
                + "esta búsqueda, para no verificar kits con "
                + "la confianza vieja en la próxima sesión.")
        }
    }

    /// Reaplica la confianza guardada antes de verificar/instalar un
    /// kit (del feed, importado a mano o al construir): claves raíz
    /// + delegaciones/revocaciones de la última sincronización.
    /// Sin red; si nunca se sincronizó, solo las claves raíz del
    /// bundle. Lanza si la caché guardada no se puede leer; el
    /// resultado dice si el verificador la aceptó (o si ni está
    /// enlazado, `noEnlazado`).
    /// Ojo: la confianza es global y esto solo la aplica;
    /// quien juzgue después (verificar/instalar) tiene que
    /// hacerlo manteniendo KitsPnk.cerrojoConfianza desde
    /// esta aplicación hasta el juicio, como hacen los
    /// sitios de este archivo, o una sincronización
    /// concurrente puede cambiarla entre medias.
    static func aplicarConfianzaGuardada() throws -> KitsPnk.Resultado {
        // Mismo tope que al bajarlas: una caché tocada de
        // gigas se cargaba entera en cada instalación.
        let guardada = try confianzaGuardada()
        let aplicada = aplicarConfianza(
            delegaciones: guardada.0,
            revocaciones: guardada.1)
        // Los documentos de disco ya se aceptaron en su
        // sincronización: su serial queda como suelo aunque
        // aquella sesión muriera antes de persistirlo
        // (r102-08.3). Solo si el verificador los acepta
        // ahora, y nunca bajando el suelo.
        persistirSerialesConfianza(desde: aplicada)
        return aplicada
    }

    // MARK: Red (HTTPS, topes, redirecciones solo HTTPS)

    /// Respuesta única del monitor de red: el handler corre en la
    /// cola del monitor y puede llegar más de una vez; va con
    /// cerrojo, sin mutar una variable capturada desde código
    /// concurrente (aviso Swift 6 y carrera real sobre el «ya
    /// respondí»).
    private final class RespuestaRed: @unchecked Sendable {
        private let cerrojo = NSLock()
        private var respondido = false
        private var continuacion:
            CheckedContinuation<Bool, Never>?
        let monitor = NWPathMonitor()
        func guardar(
            _ continuacion: CheckedContinuation<Bool, Never>) {
            cerrojo.lock()
            if respondido {
                cerrojo.unlock()
                continuacion.resume(returning: false)
                return
            }
            self.continuacion = continuacion
            cerrojo.unlock()
        }
        func responder(_ valor: Bool) {
            cerrojo.lock()
            let primera = !respondido
            respondido = true
            let continuacion = self.continuacion
            self.continuacion = nil
            cerrojo.unlock()
            // Cancelar siempre (r96): si la tarea ya
            // venía cancelada, onCancel respondía
            // antes de guardar() y de start(), y al
            // arrancar después el monitor ya nadie lo
            // paraba —la segunda respuesta salía por
            // el guard sin cancelar—: un NWPathMonitor
            // vivo por comprobación cancelada así,
            // reteniendo esta respuesta para siempre.
            // cancel() repetido es inocuo.
            monitor.cancel()
            guard primera else { return }
            continuacion?.resume(returning: valor)
        }
    }

    private static func descargar(
        _ url: URL, maximo: Int,
        aPeticionDelJugador: Bool = false
    ) async throws -> Data {
        var peticion = URLRequest(url: url)
        peticion.timeoutInterval = 30
        // Acotada DURANTE la transferencia (como los kits de
        // mods): antes se bajaba entero y se medía después, y
        // un servidor podía mandar gigas hasta matar la app.
        // Su delegado también corta redirecciones fuera de HTTPS.
        // El anfitrión de la base que el jugador escribió
        // en Ajustes vale aunque sea de su red local (su
        // feed autoalojado, como en el original); un kit
        // del feed que apunte a otro anfitrión privado
        // sigue rechazado. Y solo en el puerto de su
        // base (r87): el mismo aparato en otro puerto
        // es otro servicio, no su feed.
        let baseJugador = URL(string: urlBase)
        // Restricción en la sesión (r115-08.17):
        // puedeDescargarSinPedir juzgaba una sola
        // vez antes de sincronizar y, si el Wi-Fi
        // caía a mitad, delegaciones/feed/firma
        // seguían por datos/hotspot con «Usar datos
        // móviles» apagado. Se lee en cada intento:
        // apagarlo a mitad también restringe el
        // siguiente.
        let (datos, respuesta) = try await ModKits.descargarAcotado(
            peticion, maximo: maximo,
            anfitrionDelJugador: baseJugador?.host,
            puertoDelJugador: baseJugador?.port,
            soloRedSinCosteNiReducida:
                !aPeticionDelJugador && !datosMoviles)
        if let http = respuesta as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw ErrorFeed.http(
                    http.statusCode,
                    esperaRetryAfter(http))
            }
            // 204 sin contenido (r116-08.20): como
            // documento vacío el verificador lo
            // rechazaba como confianza; como http
            // 204, descargarOpcional lo lee «no
            // hay» y el feed/kit muere definitivo
            // sin reintentar. Y el resto de 2xx
            // que no son el documento
            // (r117-08.15): un 206 parcial se
            // trataba como feed/kit entero y
            // moría por firma/huella, y un
            // 201/202/205/207 igual de ajeno.
            guard http.statusCode == 200 else {
                // 202 con su Retry-After
                // (r126-08.17): se tiraba y el
                // reintento iba a 1 s/2 s.
                throw ErrorFeed.http(
                    http.statusCode,
                    http.statusCode == 202
                        ? esperaRetryAfter(http)
                        : nil)
            }
            guard http.url?.scheme == "https" else {
                throw ErrorFeed.mensaje("La descarga salió de HTTPS: rechazada.")
            }
        }
        guard datos.count <= maximo else {
            // Con su tamaño de verdad (r113-08.16):
            // maximo >> 20 para la firma (4 KiB)
            // decía «pasa de 0 MB».
            throw ErrorFeed.mensaje(
                "La respuesta pasa de "
                    + textoTamanoArchivo(Int64(maximo))
                    + ": rechazada.")
        }
        return datos
    }

    /// Retry-After de un 429/503, en segundos y
    /// acotado a 60 (r107-08.11): segundos tal cual o
    /// fecha HTTP; cualquier otra cosa, nil y manda la
    /// espera creciente de siempre.
    private static func esperaRetryAfter(
        _ http: HTTPURLResponse) -> Int? {
        // También en los demás reintentables
        // (r117-08.14): un 408/500/502/504 con
        // Retry-After se reintentaba a 1 s/2 s
        // contra lo que el servidor pedía.
        // Y en el resto de reintentables
        // (r118-08.13), gemelo de
        // r117-08.14: un 509/522/599 con
        // Retry-After, y el 425 Too
        // Early, se reintentaban a
        // 1 s/2 s contra lo pedido.
        // 409/423 también (r124-08.14): su texto
        // dice «prueba más tarde» y Retry-After
        // se ignoraba.
        guard http.statusCode == 202  // r126-08.17
                || http.statusCode == 102  // r129-08.18
                || http.statusCode == 408
                || http.statusCode == 409
                // 421/424/449 también
                // (r125-08.17): otra conexión,
                // dependencia caída o «reintenta
                // con» y Retry-After se ignoraba.
                || http.statusCode == 421
                || http.statusCode == 424
                // 440 Login Time-out también
                // (r127-08.18), gemelo del 202
                // de r126-08.17.
                || http.statusCode == 440
                // 419/420/430/498 también
                // (r128-08.18), y el 499
                // (r129-08.18).
                || http.statusCode == 419
                || http.statusCode == 420
                || http.statusCode == 430
                || http.statusCode == 498
                || http.statusCode == 499
                || http.statusCode == 449
                || http.statusCode == 423
                || http.statusCode == 425
                || http.statusCode == 429
                || Self.es5xxReintentable(
                        http.statusCode),
              let crudo = http.value(
                  forHTTPHeaderField: "Retry-After")
        else { return nil }
        let texto = ModKits.recortarJava(crudo)
        // Cabecera artesanal enorme (r142-08.14): una
        // fecha Retry-After válida ocupa decenas de
        // caracteres (la ISO, ≤128 como fechaFeed) y
        // sin tope se normalizaba once veces y se
        // probaba contra ~70 patrones de fecha entera.
        // Solo dígitos/fracción largos siguen valiendo
        // como espera al tope, sin convertirlos.
        if texto.utf8.prefix(129).count > 128 {
            // Una pasada por bytes (r150-08.7):
            // soloDigitos, el split en partes y
            // el allSatisfy de cada parte
            // reescaneaban la cabecera artesanal
            // entera (y el split materializaba
            // cada parte entre puntos). Mismo
            // veredicto: dígitos con signo +
            // opcional y una fracción opcional,
            // algún dígito, espera al tope.
            var digitos = 0
            var puntos = 0
            var significativos = 0
            var base = 0
            var conFraccion = false
            var primero = true
            for byte in texto.utf8 {
                if primero, byte == 43 {  // +
                    primero = false
                    continue
                }
                primero = false
                if byte == 46 {  // .
                    puntos += 1
                    if puntos > 1 { return nil }
                    continue
                }
                guard (48...57).contains(byte)
                else { return nil }
                digitos += 1
                if puntos == 0 {
                    if byte != 48 || significativos > 0 {
                        significativos += 1
                        if significativos <= 2 {
                            base = base * 10
                                + Int(byte - 48)
                        }
                    }
                } else if byte != 48 {
                    conFraccion = true
                }
            }
            guard digitos > 0 else { return nil }
            // Sin forzar el tope por longitud
            // (r219-08.2): «000…005» de 129 bytes
            // vale 5, como el camino corto ya
            // juzgaba tras quitar ceros; solo los
            // significativos mandan.
            if significativos > 2 { return 60 }
            return min(base + (conFraccion ? 1 : 0), 60)
        }
        // Segundos: solo dígitos y acotados por longitud
        // antes de convertir (r108-08.14): un
        // 99999999999999999999 desbordaba Int y caía a
        // nil en vez de acotarse a 60.
        // Juicios ASCII por bytes
        // (r194-08.6): allSatisfy/contains/
        // count por grafemas en cada
        // Retry-After. Lo válido es ASCII.
        if !texto.isEmpty,
           texto.utf8.allSatisfy({
               (48...57).contains($0)
           }) {
            let sinCeros = texto.drop(while: { $0 == "0" })
            if sinCeros.count > 2 { return 60 }
            // 61-99 también al tope (r138-08.11):
            // con dos dígitos se devolvía tal cual
            // y la espera pasaba del máximo de 60
            // que la fracción y la fecha sí acotan.
            return min(Int(sinCeros) ?? 0, 60)
        }
        // Segundos con fracción o signo
        // (r122-08.13), gemelo de
        // r121-08.13: «1.5»/«+60» no
        // parseaban y se reintentaba a
        // 1 s/2 s contra lo pedido.
        if let fraccion = Double(texto),
           fraccion.isFinite, fraccion > 0,
           texto.utf8.allSatisfy({
               (48...57).contains($0)
                   || $0 == 46 || $0 == 43
           }) {
            // Acotar antes de convertir
            // (r123-08.11): «999…9.5» es un
            // Double finito y Int(...) de él
            // cerraba la app por desbordamiento.
            return Int(min(
                fraccion.rounded(.up), 60))
        }
        // Las tres formas de fecha HTTP que un receptor
        // debe aceptar (r108-08.14): IMF-fixdate, la
        // RFC 850 obsoleta y asctime; solo la primera
        // parseaba y las demás reintentaban a 1 s/2 s.
        // Formas que ningún patrón casaba
        // (r127-08.17), gemelo de r126-08.18: IMF
        // con año de dos dígitos («Wed, 01 Jan 27
        // … GMT», que el patrón yyyy leía como el
        // año 27), asctime con zona («Wed Jan  1
        // … 2027 GMT») y RFC 850 con el mes entero
        // («Wednesday, 01-January-27 …»). Se
        // normalizan a las formas de siempre antes
        // de probar patrones.
        var textoFecha = texto
        // Solo si está (r164-08.9): los 11
        // replacingOccurrences copiaban la
        // fecha entera por reintento también
        // sin ningún mes entero, que es lo
        // normal (IMF/asctime ya traen el
        // corto).
        for (entero, corto) in Self.mesesEnterosRetry
        where textoFecha.contains(entero) {
            textoFecha = textoFecha
                .replacingOccurrences(of: entero,
                                      with: corto)
        }
        if !textoFecha.utf8.contains(44) {
            for zona in Self.zonasRetry {
                if textoFecha.hasSuffix(zona) {
                    textoFecha = String(
                        textoFecha.dropLast(zona.count))
                    break
                }
            }
        }
        let trozosFecha = textoFecha
            .split(separator: " ",
                   omittingEmptySubsequences: false)
        if trozosFecha.count >= 5,
           trozosFecha[0].utf8.last == 44,
           trozosFecha[3].utf8.count == 2,
           trozosFecha[3].utf8.allSatisfy({
               (48...57).contains($0)
           }),
           Self.mesesCortosRetry.contains(
                String(trozosFecha[2])),
           let anioCorto = Int(trozosFecha[3]) {
            var trozos = trozosFecha.map(String.init)
            trozos[3] = String(
                (anioCorto >= 70 ? 1900 : 2000)
                    + anioCorto)
            textoFecha = trozos.joined(separator: " ")
        }
        var fecha: Date?
        for patron in Self.patronesRetry {
            if let leida = fechaRetry(
                patron: patron, texto: textoFecha) {
                fecha = leida
                break
            }
        }
        // Fecha ISO 8601 también
        // (r121-08.13): algunos
        // servidores la mandan en
        // Retry-After y se reintentaba
        // a 1 s/2 s contra lo pedido.
        let fechaISO = fecha ?? fechaFeed(texto)
        guard let fecha = fechaISO else { return nil }
        let espera = fecha.timeIntervalSinceNow
        guard espera > 0 else { return nil }
        return Int(min(espera.rounded(.up), 60))  // r123-08.11: acotar antes de Int
    }

    /// Espera entre intentos: la creciente de siempre
    /// (1 s, 2 s) o la que pide el servidor si es
    /// mayor (r107-08.11).
    private static func esperaReintento(
        _ error: Error, intento: Int) -> Int {
        var espera = intento + 1
        if case ErrorFeed.http(_, let pedida) = error,
           let pedida {
            espera = max(espera, pedida)
        }
        return espera
    }

    /// Reintentar solo lo que puede salir bien a la
    /// segunda (r105): un 404/403 se pedía tres veces
    /// y un 429 se reintentaba al instante, contra su
    /// propio «pide esperar». 408/429 y 5xx sí, con
    /// espera creciente entre intentos.
    // 5xx reintentable una vez
    // (r194-08.6): el literal de excluidos
    // se construía y recorría en la espera
    // y en esReintentable por reintento.
    private static func es5xxReintentable(
        _ codigo: Int) -> Bool {
        guard (500...599).contains(codigo)
        else { return false }
        switch codigo {
        case 501, 505, 506, 507, 508, 510, 511:
            return false
        default:
            return true
        }
    }

    private static func esReintentable(_ error: Error) -> Bool {
        if case ErrorFeed.http(let codigo, _) = error {
            // 501/505 no salen a la segunda
            // (r115-08.18): caían en el 5xx
            // reintentable y el feed/kit entero se
            // pedía dos veces más para morir igual.
            // Ni 506/507/508/510/511 (r116-08.14),
            // gemelo en los que faltaban.
            // 409/423 reintentables (r124-08.14).
            // 421/424/449 reintentables
            // (r125-08.17), gemelo de 409/423.
            // 202 reintentable (r126-08.17):
            // aún se prepara en el servidor.
            // 102/499 también (r129-08.18).
            return codigo == 202 || codigo == 102
                || codigo == 408 || codigo == 409
                || codigo == 421 || codigo == 424
                || codigo == 440  // r127-08.18
                // 419/420/430/498 reintentables
                // (r128-08.18).
                || codigo == 419 || codigo == 420
                || codigo == 430 || codigo == 498
                || codigo == 499
                || codigo == 449
                || codigo == 423 || codigo == 425
                || codigo == 429
                || Self.es5xxReintentable(codigo)
        }
        // Los mensajes ya son el rechazo definitivo
        // (salió de HTTPS, respuesta demasiado grande,
        // anfitrión no permitido, huella/tamaño que no
        // casa, permiso apagado): reintentarlos bajaba
        // el feed/kit entero dos veces más (r106). La
        // red (URLError) y la escritura (Cocoa) sí.
        if case ErrorFeed.mensaje = error { return false }
        // Cancelada por el sistema sin cancelar la
        // tarea (r111-08.17): reintentarla bajaba el
        // feed/kit entero dos veces más.
        if (error as? URLError)?.code == .cancelled {
            return false
        }
        // Definitivos de red (r112-08.14): una URL
        // mala o un certificado rechazado no salen a
        // la segunda y se pedían tres veces, como el
        // 404 que r105 ya cortó.
        if let urlError = error as? URLError,
           Self.codigosURLDefinitivos.contains(urlError.code) {
            return false
        }
        // Sin permiso o ya existe tampoco (gemelo
        // del disco lleno de abajo). Ni volumen de
        // solo lectura, nombre inválido o archivo
        // corrupto (r113-08.17): se bajaba el
        // feed/kit entero dos veces más para morir
        // en la misma escritura.
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain,
           Self.codigosCocoaDefinitivos.contains(cocoa.code) {
            return false
        }
        // POSIX definitivos (r114-08.14): sin
        // permiso, volumen de solo lectura, nombre
        // demasiado largo, bucle de enlaces o el
        // sitio no es carpeta/es carpeta morían en
        // la misma escritura tres veces, como el
        // disco lleno de abajo. 13 EACCES, 30 EROFS,
        // 20 ENOTDIR, 21 EISDIR, 17 EEXIST,
        // 22 EINVAL. ENAMETOOLONG/ELOOP son 63/62
        // en Darwin (r116-08.14): 36/40 son los de
        // Linux (aquí EINPROGRESS/EMSGSIZE) y el
        // nombre largo y el bucle se reintentaban.
        if cocoa.domain == NSPOSIXErrorDomain,
           // 1 EPERM y 27 EFBIG también (r115-08.18).
           // Y los que faltaban (r117-08.13):
           // 2 ENOENT, 18 EXDEV, 19 ENODEV,
           // 26 ETXTBSY, 31 EMLINK, 66 ENOTEMPTY,
           // 69 EDQUOT, 79 EFTYPE, 84 EOVERFLOW,
           // 89 ECANCELED, 93 ENOATTR en Darwin.
           // Y los que faltaban
           // (r118-08.14): 45/102 no
           // soportado, 67/68 límites,
           // 72-76 RPC, 77 sin cerrojos,
           // 78 no implementado, 80/81
           // autenticación, 82/83
           // apagado/error de aparato,
           // 85-88 ejecutable/arquitectura,
           // 92 codificación, 103-106
           // política/recuperación.
           // Y los que faltaban
           // (r119-08.13): 3/6/7/8/9/
           // 10/11/14/15 proceso/
           // aparato/ejecutable, 25/29/
           // 33/34 tty/seek/dominio,
           // 38/39/41-44/46/47 socket/
           // protocolo, 58 apagado,
           // 70/71 stale/remoto y
           // 90/91/94-101 IPC/flujo.
           Self.codigosPOSIXDefinitivos.contains(cocoa.code) {
            return false
        }
        // Disco lleno no sale a la segunda (r110-08.20):
        // reintentar bajaba el kit entero dos veces más
        // para morir en la misma escritura.
        let nsError = error as NSError
        if (nsError.domain == NSCocoaErrorDomain
                && nsError.code
                    == CocoaError.fileWriteOutOfSpace.rawValue)
            || (nsError.domain == NSPOSIXErrorDomain
                && nsError.code == 28) {
            return false
        }
        if case ModKits.ErrorKits.mensaje(let mensaje) = error {
            // Solo la truncada puede salir a la segunda.
            return mensaje == "La descarga no llegó entera."
        }
        return true
    }

    private static func descargarConReintentos(
        _ url: URL, maximo: Int,
        aPeticionDelJugador: Bool = false,
        seguir: () throws -> Void = {}
    ) async throws -> Data {
        var ultimoError: Error?
        for intento in 0...2 {
            do {
                // El permiso también entre reintentos
                // (r111-08.20): apagarlo durante la
                // espera del Retry-After bajaba el
                // documento otra vez antes de mirarlo.
                try seguir()
                return try await descargar(
                    url, maximo: maximo,
                    aPeticionDelJugador:
                        aPeticionDelJugador)
            }
            catch {
                if Task.isCancelled
                    || !esReintentable(error) { throw error }
                ultimoError = error
                if intento < 2 {
                    // r276 (08-2): sin tolerancia el
                    // reintento despertaba exacto; es una
                    // espera minima (Retry-After incluido),
                    // 250 ms de margen coalesce sin
                    // adelantarlo nunca.
                    try await Task.sleep(
                        for: .seconds(
                            esperaReintento(error,
                                            intento: intento)),
                        tolerance: .milliseconds(250))
                }
            }
        }
        throw ultimoError ?? ErrorFeed.mensaje("No se pudo descargar.")
    }

    /// Opcional: un 404 es «no hay» (y 410/204,
    /// r116-08.20: retiradas o sin contenido no
    /// abortan cada búsqueda ni bajan como
    /// documento vacío que el verificador
    /// rechaza), cualquier otro fallo se dice.
    private static func descargarOpcional(
        _ url: URL, maximo: Int,
        aPeticionDelJugador: Bool = false,
        seguir: () throws -> Void = {}
    ) async throws -> Data? {
        do {
            // Con reintentos como el feed (r109-08.12):
            // un 429/503 transitorio abortaba la
            // búsqueda entera a la primera.
            return try await descargarConReintentos(
                url, maximo: maximo,
                aPeticionDelJugador: aPeticionDelJugador,
                seguir: seguir)
        } catch ErrorFeed.http(let codigo, _)
            where [404, 410, 204].contains(codigo) {
            return nil
        }
    }

    // MARK: Caché atómica

    /// Enlace en la carpeta o en su padre (r104):
    /// kits-feed/ ya se rechazaba, pero Application
    /// Support sustituida por un enlace sacaba caché,
    /// poda y escritura del contenedor igual. No se
    /// sube más: Library y el contenedor son del
    /// sistema y pueden ser enlaces legítimos.
    /// Carpeta base ocupada por un archivo
    /// (r115-08.13), gemelo de r114-08.16 un nivel
    /// arriba: kits/, kits-instalados/ o kits-feed/
    /// como archivo no se juzgaban antes de tocar
    /// nada; la confianza bajo kits-feed-archivo se
    /// leía como ausente y guardar moría en
    /// createDirectory con el genérico tras bajar
    /// todo. Mensaje con el nombre a quitar, o nil
    /// si no hay archivo (ausente o carpeta; el
    /// enlace lo juzga enlaceEnRuta).
    private static func archivoDondeVaCarpeta(
        _ url: URL, nombre: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path)
        else { return nil }
        let valores = try? url.resourceValues(
            forKeys: [.isDirectoryKey,
                      .isSymbolicLinkKey])
        guard valores?.isSymbolicLink != true,
              valores?.isDirectory != true
        else { return nil }
        return "Hay un archivo donde va la carpeta "
            + "\(nombre) de la app: quítalo y vuelve "
            + "a intentarlo."
    }

    private static func enlaceEnRuta(_ url: URL) -> Bool {
        PartidasJuegoView.esEnlace(url)
            || PartidasJuegoView.esEnlace(
                url.deletingLastPathComponent())
    }

    /// Espacio libre para lo que se va a escribir
    /// (r104): nil si iOS no lo dice, y entonces no
    /// se bloquea por no saberlo.
    private static func espacioLibre(en url: URL) -> Int64? {
        // En la carpeta padre existente si la destino
        // aún no existe (r115-08.14): la primera
        // descarga/instalación saltaba el chequeo de
        // r104 justo la primera vez y el disco lleno
        // salía a mitad de escritura.
        var candidata = url
        while true {
            if let libre = (try? candidata
                    .resourceValues(forKeys: [
                        .volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage {
                return libre
            }
            let padre = candidata
                .deletingLastPathComponent()
            if padre.path == candidata.path {
                return nil
            }
            candidata = padre
        }
    }

    private static func carpetaCache() -> URL {
        carpetaCacheURL
    }

    /// Donde baja el .pnk antes de instalarse: Caches,
    /// no Application Support. Es una descarga
    /// regenerable (su huella va en el feed firmado y
    /// se vuelve a bajar), y en Application Support
    /// entraba en la copia de seguridad y se quedaba
    /// para siempre si la app moría entre bajarlo y
    /// instalarlo o decir que no. Si iOS purga Caches
    /// entre la descarga y el sí del jugador, instalar
    /// lo detecta por la huella y se vuelve a bajar:
    /// nada instalado vive aquí.
    private static func carpetaPreparacion() -> URL {
        carpetaPreparacionURL
    }

    /// La preparación de antes, en Application
    /// Support/kits-feed/preparacion: ningún kit
    /// preparado en memoria puede apuntar ahí (esta
    /// versión ya baja a Caches y un preparado no
    /// sobrevive al proceso), así que lo que quede es
    /// descarga abandonada en la copia de seguridad.
    /// Si es un enlace se quita el enlace, no lo
    /// apuntado.
    private static func podarPreparacionVieja() {
        guard !enlaceEnRuta(carpetaCache())
        else { return }
        let vieja = carpetaCache().appendingPathComponent(
            "preparacion", isDirectory: true)
        if FileManager.default.fileExists(atPath: vieja.path) {
            try? FileManager.default.removeItem(at: vieja)
        }
    }

    /// Preparados caducados en Caches: cada versión
    /// baja a un nombre nuevo (lleva la huella) y la
    /// abandonada —app muerta con el diálogo tier 2
    /// abierto, por ejemplo— se quedaba hasta que iOS
    /// purgara, ocupando hasta 64 MiB por kit. Fuera
    /// los de más de 7 días que no se estén bajando ni
    /// sean el que se pide ahora; uno a la espera del
    /// sí del jugador es de hoy y no se toca.
    private static func podarPreparacionCaducada(
        salvo destino: URL) {
        guard !enlaceEnRuta(carpetaPreparacion()) else { return }
        let ahora = Date()
        let limite = ahora.addingTimeInterval(-7 * 24 * 3600)
        // r230 (08-1): mtime futuro lejano (reloj
        // adelantado al bajar y corregido después)
        // nunca era < limite y el preparado abandonado
        // ocupaba hasta 64 MiB para siempre; edad
        // absoluta, como el pasado de más de 7 días.
        let limiteFuturo = ahora.addingTimeInterval(7 * 24 * 3600)
        // r240 (05-3): el escaneo cortaba en 4.096 hijos y
        // la colección legítima es mayor (5.000 entradas
        // del feed, cada una con su preparado y versiones
        // anteriores dentro de los 7 días): un caducado
        // tras el corte no se podaba nunca, porque cada
        // pasada cortaba en el mismo sitio. 20.000 cubre
        // la colección con sus temporales; pasado eso la
        // poda sigue parcial, como declaraba el tope.
        guard let hijos = hijosSuperficiales(
            carpetaPreparacion(), maximo: 20_000)?.hijos
        else { return }
        for hijo in hijos
        where hijo.path != destino.path
            // ASCII: «.pn\u{212A}» bajaba a «.pnk» con
            // lowercased() y contaba como kit preparado
            // caducado que podar, como el kit de r53-ui
            // (r54).
            && minusculasASCII(hijo.pathExtension)
                == "pnk" {
            // Comprobar y borrar bajo el cerrojo: con la
            // foto de «bajando» de antes, una descarga que
            // empezaba después (acierto de caché que toca
            // la fecha y devuelve el archivo) veía cómo la
            // poda le borraba el preparado ya devuelto.
            cerrojoSincronizar.lock()
            // Ni con una instalación en curso (r104): su
            // preparado puede ser este hijo caducado y
            // podarlo lo dejaba sin archivo a mitad.
            // r242 (05-2): ni el preparado vigente a la
            // espera del sí (tier 2): no está en
            // kitsDescargando y su única protección era la
            // fecha tocada al bajarlo; si ese toque falló
            // (try?) o el diálogo aguanta más de 7 días
            // con la app viva, descargar otro kit lo
            // podaba y el sí moría en «ya no se pudo
            // leer». Su generación registrada manda,
            // como al descartar (r230-08.3).
            if !kitsDescargando.contains(hijo.path),
               generacionesPreparado[hijo.path] == nil,
               !kitsDescargando.contains(
                   where: { $0.hasPrefix("instalar:") }) {
                // Solo el archivo regular: una carpeta
                // «algo.pnk» caducada se borraba recursiva.
                let valoresHijo = try? hijo.resourceValues(
                    forKeys: [.contentModificationDateKey,
                              .isRegularFileKey,
                              .isSymbolicLinkKey])
                let fecha = valoresHijo?.contentModificationDate
                if let fecha,
                   fecha < limite || fecha > limiteFuturo,
                   valoresHijo?.isRegularFile == true,
                   valoresHijo?.isSymbolicLink != true {
                    try? FileManager.default.removeItem(at: hijo)
                }
            }
            cerrojoSincronizar.unlock()
        }
    }

    /// r239 (05-2): instalar un kit son dos mitades
    /// (kits-instalados/<id> y kits/<id>-<huella>.pnk) y
    /// morir entre ellas dejaba la pareja mezclada para
    /// siempre: la expansión nueva con el .pnk viejo, el
    /// respaldo podado a las 24 h y ninguna recuperación
    /// al relanzar (solo reinstalar el mismo juego la
    /// tocaba). Antes de la primera mitad se deja un
    /// marcador .pendiente-<id> con el nombre del .pnk y
    /// su huella; al abrir kits (instantaneaGuardada) y
    /// antes de instalar se completa la segunda mitad
    /// desde el preparado de Caches si su huella casa, o
    /// se revierte la expansión desde el respaldo si no.
    /// Sin marcador no se toca nada, como hasta ahora.
    // r241 (05-3/05-4): ¿queda un marcador de instalación
    // cortada con el formato que escribe
    // instalarKitPreparado para este id? Un marcador que
    // no casa el formato no es de una instalación de
    // esta app y no bloquea nada, como en la
    // recuperación, que lo salta.
    private static func marcadorPendienteValido(
        id: String
    ) -> Bool {
        let marcador = carpetaKitsInstalados()
            .appendingPathComponent(".pendiente-\(id)")
        guard let datos = marcador.datosSiNoPasaDe(4096),
              let texto = String(bytes: datos,
                                 encoding: .utf8)
        else { return false }
        let lineas = texto.split(
            separator: "\n", omittingEmptySubsequences: true)
        guard lineas.count == 2 else { return false }
        let nombrePnk = String(lineas[0])
        return nombrePnk.hasPrefix(id + "-")
            && nombrePnk.hasSuffix(".pnk")
            && !nombrePnk.contains("/")
            && esHex64(minusculasASCII(String(lineas[1])))
    }

    private static func recuperarKitsPendientes(
        excepto idExcepto: String? = nil
    ) {
        guard !enlaceEnRuta(carpetaKits()),
              !enlaceEnRuta(carpetaKitsInstalados()),
              // r240 (05-3): 4.096 hijos no cubrían los
              // 5.000 kits instalables del feed con su
              // .tmp-/.bak-/.pendiente-: un marcador tras
              // el corte nunca se recuperaba. 20.000 =
              // 5.000 kits por sus cuatro nombres.
              let hijos = hijosSuperficiales(
                  carpetaKitsInstalados(),
                  maximo: 20_000)?.hijos
        else { return }
        let fm = FileManager.default
        for marcador in hijos {
            let nombreMarcador = marcador.lastPathComponent
            guard nombreMarcador.hasPrefix(".pendiente-")
            else { continue }
            let id = String(nombreMarcador.dropFirst(11))
            guard id == "fixes"
                    || ModKits.esHexASCII(
                        id, minimo: 16, maximo: 16)
            else { continue }
            // Una instalación en curso de este juego manda
            // sobre su marcador; la que llama con excepto
            // aún no ha tocado el disco y sí recupera.
            cerrojoSincronizar.lock()
            let enCurso = kitsDescargando.contains(
                "instalar:" + minusculasASCII(id))
            cerrojoSincronizar.unlock()
            if enCurso, id != idExcepto { continue }
            guard let datosMarcador = marcador
                    .datosSiNoPasaDe(4096),
                  let texto = String(
                      bytes: datosMarcador, encoding: .utf8)
            else { continue }
            let lineas = texto.split(
                separator: "\n", omittingEmptySubsequences: true)
            guard lineas.count == 2 else { continue }
            let nombrePnk = String(lineas[0])
            let huella = minusculasASCII(String(lineas[1]))
            guard nombrePnk.hasPrefix(id + "-"),
                  nombrePnk.hasSuffix(".pnk"),
                  !nombrePnk.contains("/"),
                  esHex64(huella)
            else { continue }
            let destino = carpetaKitsInstalados()
                .appendingPathComponent(id, isDirectory: true)
            let respaldo = carpetaKitsInstalados()
                .appendingPathComponent(
                    ".bak-\(id)", isDirectory: true)
            let archivoFinal = carpetaKits()
                .appendingPathComponent(nombrePnk)
            let copiaRespaldo = carpetaKits()
                .appendingPathComponent(".bak-\(nombrePnk)")
            // La huella que la expansión instalada declara:
            // si casa con el marcador, la primera mitad
            // entró y falta (o no) la segunda.
            var huellaMeta: String?
            if let datosMeta = destino
                .appendingPathComponent(".installed.json")
                .datosSiNoPasaDe(65_536),
               let objeto = try? JSONSerialization
                   .jsonObject(with: datosMeta)
                   as? [String: Any],
               let declarada = objeto["sha256"] as? String {
                huellaMeta = minusculasASCII(declarada)
            }
            var resuelto = true
            if huellaMeta == huella {
                let pnkEnSuSitio = archivoFinal
                    .datosSiNoPasaDe(maxKit).map {
                        sha256Hex($0) == huella
                    } == true
                if pnkEnSuSitio {
                    // Solo faltaba la limpieza.
                    try? fm.removeItem(at: respaldo)
                    _ = borrarSoloArchivo(copiaRespaldo)
                } else if let datos = carpetaPreparacion()
                    .appendingPathComponent(nombrePnk)
                    .datosSiNoPasaDe(maxKit),
                    sha256Hex(datos) == huella {
                    // Completar la segunda mitad desde el
                    // preparado, con el mismo respaldo que
                    // al instalar.
                    let copiaTemporal = carpetaKits()
                        .appendingPathComponent(
                            ".tmp-\(nombrePnk)")
                    _ = borrarSoloArchivo(copiaTemporal)
                    do {
                        try datos.write(
                            to: copiaTemporal,
                            options: .atomic)
                        if fm.fileExists(
                            atPath: archivoFinal.path) {
                            _ = borrarSoloArchivo(copiaRespaldo)
                            try fm.moveItem(
                                at: archivoFinal,
                                to: copiaRespaldo)
                        }
                        try fm.moveItem(
                            at: copiaTemporal,
                            to: archivoFinal)
                    } catch {
                        resuelto = false
                    }
                    if resuelto {
                        try? fm.removeItem(at: respaldo)
                        _ = borrarSoloArchivo(copiaRespaldo)
                    }
                } else if fm.fileExists(atPath: respaldo.path) {
                    // Sin preparado que case: la expansión
                    // anterior vuelve y el .pnk viejo, si
                    // quedó apartado, también.
                    try? fm.removeItem(at: destino)
                    resuelto = (try? fm.moveItem(
                        at: respaldo, to: destino)) != nil
                    if resuelto,
                       !fm.fileExists(
                           atPath: archivoFinal.path),
                       fm.fileExists(
                           atPath: copiaRespaldo.path) {
                        // r265 (05-5): si el .pnk
                        // viejo no vuelve, no esta
                        // resuelto: borrar el
                        // marcador dejaba la
                        // expansion anterior sin su
                        // .pnk y el respaldo a la
                        // poda de 24 h.
                        resuelto = (try? fm.moveItem(
                            at: copiaRespaldo,
                            to: archivoFinal)) != nil
                    }
                } else {
                    // Expansión nueva sin .pnk ni respaldo:
                    // es regenerable y sin el .pnk el
                    // constructor no la usa; fuera, para
                    // que no se enseñe como instalada.
                    try? fm.removeItem(at: destino)
                    resuelto = !fm.fileExists(
                        atPath: destino.path)
                }
            } else {
                // La primera mitad no entró: como mucho el
                // destino quedó apartado en el respaldo.
                // r263 (05-3): destino y respaldo a la
                // vez con la meta ya sin casar no es
                // eso: al instalar, el respaldo se
                // retira con destino presente y solo
                // conviven tras entrar la expansión
                // nueva, así que es la reversión de
                // arriba cortada a mitad de retirar
                // esa expansión (su .installed.json
                // ya se fue). Darlo por resuelto
                // borraba el marcador y dejaba la
                // expansión parcial con el .pnk
                // viejo y el respaldo a la poda.
                if fm.fileExists(atPath: destino.path),
                   fm.fileExists(atPath: respaldo.path),
                   !PartidasJuegoView.esEnlace(destino),
                   !PartidasJuegoView.esEnlace(respaldo) {
                    try? fm.removeItem(at: destino)
                    resuelto = !fm.fileExists(
                            atPath: destino.path)
                        && (try? fm.moveItem(
                            at: respaldo,
                            to: destino)) != nil
                    // El .pnk nuevo, si ya había
                    // entrado, no se queda con la
                    // expansión anterior repuesta:
                    // vuelve su respaldo si lo hay y
                    // si no se retira (el viejo de
                    // otra huella tiene otro nombre
                    // y sigue en su sitio).
                    if resuelto,
                       archivoFinal
                           .datosSiNoPasaDe(maxKit).map({
                               sha256Hex($0) == huella
                           }) == true {
                        _ = borrarSoloArchivo(archivoFinal)
                        if fm.fileExists(
                               atPath: copiaRespaldo.path) {
                            resuelto = (try? fm.moveItem(
                                at: copiaRespaldo,
                                to: archivoFinal)) != nil
                        } else {
                            resuelto = !fm.fileExists(
                                atPath: archivoFinal.path)
                        }
                    }
                } else if fm.fileExists(
                              atPath: destino.path),
                          fm.fileExists(
                              atPath: respaldo.path) {
                    // Enlace en alguna de las dos:
                    // no se revierte a ciegas ni se
                    // da por resuelto.
                    resuelto = false
                } else if !fm.fileExists(
                              atPath: destino.path),
                          fm.fileExists(
                              atPath: respaldo.path) {
                    resuelto = (try? fm.moveItem(
                        at: respaldo, to: destino)) != nil
                }
                if resuelto,
                   !fm.fileExists(atPath: archivoFinal.path),
                   fm.fileExists(atPath: copiaRespaldo.path) {
                    // r265 (05-5): idem arriba.
                    resuelto = (try? fm.moveItem(
                        at: copiaRespaldo,
                        to: archivoFinal)) != nil
                }
            }
            if resuelto {
                _ = borrarSoloArchivo(marcador)
            }
        }
    }

    // Temporales de instalación abandonados (.tmp- de
    // desempaquetar/copiar, .bak- de la sustitución con
    // respaldo): un corte a mitad los dejaba en
    // Application Support y en la copia para siempre si
    // no se instalaba otro kit de ese juego, cada uno
    // con el kit entero. No se marcan fuera de la
    // copia: al renombrarlos a su sitio la marca
    // viajaría al kit instalado y lo excluiría a él.
    // Se podan por edad (>24 h, una instalación en
    // curso es de minutos) y el .bak- solo si su sitio
    // ya tiene kit: sin él, el respaldo es la copia
    // buena que la reparación de instalarKitPreparado
    // repone.
    private static let cerrojoPodaKits = NSLock()
    private static var ultimaPodaKits: Date?

    private static func podarTemporalesKits() {
        cerrojoPodaKits.lock()
        if let ultima = ultimaPodaKits {
            // Edad con suelo (r96): un reloj movido
            // atrás daba edad negativa, siempre
            // «< 3600», y la poda de temporales no
            // volvía a correr hasta que el reloj
            // alcanzaba el sello.
            let edad = Date().timeIntervalSince(ultima)
            if edad >= 0, edad < 3600 {
                cerrojoPodaKits.unlock()
                return
            }
        }
        ultimaPodaKits = Date()
        cerrojoPodaKits.unlock()
        let ahora = Date()
        let limite = ahora.addingTimeInterval(-24 * 3600)
        // r230 (08-2): mtime futuro lejano nunca era
        // < limite y el .tmp-/.bak- abandonado no se
        // podaba nunca; edad absoluta de 24 h, con
        // las guardas de instalación/sitio intactas.
        let limiteFuturo = ahora.addingTimeInterval(24 * 3600)
        // Qué carpeta es, una vez
        // (r189-08.8): carpetaKits() y su
        // .path se reconstruían por hijo
        // podado (hasta 4 096 por carpeta)
        // para compararlas con la carpeta
        // del bucle. Misma poda.
        let carpetaKitsURL = carpetaKits()
        for carpeta in [carpetaKitsURL,
                        carpetaKitsInstalados()] {
            let esCarpetaKits =
                carpeta.path == carpetaKitsURL.path
            guard !enlaceEnRuta(carpeta),
                  // r240 (05-3): como en la recuperación,
                  // 20.000 hijos (5.000 kits por sitio,
                  // temporal, respaldo y marcador); con
                  // 4.096 un .tmp-/.bak- tras el corte no
                  // se podaba nunca.
                  let hijos = hijosSuperficiales(
                      carpeta, maximo: 20_000)?.hijos
            else { continue }
            for hijo in hijos {
                let nombre = hijo.lastPathComponent
                // Solo la cabeza (r178-08.8): se
                // plegaba el nombre entero de cada
                // hijo (hasta 4 096 por carpeta)
                // para mirar dos prefijos de cinco
                // caracteres. Exacto primero y el
                // plegado de la cabeza solo tras
                // un punto inicial, como antes.
                let esTemporal = nombre.hasPrefix(".tmp-")
                    || (nombre.utf8.first == 46
                        && ModKits.prefijoPlegadoAPFS(
                            nombre, ".tmp-"))
                let esRespaldo = !esTemporal
                    && (nombre.hasPrefix(".bak-")
                        || (nombre.utf8.first == 46
                            && ModKits.prefijoPlegadoAPFS(
                                nombre, ".bak-")))
                guard esTemporal || esRespaldo else { continue }
                // El title ID del nombre (.tmp-<id>-<huella>,
                // .bak-<id>, y en kits/ con .pnk): el id no
                // lleva guion (hex o «fixes»).
                // Sin split (r163-08.9): partir el
                // resto del nombre materializaba
                // todos sus trozos por hijo podado
                // para quedarse con el primero.
                let restoNombre = nombre.dropFirst(5)
                let id = String(restoNombre[
                    ..<(restoNombre.firstIndex(of: "-")
                        ?? restoNombre.endIndex)])
                // Ni tocar lo de una instalación en curso,
                // comprobando y borrando bajo el cerrojo en
                // el que ella se registra: la poda enumeraba
                // un .bak- viejo, la instalación lo reutilizaba
                // como respaldo del kit anterior (con su fecha
                // vieja) y la poda lo borraba; si la segunda
                // mitad fallaba, el rollback ya no podía
                // reponer el kit anterior.
                cerrojoSincronizar.lock()
                // r241 (05-3): ni lo de una instalación
                // cortada sin resolver: la recuperación
                // corre antes que esta poda, pero si no
                // pudo resolverla (respaldo/preparado que
                // no se deja mover, disco lleno) el
                // marcador queda y podar su .bak-/.tmp-
                // por edad se llevaba justo lo que la
                // próxima recuperación necesita para
                // revertir/completar la pareja.
                let marcador = carpetaKitsInstalados()
                    .appendingPathComponent(
                        ".pendiente-\(id)")
                if !kitsDescargando.contains(
                    "instalar:" + minusculasASCII(id)),
                   !FileManager.default.fileExists(
                       atPath: marcador.path),
                   !PartidasJuegoView.esEnlace(marcador) {
                    var podar = true
                    if esRespaldo {
                        let sitio = carpeta.appendingPathComponent(
                            String(restoNombre))
                        // En kits/ el respaldo es
                        // .bak-<id>-<huella>.pnk y su sitio
                        // el .pnk sin el prefijo; en
                        // kits-instalados, .bak-<id> y su
                        // sitio <id>: la misma cuenta vale.
                        // Sitio de verdad, no enlace a algo
                        // que existe ni del tipo contrario:
                        // fileExists a secas podaba el
                        // respaldo bueno con un enlace
                        // plantado en el sitio, y después
                        // instalar fallaba por el enlace ya
                        // sin copia que reponer (r62).
                        let valoresSitio = try? sitio
                            .resourceValues(forKeys: [
                                .isSymbolicLinkKey,
                                .isRegularFileKey,
                                .isDirectoryKey])
                        podar = valoresSitio?
                            .isSymbolicLink != true
                            && (esCarpetaKits
                                ? valoresSitio?
                                    .isRegularFile == true
                                : valoresSitio?
                                    .isDirectory == true)
                    }
                    let fecha = (try? hijo.resourceValues(
                        forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate
                    if podar, let fecha,
                       fecha < limite || fecha > limiteFuturo {
                        // En kits/ el temporal es archivo y
                        // en kits-instalados carpeta: una
                        // carpeta .tmp- plantada en kits/
                        // se podaba recursiva (r56).
                        if esCarpetaKits {
                            _ = borrarSoloArchivo(hijo)
                        } else {
                            try? FileManager.default
                                .removeItem(at: hijo)
                        }
                    }
                }
                cerrojoSincronizar.unlock()
            }
        }
    }

    private static func archivoCache(_ nombre: String) -> URL {
        carpetaCache().appendingPathComponent(nombre)
    }

    private static func guardarCache(feed: Data, firmaHex: String,
                                     evaluacion: Data) throws {
        // El trío entero bajo cerrojoCache
        // (r109-08.11): nadie captura feed nuevo con
        // eval/firma viejos a mitad de escritura.
        cerrojoCache.lock()
        defer { cerrojoCache.unlock() }
        // Como enlace se escribía la caché en la carpeta
        // apuntada y excluirDeCopia marcaba esos archivos
        // ajenos fuera de la copia de seguridad.
        guard !enlaceEnRuta(carpetaCache())
        else {
            throw ErrorFeed.mensaje(
                "La carpeta de caché del feed es un enlace "
                + "simbólico: no se ha guardado la búsqueda.")
        }
        if let mensaje = archivoDondeVaCarpeta(
            carpetaCache(), nombre: "kits-feed") {
            throw ErrorFeed.mensaje(mensaje)
        }
        try FileManager.default.createDirectory(at: carpetaCache(),
                                                withIntermediateDirectories: true)
        guard !enlaceEnRuta(carpetaCache())
        else {
            throw ErrorFeed.mensaje(
                "La carpeta de caché del feed es un enlace "
                + "simbólico: no se ha guardado la búsqueda.")
        }
        // Carpeta donde va un archivo de la caché
        // (r114-08.16): la escritura moría con un
        // error Cocoa genérico en cada búsqueda.
        for nombre in ["feed.json", "feed.json.sig",
                       "feed.eval.json"] {
            let destino = archivoCache(nombre)
            if (try? destino.resourceValues(
                    forKeys: [.isDirectoryKey,
                              .isSymbolicLinkKey]))
                .map({ $0.isDirectory == true
                    && $0.isSymbolicLink != true })
                == true {
                throw ErrorFeed.mensaje(
                    "Hay una carpeta donde va la caché "
                    + "del feed (\(nombre)): quítala y "
                    + "busca kits de nuevo.")
            }
        }
        // Trío anterior en memoria (r217-08.1): un
        // fallo entre escrituras dejaba feed nuevo con
        // firma/eval viejos, la instantánea anterior
        // se rechazaba al reverificar y el aviso «se
        // queda la instantánea anterior» mentía. Solo
        // se captura lo legible con su tope y sin
        // enlace: lo demás ya no era una instantánea
        // usable que conservar.
        let anteriores: [(nombre: String, datos: Data?,
                          existia: Bool)] =
            [("feed.json", maxFeed),
             ("feed.json.sig", maxFirma),
             ("feed.eval.json", maxFeed)].map {
                nombre, tope in
                let archivo = archivoCache(nombre)
                let existia = FileManager.default
                    .fileExists(atPath: archivo.path)
                    || PartidasJuegoView.esEnlace(archivo)
                let datos = existia
                    && !PartidasJuegoView.esEnlace(archivo)
                    ? archivo.datosSiNoPasaDe(tope) : nil
                return (nombre, datos, existia)
            }
        // r267 (05-4): el trio identico ya en disco no
        // se reescribe en cada busqueda (hasta
        // 32 MiB de escrituras atomicas sin cambio);
        // la marca fuera de copia si se repite, como
        // al escribir.
        if anteriores[0].datos == feed,
           anteriores[1].datos == Data(firmaHex.utf8),
           anteriores[2].datos == evaluacion {
            for nombre in ["feed.json", "feed.json.sig",
                           "feed.eval.json"] {
                RutasJuego.excluirDeCopia(
                    archivoCache(nombre))
            }
            return
        }
        do {
            try feed.write(to: archivoCache("feed.json"),
                           options: .atomic)
            try Data(firmaHex.utf8).write(
                to: archivoCache("feed.json.sig"),
                options: .atomic)
            try evaluacion.write(
                to: archivoCache("feed.eval.json"),
                options: .atomic)
        } catch {
            for anterior in anteriores {
                let archivo = archivoCache(anterior.nombre)
                if let datos = anterior.datos {
                    try? datos.write(to: archivo,
                                     options: .atomic)
                } else {
                    // Anterior ilegible/enlace/enorme
                    // (r242-08.1): no había instantánea
                    // usable que reponer, pero dejar el
                    // archivo nuevo junto a la firma/eval
                    // viejos mezclaba el trío y la
                    // instantánea guardada se rechazaba
                    // por firma que no casa. Fuera el
                    // nuevo: queda como antes, sin trío
                    // usable, y buscar de nuevo lo repone.
                    _ = borrarSoloArchivo(archivo)
                }
            }
            // r268 (05-2): la vuelta atras se verifica,
            // como la del kit instalado (r242) y la de
            // trucos (r217): si reponer un anterior
            // tambien fallo (disco lleno, la causa
            // probable del fallo original), el trio
            // mezclado se ensenaba como instantanea
            // sin verificar con sus entradas. Sin
            // mezcla: fuera el trio y buscar de nuevo
            // lo repone; lo anterior ya se perdio al
            // fallar su reposicion.
            let repuesto = anteriores.allSatisfy {
                anterior in
                let archivo = archivoCache(anterior.nombre)
                if let datos = anterior.datos {
                    return !PartidasJuegoView
                            .esEnlace(archivo)
                        && archivo.datosSiNoPasaDe(
                            datos.count) == datos
                }
                return !FileManager.default
                        .fileExists(atPath: archivo.path)
                    && !PartidasJuegoView
                        .esEnlace(archivo)
            }
            if !repuesto {
                for anterior in anteriores {
                    _ = borrarSoloArchivo(
                        archivoCache(anterior.nombre))
                }
            }
            throw error
        }
        // Caché regenerable fuera de la copia; la
        // escritura atómica estrena archivo y la marca
        // no se hereda, así que se repite aquí (las
        // delegaciones/revocaciones de al lado sí van
        // en la copia: son el suelo de confianza).
        for nombre in ["feed.json", "feed.json.sig",
                       "feed.eval.json"] {
            RutasJuego.excluirDeCopia(archivoCache(nombre))
        }
    }
}

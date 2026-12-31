import Darwin
import Foundation

/// Formato `.pnc` del original (Peanuts Native 0.2.3,
/// `app/src/main/java/dev/peanuts/touch/Pnc.java` + `ControlsDoc.java`),
/// portado a Swift sin dependencias: zip v2 de verdad, no el JSON propio
/// que la traducción compartía hasta ahora.
///
/// - Versión 2: un zip con `controls.json`
///   (`{"format":"peanuts-controls","version":2,"revision":4,
///   "layout":…,"settings":{…},"games":{"<titleID>":{…}},
///   "source":{…},"pictures":{…},"designs":[…]}`), las skins en uso bajo
///   `skins/<carpeta>/` y el fondo propio del editor en
///   `editor/backdrop.jpg`. Una versión mayor se rechaza; una revisión
///   mayor se lee y lo que esta versión no conoce se conserva (`keep`,
///   hasta 64 KiB) y vuelve a salir al exportar, nunca se aplica.
/// - Versión 1 (0.2.0): el layout como texto JSON (`ControlsDoc`), con su
///   opacidad y tamaño dentro de `look`. Se sigue leyendo, como el
///   original; al exportar siempre sale v2.
/// - Límites del original: archivo ≤ 64 MiB, desempaquetado ≤ 96 MiB,
///   texto ≤ 4 MiB por entrada (una imagen, el tope de skin), ≤ 1024
///   entradas, ≤ 16 skins. Los nombres de entrada no se usan jamás como
///   ruta en disco aquí: todo vive en memoria hasta que la app decide.
///
/// El zip se escribe con entradas «stored» (sin comprimir): cualquier
/// lector zip —incluido el `ZipInputStream` del original— lo lee igual,
/// y un `.pnc` de controles pesa unos pocos KB. Al leer se acepta
/// también «deflate», que es lo que escribe el original.
enum FormatoPncV2 {
    static let version = 2
    static let revision = 4
    static let entrada = "controls.json"
    static let carpetaSkins = "skins/"
    static let fondoEditor = "editor/backdrop.jpg"
    static let maxSkins = 16
    static let maxEntradas = 1024
    static let maxArchivo = 64 << 20
    static let maxDesempaquetado = 96 << 20
    static let maxTexto = 4 << 20
    /// Tope de una imagen de skin (`SkinZip.MAX_PICTURE` del original).
    static let maxImagen = 8 << 20
    static let maxKeep = 64 << 10

    /// Errores con las palabras para el jugador, en español, como el
    /// original los dice en inglés («This file is not…»).
    enum ErrorPnc: Error, Equatable {
        case noEsDisposicion
        case versionMasNueva
        case danado(String)
        case zipIlegible
        case demasiadosArchivos
        case demasiadoGrande(String)

        var texto: String {
            switch self {
            case .noEsDisposicion:
                return "Este archivo no es una disposición del mando en pantalla."
            case .versionMasNueva:
                return "Esta disposición la hizo una versión más nueva de Peanuts. Actualiza la app para usarla."
            case .danado(let que):
                return "Esta disposición no se puede usar: \(que)."
            case .zipIlegible:
                return "Este zip no se puede leer."
            case .demasiadosArchivos:
                return "Este zip guarda más de \(numeroEspanol(FormatoPncV2.maxEntradas)) archivos: no es de un mando." // r267-07.2
            case .demasiadoGrande(let que):
                return que
            }
        }
    }

    /// Todo lo que guarda un `.pnc`, en la forma del `Bundle` original.
    struct Paquete {
        /// Layout para todos los juegos; nil si el archivo no trae.
        var layout: DocumentoControles?
        /// Ajustes del mando para todos los juegos, ya tipados
        /// (solo claves conocidas de `ajustesConocidos`).
        var ajustes: [String: ValorJSON] = [:]
        /// Layout propio de cada juego, por title ID en mayúsculas.
        var juegos: [String: DocumentoControles] = [:]
        /// Ajustes propios de cada juego (claves `porJuego`).
        var ajustesJuego: [String: [String: ValorJSON]] = [:]
        /// Otras disposiciones con nombre de cada juego.
        var preajustes: [String: [DocumentoControles]] = [:]
        /// De dónde se convirtió (`from`/`file`), si lo dice.
        var origen: [String: String] = [:]
        /// Skins por carpeta: nombre de archivo → bytes.
        var skins: [String: [String: Data]] = [:]
        /// Lo que venía y no tiene sitio aquí, nombrado para el jugador.
        var quedaFuera: [String] = []
        /// Un `.pnc` entero v2: los ajustes que no trae vuelven a su
        /// valor por defecto al aplicarlo (lo decide quien aplica).
        var entero: Bool = false
        var revisionArchivo: Int = FormatoPncV2.revision
        /// Lo que el archivo traía y esta versión no conoce, con la
        /// forma del propio archivo; se conserva y se reexporta.
        var keep: [String: ValorJSON] = [:]
        /// Sitio de la foto del juego por forma de pantalla, {x, y} 0…1.
        var fotos: [String: (x: Double, y: Double)] = [:]
        /// Diseños de color guardados, por nombre y en su orden.
        var disenos: [(nombre: String, look: DocumentoControles.Look)] = []
        /// Fondo propio del editor (JPEG/PNG), si venía y es imagen.
        var fondo: Data?
    }

    /// Ajustes del mando que un archivo puede traer, con su tipo
    /// (`Pnc.SETTINGS`): f decimal, i entero, b sí/no, s texto.
    static let ajustesConocidos: [String: Character] = {
        var m: [String: Character] = [
            "mode": "i", "button": "b", "hide_after": "i", "scale": "f",
            "opacity": "f", "fit": "b", "haptics": "b", "haptic_feel": "s",
            "haptic_own": "s", "haptic_strength": "f", "beside": "b",
            "stick_l": "s", "stick_r": "s", "invert_y": "b",
            "invert_x": "b", "swipe": "f", "skin": "s", "grid": "b",
            "grid_size": "i", "backdrop": "s",
        ]
        for base in ["spacing_x", "spacing_y", "offset_x", "offset_y"] {
            m[base + "@landscape"] = "f"
            m[base + "@portrait"] = "f"
        }
        return m
    }()

    /// Los ajustes que un juego puede tener propios
    /// (`ControllerSettings.PER_GAME`).
    static let ajustesPorJuego: [String] = [
        "mode", "button", "hide_after", "scale", "opacity", "fit",
        "haptics", "haptic_feel", "haptic_own", "haptic_strength", "beside",
        "stick_l", "stick_r", "invert_y", "invert_x", "swipe", "skin",
    ]

    private static let camposRaiz: Set<String> = [
        "format", "version", "revision", "layout", "settings", "games",
        "source", "pictures", "designs",
    ]
    private static let camposJuego: Set<String> = ["layout", "settings", "presets"]

    // MARK: - Leer

    /// Un archivo elegido por el jugador: zip v2 o texto v1.
    /// RetroArch/ARMSX2 los convierte ImportarMandos antes de aquí;
    /// un zip sin `controls.json` se rechaza con las palabras del
    /// original para «no es una disposición», sin fingir que se leyó.
    static func leer(_ datos: Data) throws -> Paquete {
        guard datos.count <= maxArchivo else {
            throw ErrorPnc.demasiadoGrande(
                "Este archivo pasa de \(maxArchivo >> 20) MB: no es de un mando.")
        }
        if esZip(datos) {
            let entradas = try entradasZip(datos)
            guard let controles = entradas[entrada] else {
                throw ErrorPnc.noEsDisposicion
            }
            return try version2(controles: controles, entradas: entradas)
        }
        var texto = String(decoding: datos, as: UTF8.self)
        if texto.hasPrefix("\u{FEFF}") { texto.removeFirst() }
        var paquete = Paquete()
        paquete.layout = try DocumentoControles.leer(texto: texto)
        return paquete
    }

    static func esZip(_ datos: Data) -> Bool {
        datos.count >= 4 && datos[0] == 0x50 && datos[1] == 0x4B
            && datos[2] == 0x03 && datos[3] == 0x04
    }

    private static func version2(controles: Data,
                                 entradas: [String: Data]) throws -> Paquete {
        guard let raiz = try? ValorJSON.decodificar(controles),
              case .objeto(let m) = raiz,
              m["format"]?.texto == DocumentoControles.formato
        else { throw ErrorPnc.noEsDisposicion }
        guard let v = m["version"]?.entero, v >= 2 else {
            throw ErrorPnc.danado("su versión no es una")
        }
        guard v <= version else { throw ErrorPnc.versionMasNueva }

        var paquete = Paquete()
        paquete.entero = true
        paquete.revisionArchivo = m["revision"]?.entero ?? 2
        for (clave, valor) in m where !camposRaiz.contains(clave) {
            paquete.keep[clave] = valor
        }
        if case .objeto(let layout)? = m["layout"] {
            paquete.layout = try DocumentoControles.leer(objeto: layout)
        }
        if case .objeto(let ajustes)? = m["settings"] {
            paquete.ajustes = tipados(ajustes, claves: Set(ajustesConocidos.keys))
            let otros = desconocidos(ajustes, claves: Set(ajustesConocidos.keys))
            if !otros.isEmpty { paquete.keep["settings"] = .objeto(otros) }
        }
        if case .objeto(let juegos)? = m["games"] {
            // Tope de juegos procesados: miles de title ID
            // en 4 MiB se parseaban todos (layout y
            // preajustes de cada uno) y colgaban importar.
            if juegos.count > 512 {
                paquete.quedaFuera.append(
                    "las disposiciones de " + textoCantidad(juegos.count - 512, "juego", "juegos") + " más (se guardan 512)")
            }
            var tidsVistos: Set<String> = []
            for clave in juegos.keys.sorted(by: antesUTF16).prefix(512) {
                guard let valor = juegos[clave] else { continue }
                // Solo ASCII (r223-07.1): uppercased()
                // expandía la ligadura «ﬀ» a «FF» y una
                // clave de 15 caracteres fabricaba el
                // title ID de otro juego, cuya
                // disposición/ajustes se le aplicaban.
                let tid = mayusculasASCII(clave)
                guard esTitleID(tid), case .objeto(let juego) = valor else { continue }
                // El mismo juego en dos cajas (r222-07.2):
                // las dos claves caían en el mismo tid y
                // la segunda pisaba ajustes/preajustes/
                // disposición de la primera. En orden
                // UTF-16 la forma canónica en mayúsculas
                // va primero: manda ella, como en
                // r221-07.1, y la gemela no pisa nada.
                guard tidsVistos.insert(tid).inserted
                else { continue }
                var keepJuego: [String: ValorJSON] = [:]
                for (campo, dato) in juego where !camposJuego.contains(campo) {
                    keepJuego[campo] = dato
                }
                if case .objeto(let ajustes)? = juego["settings"] {
                    let otros = desconocidos(ajustes, claves: Set(ajustesPorJuego))
                    if !otros.isEmpty { keepJuego["settings"] = .objeto(otros) }
                    paquete.ajustesJuego[tid] = tipados(ajustes, claves: Set(ajustesPorJuego))
                }
                if !keepJuego.isEmpty {
                    var keepJuegos: [String: ValorJSON] = [:]
                    if case .objeto(let previos)? = paquete.keep["games"] {
                        keepJuegos = previos
                    }
                    keepJuegos[tid] = .objeto(keepJuego)
                    paquete.keep["games"] = .objeto(keepJuegos)
                }
                if let preajustes = juego["presets"] {
                    guard case .lista(let lista) = preajustes else {
                        throw ErrorPnc.danado("las disposiciones de un juego no son una lista")
                    }
                    // Solo 32 se parsean: antes se parseaba
                    // la lista entera y luego se tiraba.
                    if lista.count > 32 {
                        paquete.quedaFuera.append(
                            "\(numeroEspanol(lista.count - 32)) disposiciones con nombre más de un juego (se guardan 32)")
                    }
                    var docs: [DocumentoControles] = []
                    docs.reserveCapacity(min(32, lista.count)) // r137 (06-6)
                    for elemento in lista.prefix(32) {
                        guard case .objeto(let doc) = elemento else {
                            throw ErrorPnc.danado("una disposición con nombre de un juego no es una disposición")
                        }
                        docs.append(try DocumentoControles.leer(objeto: doc))
                    }
                    if !docs.isEmpty { paquete.preajustes[tid] = docs }
                }
                if case .objeto(let layout)? = juego["layout"] {
                    let doc = try DocumentoControles.leer(objeto: layout)
                    if !doc.pantallas.isEmpty { paquete.juegos[tid] = doc }
                }
            }
        }
        if case .objeto(let origen)? = m["source"] {
            // Orden fijo: con más de 8 claves, cuáles
            // entraban lo decidía el diccionario (r55).
            for clave in origen.keys.sorted(by: antesUTF16)
            where paquete.origen.count < 8 {
                guard let valor = origen[clave] else { continue }
                if let texto = valor.texto, clave.count <= 64,
                   texto.count <= 256 {
                    paquete.origen[clave] = texto
                }
            }
        }
        if let fotos = m["pictures"] {
            guard case .objeto(let mapa) = fotos else {
                throw ErrorPnc.danado("los sitios de su foto no son una lista de pantallas")
            }
            for (forma, valor) in mapa {
                guard DocumentoControles.esForma(forma),
                      case .objeto(let xy) = valor,
                      let x = xy["x"]?.numero, let y = xy["y"]?.numero
                else {
                    throw ErrorPnc.danado("el sitio de la foto en la pantalla \(textoSeguroAcotado(forma, maximo: 64)) no es uno")
                }
                guard (0...1).contains(x), (0...1).contains(y) else {
                    throw ErrorPnc.danado("el sitio de la foto en la pantalla \(textoSeguroAcotado(forma, maximo: 64)) está fuera de la pantalla")
                }
                paquete.fotos[forma] = (x, y)
            }
        }
        if let disenos = m["designs"] {
            guard case .lista(let lista) = disenos else {
                throw ErrorPnc.danado("sus diseños guardados no son una lista")
            }
            if lista.count > 128 {
                paquete.quedaFuera.append(
                    textoCantidad(lista.count - 128, "diseño", "diseños") + " de color más (se guardan 128)")
            }
            for elemento in lista.prefix(128) {
                guard case .objeto(let diseno) = elemento,
                      let nombre = diseno["name"]?.texto.map {
                          ModsYTrucosAplicados
                              .nombreVisibleSeguro($0)
                              .trimmingCharacters(
                                  in: .whitespaces)
                      },
                      // r266 (06-3): solo U+2800/
                      // U+FFFC pasaba el recorte
                      // de blancos y el diseno
                      // salia en blanco.
                      !DocumentoControles
                          .enBlancoVisible(nombre),
                      nombre.count <= 64,
                      case .objeto(let look)? = diseno["look"]
                else {
                    throw ErrorPnc.danado("un diseño guardado no tiene nombre o no tiene colores")
                }
                paquete.disenos.append((nombre, try DocumentoControles.leerLook(look)))
            }
        }
        if let fondo = entradas[fondoEditor] {
            let esImagen = fondo.count >= 4
                && ((fondo[0] == 0xFF && fondo[1] == 0xD8)
                    || (fondo[0] == 0x89 && fondo[1] == 0x50
                        && fondo[2] == 0x4E && fondo[3] == 0x47))
            if esImagen && fondo.count <= maxImagen {
                paquete.fondo = fondo
            } else {
                paquete.quedaFuera.append(
                    "su foto de fondo del editor (no es una imagen que esta versión lea)")
            }
        }
        if !paquete.keep.isEmpty,
           (try? ValorJSON.codificar(.objeto(paquete.keep)))?.count ?? 0 > maxKeep {
            paquete.keep = [:]
            paquete.quedaFuera.append(
                "lo que esta versión no conoce del archivo (demasiado grande para guardarlo)")
        }
        var skinsVistas: Set<String> = []
        skinsVistas.reserveCapacity(entradas.count) // r137 (06-7)
        // Carpeta canónica por clave APFS
        // (r224-07.4): el dedup era por ruta
        // entera, así «Foo/a.png» y
        // «foo/b.png» entraban como dos
        // skins siendo la misma carpeta en
        // APFS/al extraer, y el ajuste
        // «skin» nombraba una u otra.
        var carpetaSkinPorClave: [String: String] = [:]
        // Orden fijo: la gemela Foo/foo que sobrevive y
        // las que caben bajo maxSkins las decidía el
        // orden del diccionario, no el archivo (r55).
        for nombre in entradas.keys.sorted(by: antesUTF16)
        where nombre.hasPrefix(carpetaSkins) {
            guard let bytes = entradas[nombre] else { continue }
            let partes = nombre.dropFirst(carpetaSkins.count)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard partes.count == 2,
                  esNombreLlano(String(partes[0])),
                  esNombreLlano(String(partes[1])) else { continue }
            // «Foo»/«foo» y NFC/NFD son la misma carpeta
            // en APFS y al extraer en Android: dos skins
            // así se pisaban y el ajuste «skin» nombraba
            // una u otra según el orden del diccionario.
            let claveSkin = nombre
                .folding(options: [.caseInsensitive],
                         locale: nil)
                .precomposedStringWithCanonicalMapping
            guard skinsVistas.insert(claveSkin).inserted
            else { continue }
            let carpeta = String(partes[0])
            let claveCarpeta = ModKits.claveAPFS(carpeta)
            if let canonica =
                carpetaSkinPorClave[claveCarpeta] {
                // Gemela de carpeta ya vista:
                // manda la primera en orden
                // UTF-16 y esta no entra como
                // segunda skin (r224-07.4).
                guard canonica == carpeta
                else { continue }
            } else {
                carpetaSkinPorClave[claveCarpeta] =
                    carpeta
            }
            if paquete.skins[carpeta] == nil && paquete.skins.count >= maxSkins {
                throw ErrorPnc.demasiadoGrande(
                    "Este archivo guarda más de \(maxSkins) skins.")
            }
            paquete.skins[carpeta, default: [:]][String(partes[1])] = bytes
        }
        let bytesSkins = paquete.skins.values
            .flatMap { $0.values }.reduce(0) { $0 + $1.count }
        guard bytesSkins <= maxDesempaquetado else {
            throw ErrorPnc.demasiadoGrande(
                "Sus skins pasan de \(maxDesempaquetado >> 20) MB juntas: no son de un mando.")
        }
        if paquete.layout == nil && paquete.skins.isEmpty
            && paquete.ajustes.isEmpty && paquete.juegos.isEmpty {
            throw ErrorPnc.noEsDisposicion
        }
        return paquete
    }

    /// Un valor con el tipo de su ajuste, o nil si no lo es
    /// (`Pnc.typed`): f decimal finito, i entero, b sí/no, s texto ≤ 256.
    static func tipado(_ clave: String, _ valor: ValorJSON) -> ValorJSON? {
        guard let tipo = ajustesConocidos[clave] else { return nil }
        switch tipo {
        case "f":
            guard let n = valor.numero, n.isFinite else { return nil }
            return .numero(n)
        case "i":
            guard let n = valor.numero, n == n.rounded(), abs(n) < 1e9
            else { return nil }
            return .numero(n)
        case "b":
            guard case .booleano = valor else { return nil }
            return valor
        default:
            guard let texto = valor.texto, texto.count <= 256 else { return nil }
            return valor
        }
    }

    private static func tipados(_ mapa: [String: ValorJSON],
                                claves: Set<String>) -> [String: ValorJSON] {
        var salida: [String: ValorJSON] = [:]
        for (clave, valor) in mapa where claves.contains(clave) {
            if let tipado = tipado(clave, valor) { salida[clave] = tipado }
        }
        return salida
    }

    private static func desconocidos(_ mapa: [String: ValorJSON],
                                     claves: Set<String>) -> [String: ValorJSON] {
        mapa.filter { !claves.contains($0.key) }
    }

    /// Hex ASCII de verdad en todo el alcance (r50):
    /// isHexDigit a secas acepta el hex de ancho completo
    /// («ＡＢ…»), que luego no casa con catálogo, carpetas
    /// ni huellas y salía como ID válido muerto, igual que
    /// MiiCharInfo ya cerraba para el create ID.
    static func esTitleID(_ texto: String) -> Bool {
        texto.count == 16 && texto.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Nombre llano de skin/archivo (`SkinZip.plain`): sin rutas, sin
    /// puntos de carpeta, sin caracteres de control.
    static func esNombreLlano(_ nombre: String) -> Bool {
        // Controles/invisibles/bidi también fuera (el
        // comentario lo prometía y el código no lo
        // miraba): una carpeta de skin con salto o
        // U+202E se pintaba disfrazada en «queda
        // fuera» y al reexportar viajaba tal cual.
        // Y tope de bytes: un nombre de 64 KiB de zip
        // no es una skin (r54).
        !nombre.isEmpty && nombre.utf8.count <= 255
            && !nombre.hasPrefix(".")
            && !nombre.contains("/") && !nombre.contains("\\")
            && !nombre.contains(":") && !nombre.contains("..")
            && nombre.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
                    && !ModsYTrucosAplicados.esInvisible($0)
            }
    }

    // MARK: - Escribir

    /// El paquete como archivo v2: `controls.json` primero, luego las
    /// skins y el fondo, como `Pnc.write`. Lo desconocido (`keep`)
    /// vuelve a su sitio sin pisar nada de esta versión.
    static func escribir(_ paquete: Paquete) throws -> Data {
        var raiz: [String: ValorJSON] = [
            "format": .texto(DocumentoControles.formato),
            "version": .numero(Double(version)),
            "revision": .numero(Double(revision)),
        ]
        if let layout = paquete.layout {
            raiz["layout"] = .objeto(layout.objetoJSON())
        }
        if !paquete.ajustes.isEmpty {
            raiz["settings"] = .objeto(paquete.ajustes)
        }
        var ids = Set(paquete.juegos.keys)
        ids.formUnion(paquete.ajustesJuego.keys)
        ids.formUnion(paquete.preajustes.keys)
        if !ids.isEmpty {
            var juegos: [String: ValorJSON] = [:]
            for id in ids.sorted(by: antesUTF16) {
                var juego: [String: ValorJSON] = [:]
                if let layout = paquete.juegos[id] {
                    juego["layout"] = .objeto(layout.objetoJSON())
                }
                if let preajustes = paquete.preajustes[id] {
                    juego["presets"] = .lista(preajustes.map { .objeto($0.objetoJSON()) })
                }
                if let ajustes = paquete.ajustesJuego[id], !ajustes.isEmpty {
                    juego["settings"] = .objeto(ajustes)
                }
                juegos[id] = .objeto(juego)
            }
            raiz["games"] = .objeto(juegos)
        }
        if !paquete.origen.isEmpty {
            raiz["source"] = .objeto(paquete.origen.mapValues { .texto($0) })
        }
        if !paquete.fotos.isEmpty {
            raiz["pictures"] = .objeto(paquete.fotos.mapValues {
                .objeto(["x": .numero($0.x), "y": .numero($0.y)])
            })
        }
        if !paquete.disenos.isEmpty {
            raiz["designs"] = .lista(paquete.disenos.map {
                .objeto(["name": .texto($0.nombre),
                         "look": .objeto(DocumentoControles.objetoLook($0.look))])
            })
        }
        fusionar(keep: paquete.keep, en: &raiz)

        var entradas: [(nombre: String, datos: Data)] = [
            (entrada, try ValorJSON.codificar(.objeto(raiz))),
        ]
        for carpeta in paquete.skins.keys.sorted(by: antesUTF16) {
            guard let archivos = paquete.skins[carpeta] else { continue }
            for archivo in archivos.keys.sorted(by: antesUTF16) {
                guard let datos = archivos[archivo] else { continue }
                entradas.append((carpetaSkins + carpeta + "/" + archivo, datos))
            }
        }
        if let fondo = paquete.fondo {
            entradas.append((fondoEditor, fondo))
        }
        return try ZipPnc.escribir(entradas)
    }

    /// `keep` dentro del archivo que se escribe: lo que falta se añade,
    /// un objeto en ambos se fusiona igual; nada propio se pisa.
    private static func fusionar(keep: [String: ValorJSON],
                                 en destino: inout [String: ValorJSON]) {
        for (clave, valor) in keep {
            if destino[clave] == nil {
                destino[clave] = valor
            } else if case .objeto(var actual)? = destino[clave],
                      case .objeto(let guardado) = valor {
                fusionar(keep: guardado, en: &actual)
                destino[clave] = .objeto(actual)
            }
        }
    }

    // MARK: - Zip (leer, con los límites del original)

    /// Las entradas de un zip por su ruta, con los límites de
    /// `Pnc.entries`: ≤ 1024, imagen ≤ 8 MiB, resto ≤ 4 MiB,
    /// desempaquetado ≤ 96 MiB. La primera entrada con un nombre gana.
    private static func entradasZip(_ datos: Data) throws -> [String: Data] {
        // Tope total AL INFLAR: sin él, 1025 entradas de
        // 96 MiB se inflaban y retenían todas antes de que
        // el total de abajo rechazara el zip (OOM).
        let crudas = try ZipPnc.leer(
            datos, maximoTotal: maxDesempaquetado)
        var salida: [String: Data] = [:]
        var total = 0
        for (nombreCrudo, bytes) in crudas {
            var nombre = nombreCrudo.replacingOccurrences(of: "\\", with: "/")
            while nombre.hasPrefix("/") { nombre.removeFirst() }
            if nombre.hasSuffix("/") { continue }        // carpeta
            if salida[nombre] != nil { continue }
            guard salida.count < maxEntradas else {
                throw ErrorPnc.demasiadosArchivos
            }
            let esImagen = ["png", "webp", "jpg", "jpeg"].contains {
                nombre.lowercased().hasSuffix("." + $0)
            }
            let tope = esImagen ? maxImagen : maxTexto
            guard bytes.count <= tope else {
                throw ErrorPnc.demasiadoGrande(
                    "\(textoSeguroAcotado(nombre, maximo: 128)) pasa de \(tope >> 20) MB: no es de un mando.")
            }
            total += bytes.count
            guard total <= maxDesempaquetado else {
                throw ErrorPnc.demasiadoGrande(
                    "Este zip desempaqueta a más de \(maxDesempaquetado >> 20) MB: no es de un mando.")
            }
            salida[nombre] = bytes
        }
        return salida
    }
}

/// Un valor JSON cualquiera, para conservar lo que esta versión no
/// conoce sin perder su forma. Los números viajan como `Double`; un
/// entero se escribe sin decimales, como el `Json` del original.
enum ValorJSON: Equatable {
    case nulo
    case booleano(Bool)
    case numero(Double)
    case texto(String)
    case lista([ValorJSON])
    case objeto([String: ValorJSON])

    var texto: String? {
        if case .texto(let valor) = self { return valor }
        return nil
    }
    var numero: Double? {
        if case .numero(let valor) = self { return valor }
        return nil
    }
    var entero: Int? {
        guard let valor = numero, valor == valor.rounded(),
              abs(valor) < 9e15 else { return nil }
        return Int(valor)
    }
    var booleano: Bool? {
        if case .booleano(let valor) = self { return valor }
        return nil
    }

    static func decodificar(_ datos: Data) throws -> ValorJSON {
        // Como Pnc.text del original: reemplazo U+FFFD y
        // BOM fuera. JSONDecoder estricto rechazaba el
        // controls.json entero por un byte Latin-1 en el
        // nombre (o por el BOM de un editor de Windows)
        // y allí la disposición importaba (r52).
        var texto = ModKits.textoJavaUTF8(datos)
        if texto.hasPrefix("\u{FEFF}") { texto.removeFirst() }
        // ValorJSON es recursivo (r68): un controls.json
        // con decenas de miles de «[[[[…» (cabe en el
        // tope de texto) desbordaba la pila al importar
        // en vez de rechazarse como dañado.
        guard !anidamientoExcesivo(texto) else {
            throw FormatoPncV2.ErrorPnc.danado(
                "el JSON anida demasiado")
        }
        return try JSONDecoder().decode(
            ValorJSON.self, from: Data(texto.utf8))
    }

    /// Más de 256 niveles de []/{} fuera de cadenas,
    /// como el lector de companion (r68).
    static func anidamientoExcesivo(
        _ texto: String) -> Bool {
        var nivel = 0
        var enCadena = false
        var escapado = false
        for c in texto {
            if enCadena {
                if escapado { escapado = false }
                else if c == "\\" { escapado = true }
                else if c == "\"" { enCadena = false }
            } else if c == "\"" { enCadena = true }
            else if c == "[" || c == "{" {
                nivel += 1
                if nivel > 256 { return true }
            } else if c == "]" || c == "}" {
                nivel = max(0, nivel - 1)
            }
        }
        return false
    }

    /// El mismo tope sobre bytes, sin convertir a
    /// String: para el JSON de estado (64 MiB), el
    /// catálogo companion de red (16 MiB) y demás
    /// entradas no confiables que se parseaban sin
    /// guarda —el gemelo que r68 dejó fuera del
    /// .pnc— (r69). En UTF-8 ningún byte de un
    /// carácter multibyte es comilla, barra ni
    /// corchete, así que el barrido es el mismo.
    static func anidamientoExcesivo(_ datos: Data) -> Bool {
        var nivel = 0
        var enCadena = false
        var escapado = false
        for b in datos {
            if enCadena {
                if escapado { escapado = false }
                else if b == 0x5C { escapado = true }
                else if b == 0x22 { enCadena = false }
            } else if b == 0x22 { enCadena = true }
            else if b == 0x5B || b == 0x7B {
                nivel += 1
                if nivel > 256 { return true }
            } else if b == 0x5D || b == 0x7D {
                nivel = max(0, nivel - 1)
            }
        }
        return false
    }

    static func codificar(_ valor: ValorJSON) throws -> Data {
        let codificador = JSONEncoder()
        codificador.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try codificador.encode(valor)
    }
}

extension ValorJSON: Codable {
    init(from decoder: Decoder) throws {
        let contenedor = try decoder.singleValueContainer()
        if contenedor.decodeNil() {
            self = .nulo
        } else if let valor = try? contenedor.decode(Bool.self) {
            self = .booleano(valor)
        } else if let valor = try? contenedor.decode(Double.self) {
            self = .numero(valor)
        } else if let valor = try? contenedor.decode(String.self) {
            self = .texto(valor)
        } else if let valor = try? contenedor.decode([ValorJSON].self) {
            self = .lista(valor)
        } else {
            self = .objeto(try contenedor.decode([String: ValorJSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var contenedor = encoder.singleValueContainer()
        switch self {
        case .nulo: try contenedor.encodeNil()
        case .booleano(let valor): try contenedor.encode(valor)
        case .numero(let valor):
            if valor == valor.rounded(), abs(valor) < 9e15 {
                try contenedor.encode(Int64(valor))
            } else {
                try contenedor.encode(valor)
            }
        case .texto(let valor): try contenedor.encode(valor)
        case .lista(let valor): try contenedor.encode(valor)
        case .objeto(let valor): try contenedor.encode(valor)
        }
    }
}

/// El documento de controles del original (`ControlsDoc`, versión 1):
/// un look y una lista de controles por forma de pantalla («20x9»).
/// Los campos que esta versión no conoce se conservan donde estaban
/// (`extra`) y vuelven a salir al escribir, como en el original.
struct DocumentoControles: Equatable {
    static let formato = "peanuts-controls"
    static let version = 1
    static let maxAnfitrion = 24
    /// Cada control de una disposición, en el orden del original.
    static let ids = ["zl", "l", "zr", "r", "minus", "plus", "stick_l",
                      "dpad", "l3", "a", "b", "x", "y", "stick_r", "r3",
                      "home", "capture"]
    /// Los botones de Switch que un control puede pulsar.
    static let pulsaciones = ["a", "b", "x", "y", "l3", "r3", "l", "r",
                              "zl", "zr", "plus", "minus", "left", "up",
                              "right", "down"]

    struct Look: Equatable {
        var preset: String = "default"
        var base: String?
        var colores: [String: String] = [:]
        /// Opacidad y tamaño generales; nil = no vienen (en v2 van en
        /// los ajustes, en un archivo v1 vienen aquí).
        var opacidad: Double?
        var tamano: Double?
        var extra: [String: ValorJSON] = [:]
    }

    struct Control: Equatable {
        var id: String
        var tipo: String            // button / dpad / stick / home / capture
        var pulsa: [String]?        // solo botones
        var stick: String?          // left / right
        var modo: String?           // fixed / floating / hidden / swipe
        var estilo: String?         // cruceta: round / cross
        var brazo: Double = 1
        var ancho: Double = 1
        var alto: Double = 1
        var centro: Bool = false
        var color: String?
        var opacidad: Double?
        var turbo: Int = 0
        var turboSegundos: Int = 1
        var interruptor: Bool = false
        var macro: [PasoMacro]?
        var x: Double
        var y: Double
        var tamano: Double = 1
        var mostrado: Bool = true
        var extra: [String: ValorJSON] = [:]
    }

    struct PasoMacro: Equatable {
        var pulsa: [String]
        var mantiene: Int = 80
        var pausa: Int = 50
        var extra: [String: ValorJSON] = [:]
    }

    var nombre: String = "Mi disposición"
    var look = Look()
    var pantallas: [String: [Control]] = [:]
    var extra: [String: ValorJSON] = [:]
    var extraPantalla: [String: [String: ValorJSON]] = [:]

    /// En blanco visible (r266 06-3):
    /// blancos y U+2800/U+FFFC, que se
    /// pintan en blanco sin ser blanco
    /// (KitsPnk r120, r265 05-3).
    static func enBlancoVisible(
        _ texto: String) -> Bool {
        texto.unicodeScalars.allSatisfy({
            CharacterSet.whitespacesAndNewlines
                .contains($0)
                || $0.value == 0x2800
                || $0.value == 0xFFFC
        })
    }

    static func tipoDe(_ id: String) -> String? {
        switch id {
        case "dpad": return "dpad"
        case "stick_l", "stick_r": return "stick"
        case "home": return "home"
        case "capture": return "capture"
        default:
            if ids.contains(id) { return "button" }
            // extra1…extra99: un botón añadido que pulsa varios.
            if id.hasPrefix("extra") {
                let resto = id.dropFirst(5)
                if (1...2).contains(resto.count),
                   resto.allSatisfy({ $0.isASCII && $0.isNumber }),
                   resto.first != "0" { return "button" }
            }
            return nil
        }
    }

    static func esForma(_ texto: String) -> Bool {
        let partes = texto.split(separator: "x", omittingEmptySubsequences: false)
        guard partes.count == 2,
              (1...4).contains(partes[0].count),
              (1...4).contains(partes[1].count),
              let ancho = Int(partes[0]), let alto = Int(partes[1])
        else { return false }
        return ancho > 0 && alto > 0
    }

    static func esColor(_ texto: String) -> Bool {
        guard texto.hasPrefix("#") else { return false }
        let hex = texto.dropFirst()
        return (hex.count == 6 || hex.count == 8)
            && hex.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private static let camposDoc: Set<String> = ["format", "version", "name", "look", "screens"]
    private static let camposLook: Set<String> = ["preset", "base", "colors", "opacity", "size"]
    private static let camposControl: Set<String> = [
        "id", "kind", "presses", "stick", "mode", "x", "y", "size",
        "shown", "style", "arm", "wide", "tall", "centre", "color",
        "opacity", "turbo", "turboSeconds", "toggle", "macro",
    ]
    private static let camposPaso: Set<String> = ["presses", "hold", "pause"]

    typealias ErrorPnc = FormatoPncV2.ErrorPnc

    static func leer(texto: String) throws -> DocumentoControles {
        guard let datos = texto.data(using: .utf8),
              let raiz = try? ValorJSON.decodificar(datos),
              case .objeto(let objeto) = raiz
        else { throw ErrorPnc.noEsDisposicion }
        return try leer(objeto: objeto)
    }

    static func leer(objeto m: [String: ValorJSON]) throws -> DocumentoControles {
        guard m["format"]?.texto == formato else {
            throw ErrorPnc.noEsDisposicion
        }
        guard let v = m["version"]?.entero, v >= 1 else {
            throw ErrorPnc.danado("su versión no es una")
        }
        guard v <= version else { throw ErrorPnc.versionMasNueva }
        var doc = DocumentoControles()
        if let nombre = m["name"]?.texto {
            let seguro = ModsYTrucosAplicados
                .nombreVisibleSeguro(textoAcotado(
                    nombre, maximo: 128))
            // r266 (06-3): nombre vacio o en
            // blanco visible pisaba el
            // «Mi disposicion» por defecto y
            // la fila salia en blanco, como
            // el nombre companion de r262.
            if !enBlancoVisible(seguro) {
                doc.nombre = seguro
            }
        }
        if case .objeto(let look)? = m["look"] {
            doc.look = try leerLook(look)
        }
        doc.extra = m.filter { !camposDoc.contains($0.key) }
        if let pantallas = m["screens"] {
            guard case .objeto(let mapa) = pantallas else {
                throw ErrorPnc.danado("sus pantallas no son una lista de pantallas")
            }
            for (forma, valor) in mapa {
                guard esForma(forma) else {
                    throw ErrorPnc.danado("una pantalla no tiene tamaño (\(textoSeguroAcotado(forma, maximo: 64)))")
                }
                guard case .objeto(let pantalla) = valor,
                      case .lista(let lista)? = pantalla["controls"]
                else {
                    throw ErrorPnc.danado("la pantalla \(textoSeguroAcotado(forma, maximo: 64)) no tiene controles")
                }
                doc.pantallas[forma] = try controles(pantalla: forma, lista: lista)
                let extra = pantalla.filter { $0.key != "controls" }
                if !extra.isEmpty { doc.extraPantalla[forma] = extra }
            }
        }
        return doc
    }

    static func leerLook(_ m: [String: ValorJSON]) throws -> Look {
        var look = Look()
        if let preset = m["preset"]?.texto {
            let seguro = ModsYTrucosAplicados
                .nombreVisibleSeguro(textoAcotado(
                    preset, maximo: 64))
            // r266 (06-3): preset vacio o en
            // blanco visible pisaba el
            // «default» por defecto.
            if !enBlancoVisible(seguro) {
                look.preset = seguro
            }
        }
        if let base = m["base"]?.texto {
            guard esColor(base) else {
                throw ErrorPnc.danado("un color no es un color (\(textoSeguroAcotado(base, maximo: 64)))")
            }
            look.base = base
        }
        if case .objeto(let colores)? = m["colors"] {
            for (id, valor) in colores {
                let color = valor.texto ?? ""
                guard tipoDe(id) != nil else {
                    throw ErrorPnc.danado("un color es para un control que no tiene (\(textoSeguroAcotado(id, maximo: 64)))")
                }
                guard esColor(color) else {
                    throw ErrorPnc.danado("un color no es un color (\(textoSeguroAcotado(color, maximo: 64)))")
                }
                look.colores[id] = color
            }
        }
        if let opacidad = m["opacity"] {
            look.opacidad = try rango(opacidad, 0.1, 1,
                                      "la opacidad está fuera del 10 al 100 %")
        }
        if let tamano = m["size"] {
            look.tamano = try rango(tamano, 0.6, 1.5,
                                    "el tamaño general está fuera del 60 al 150 %")
        }
        look.extra = m.filter { !camposLook.contains($0.key) }
        return look
    }

    private static func rango(_ valor: ValorJSON, _ minimo: Double,
                              _ maximo: Double, _ que: String) throws -> Double {
        guard let numero = valor.numero,
              numero >= minimo - 1e-6, numero <= maximo + 1e-6
        else { throw ErrorPnc.danado(que) }
        return min(max(numero, minimo), maximo)
    }

    private static func entero(_ valor: ValorJSON, _ minimo: Int,
                               _ maximo: Int, _ que: String) throws -> Int {
        guard let numero = valor.entero,
              numero >= minimo, numero <= maximo
        else { throw ErrorPnc.danado(que) }
        return numero
    }

    private static func pulsacionesDe(_ id: String,
                                      _ lista: [ValorJSON]) throws -> [String] {
        var salida: [String] = []
        // r136 (06-9): sin repetidos y solo botones conocidos.
        salida.reserveCapacity(
            min(lista.count, pulsaciones.count))
        for elemento in lista {
            guard let boton = elemento.texto, pulsaciones.contains(boton) else {
                throw ErrorPnc.danado(
                    "el botón \(textoSeguroAcotado(id, maximo: 64)) pulsa un botón que la Switch no tiene (\(textoSeguroAcotado(elemento.texto ?? "?", maximo: 64)))")
            }
            if !salida.contains(boton) { salida.append(boton) }
        }
        return salida
    }

    private static func controles(pantalla: String,
                                  lista: [ValorJSON]) throws -> [Control] {
        var salida: [Control] = []
        var vistos: Set<String> = []
        salida.reserveCapacity(lista.count) // r136 (06-9)
        vistos.reserveCapacity(lista.count)
        var anfitrion = 0
        for elemento in lista {
            guard case .objeto(let m) = elemento,
                  let id = m["id"]?.texto, let tipo = tipoDe(id)
            else {
                let id: String = { if case .objeto(let m) = elemento {
                    return m["id"]?.texto ?? "?" } else { return "?" } }()
                throw ErrorPnc.danado("tiene un control que esta versión no conoce (\(textoSeguroAcotado(id, maximo: 64)))")
            }
            guard vistos.insert(id).inserted else {
                throw ErrorPnc.danado("el control \(textoSeguroAcotado(id, maximo: 64)) está dos veces en una pantalla")
            }
            if let declarado = m["kind"]?.texto, declarado != tipo {
                throw ErrorPnc.danado("el control \(textoSeguroAcotado(id, maximo: 64)) es del tipo equivocado")
            }
            var control = Control(id: id, tipo: tipo, x: 0, y: 0)
            if tipo == "button" {
                control.pulsa = pulsaciones.contains(id) ? [id] : []
            }
            if tipo == "stick" {
                control.stick = id == "stick_l" ? "left" : "right"
                control.modo = "fixed"
            }
            if tipo == "dpad" { control.estilo = "round" }
            control.x = try rango(m["x"] ?? .nulo, 0, 1,
                                  "el control \(textoSeguroAcotado(id, maximo: 64)) está colocado fuera de la pantalla")
            control.y = try rango(m["y"] ?? .nulo, 0, 1,
                                  "el control \(textoSeguroAcotado(id, maximo: 64)) está colocado fuera de la pantalla")
            if let tamano = m["size"] {
                control.tamano = try rango(tamano, 0.5, 4,
                                           "el control \(textoSeguroAcotado(id, maximo: 64)) tiene un tamaño fuera de 0,5 a 4,0")
            }
            if let mostrado = m["shown"] {
                guard let valor = mostrado.booleano else {
                    throw ErrorPnc.danado("el control \(textoSeguroAcotado(id, maximo: 64)) ni se muestra ni se oculta")
                }
                control.mostrado = valor
            }
            if tipo == "button" {
                if let pulsa = m["presses"] {
                    guard case .lista(let lista) = pulsa, !lista.isEmpty else {
                        throw ErrorPnc.danado("el botón \(textoSeguroAcotado(id, maximo: 64)) no pulsa nada")
                    }
                    control.pulsa = try pulsacionesDe(id, lista)
                } else if !pulsaciones.contains(id) {
                    throw ErrorPnc.danado("el botón \(textoSeguroAcotado(id, maximo: 64)) no pulsa nada")
                }
                if let turbo = m["turbo"] {
                    let segundos = try m["turboSeconds"].map {
                        try entero($0, 1, 60,
                                   "el botón \(textoSeguroAcotado(id, maximo: 64)) cuenta su turbo en un tiempo fuera de 1 a 60 segundos")
                    } ?? 1
                    control.turbo = try entero(
                        turbo, 0, 30 * segundos,
                        "el botón \(textoSeguroAcotado(id, maximo: 64)) tiene un turbo fuera de 0 a 30 pulsaciones por segundo")
                    if control.turbo > 0 { control.turboSegundos = segundos }
                }
                if let interruptor = m["toggle"] {
                    guard let valor = interruptor.booleano else {
                        throw ErrorPnc.danado("el botón \(textoSeguroAcotado(id, maximo: 64)) ni se queda encendido tras un toque ni no")
                    }
                    control.interruptor = valor
                }
                if let macro = m["macro"] {
                    control.macro = try leerMacro(id, macro)
                    control.turbo = 0
                    control.turboSegundos = 1
                    control.interruptor = false
                }
            }
            if tipo == "stick", let modo = m["mode"]?.texto {
                guard ["fixed", "floating", "hidden", "swipe"].contains(modo),
                      modo != "swipe" || id == "stick_r"
                else {
                    throw ErrorPnc.danado("el stick \(textoSeguroAcotado(id, maximo: 64)) tiene un modo que no puede tener (\(textoSeguroAcotado(modo, maximo: 64)))")
                }
                control.modo = modo
            }
            if tipo == "dpad" {
                if m["style"]?.texto == "cross" { control.estilo = "cross" }
                let fuera = "la cruceta \(textoSeguroAcotado(id, maximo: 64)) tiene una forma fuera del 50 al 150 %"
                if let brazo = m["arm"] {
                    control.brazo = try rango(brazo, 0.5, 1.5, fuera)
                }
                if let ancho = m["wide"] {
                    control.ancho = try rango(ancho, 0.5, 1.5, fuera)
                }
                if let alto = m["tall"] {
                    control.alto = try rango(alto, 0.5, 1.5, fuera)
                }
                if let centro = m["centre"] {
                    guard let valor = centro.booleano else {
                        throw ErrorPnc.danado("el centro de la cruceta \(textoSeguroAcotado(id, maximo: 64)) ni está encendido ni apagado")
                    }
                    control.centro = valor
                }
            }
            if let color = m["color"] {
                guard let texto = color.texto, esColor(texto) else {
                    throw ErrorPnc.danado("el control \(textoSeguroAcotado(id, maximo: 64)) tiene un color que no es un color (\(textoSeguroAcotado(color.texto ?? "?", maximo: 64)))")
                }
                control.color = texto
            }
            if let opacidad = m["opacity"] {
                control.opacidad = try rango(opacidad, 0.1, 1,
                                             "el control \(textoSeguroAcotado(id, maximo: 64)) tiene una opacidad fuera del 10 al 100 %")
            }
            control.extra = m.filter { !camposControl.contains($0.key) }
            if tipo == "button" || tipo == "dpad" || tipo == "stick" {
                anfitrion += 1
                guard anfitrion <= maxAnfitrion else {
                    throw ErrorPnc.danado("la pantalla \(pantalla) tiene más de \(maxAnfitrion) controles")
                }
            }
            salida.append(control)
        }
        return salida
    }

    private static func leerMacro(_ id: String,
                                  _ valor: ValorJSON) throws -> [PasoMacro] {
        guard case .lista(let lista) = valor,
              !lista.isEmpty, lista.count <= 32
        else {
            throw ErrorPnc.danado("la macro del botón \(textoSeguroAcotado(id, maximo: 64)) no tiene de 1 a 32 pasos")
        }
        return try lista.map { elemento in
            guard case .objeto(let paso) = elemento,
                  case .lista(let pulsa)? = paso["presses"], !pulsa.isEmpty
            else {
                throw ErrorPnc.danado("la macro del botón \(textoSeguroAcotado(id, maximo: 64)) tiene un paso que no pulsa nada")
            }
            var salida = PasoMacro(pulsa: try pulsacionesDe(id, pulsa))
            if let mantiene = paso["hold"] {
                salida.mantiene = try entero(
                    mantiene, 10, 10000,
                    "la macro del botón \(textoSeguroAcotado(id, maximo: 64)) mantiene un paso fuera de 10 a 10.000 ms") // r265-08.2
            }
            if let pausa = paso["pause"] {
                salida.pausa = try entero(
                    pausa, 0, 10000,
                    "la macro del botón \(textoSeguroAcotado(id, maximo: 64)) tiene una pausa fuera de 0 a 10.000 ms") // r265-08.2
            }
            salida.extra = paso.filter { !camposPaso.contains($0.key) }
            return salida
        }
    }

    // MARK: Escribir

    /// 5 decimales, como el original: una centésima de píxel en una
    /// pantalla de 2400 px, para que un control vuelva donde estaba.
    private static func numero(_ valor: Double) -> ValorJSON {
        .numero((valor * 1e5).rounded() / 1e5)
    }

    static func objetoLook(_ look: Look) -> [String: ValorJSON] {
        var salida: [String: ValorJSON] = [
            "preset": .texto(look.preset),
            "base": look.base.map { .texto($0) } ?? .nulo,
            "colors": .objeto(look.colores.mapValues { .texto($0) }),
        ]
        if let opacidad = look.opacidad { salida["opacity"] = numero(opacidad) }
        if let tamano = look.tamano { salida["size"] = numero(tamano) }
        for (clave, valor) in look.extra where salida[clave] == nil {
            salida[clave] = valor
        }
        return salida
    }

    func objetoJSON() -> [String: ValorJSON] {
        var pantallasJSON: [String: ValorJSON] = [:]
        for (forma, controles) in pantallas {
            let lista: [ValorJSON] = controles.map { control in
                var objeto: [String: ValorJSON] = [
                    "id": .texto(control.id),
                    "kind": .texto(control.tipo),
                ]
                if control.tipo == "button" {
                    objeto["presses"] = .lista((control.pulsa ?? []).map { .texto($0) })
                }
                if control.turbo > 0 {
                    objeto["turbo"] = .numero(Double(control.turbo))
                    if control.turboSegundos != 1 {
                        objeto["turboSeconds"] = .numero(Double(control.turboSegundos))
                    }
                }
                if control.interruptor { objeto["toggle"] = .booleano(true) }
                if let macro = control.macro {
                    objeto["macro"] = .lista(macro.map { paso in
                        var objetoPaso: [String: ValorJSON] = [
                            "presses": .lista(paso.pulsa.map { .texto($0) }),
                            "hold": .numero(Double(paso.mantiene)),
                            "pause": .numero(Double(paso.pausa)),
                        ]
                        for (clave, valor) in paso.extra where objetoPaso[clave] == nil {
                            objetoPaso[clave] = valor
                        }
                        return .objeto(objetoPaso)
                    })
                }
                if control.tipo == "stick" {
                    objeto["stick"] = .texto(control.stick ?? "left")
                    objeto["mode"] = .texto(control.modo ?? "fixed")
                }
                if control.estilo == "cross" { objeto["style"] = .texto("cross") }
                if control.tipo == "dpad" {
                    if control.brazo != 1 { objeto["arm"] = Self.numero(control.brazo) }
                    if control.ancho != 1 { objeto["wide"] = Self.numero(control.ancho) }
                    if control.alto != 1 { objeto["tall"] = Self.numero(control.alto) }
                    if control.centro { objeto["centre"] = .booleano(true) }
                }
                objeto["x"] = Self.numero(control.x)
                objeto["y"] = Self.numero(control.y)
                objeto["size"] = Self.numero(control.tamano)
                objeto["shown"] = .booleano(control.mostrado)
                if let color = control.color { objeto["color"] = .texto(color) }
                if let opacidad = control.opacidad {
                    objeto["opacity"] = Self.numero(opacidad)
                }
                for (clave, valor) in control.extra where objeto[clave] == nil {
                    objeto[clave] = valor
                }
                return .objeto(objeto)
            }
            var pantalla: [String: ValorJSON] = ["controls": .lista(lista)]
            if let extra = extraPantalla[forma] {
                for (clave, valor) in extra where pantalla[clave] == nil {
                    pantalla[clave] = valor
                }
            }
            pantallasJSON[forma] = .objeto(pantalla)
        }
        var salida: [String: ValorJSON] = [
            "format": .texto(Self.formato),
            "version": .numero(Double(Self.version)),
            "name": .texto(nombre),
            "look": .objeto(Self.objetoLook(look)),
            "screens": .objeto(pantallasJSON),
        ]
        for (clave, valor) in extra where salida[clave] == nil {
            salida[clave] = valor
        }
        return salida
    }
}

/// Zip mínimo para el `.pnc`: escribe entradas «stored» y lee
/// «stored» y «deflate» (lo que escribe el original), comprobando el
/// CRC de cada entrada. Sin zip64: los topes del formato (64 MiB)
/// quedan muy por debajo.
enum ZipPnc {
    typealias ErrorPnc = FormatoPncV2.ErrorPnc

    static func escribir(_ entradas: [(nombre: String, datos: Data)])
        throws -> Data {
        // Sin zip64: un nombre de skin larguísimo o demasiadas
        // entradas desbordaban UInt16/UInt32 y crasheaban al
        // exportar en vez de rechazar el paquete. r281 (10-1):
        // el total tras la última entrada también cuenta: el
        // inicio del central pasaba de UInt32 y atrapaba.
        guard entradas.count <= Int(UInt16.max) else {
            throw ErrorPnc.demasiadosArchivos
        }
        var salida = Data()
        var central = Data()
        for entrada in entradas {
            let nombre = Data(entrada.nombre.utf8)
            guard nombre.count <= Int(UInt16.max),
                  entrada.datos.count
                      <= Int(UInt32.max) - salida.count
                          - nombre.count - 30,
                  central.count
                      <= Int(UInt32.max) - nombre.count
                          - 46 else {
                throw ErrorPnc.demasiadoGrande(
                    "una entrada pasa de lo que un zip sin zip64 guarda")
            }
            let crc = crc32(entrada.datos)
            let desplazamiento = salida.count
            salida.append(UInt32(0x0403_4B50).le)      // cabecera local
            salida.append(UInt16(20).le)               // versión necesaria
            salida.append(UInt16(0x0800).le)           // nombres en UTF-8
            salida.append(UInt16(0).le)                // stored
            salida.append(UInt16(0).le)                // hora DOS
            salida.append(UInt16(0x21).le)             // fecha DOS: 1980-01-01
            salida.append(crc.le)
            salida.append(UInt32(entrada.datos.count).le)
            salida.append(UInt32(entrada.datos.count).le)
            salida.append(UInt16(nombre.count).le)
            salida.append(UInt16(0).le)                // sin extra
            salida.append(nombre)
            salida.append(entrada.datos)

            central.append(UInt32(0x0201_4B50).le)     // directorio central
            central.append(UInt16(20).le)
            central.append(UInt16(20).le)
            central.append(UInt16(0x0800).le)
            central.append(UInt16(0).le)
            central.append(UInt16(0).le)
            central.append(UInt16(0x21).le)
            central.append(crc.le)
            central.append(UInt32(entrada.datos.count).le)
            central.append(UInt32(entrada.datos.count).le)
            central.append(UInt16(nombre.count).le)
            central.append(UInt16(0).le)               // extra
            central.append(UInt16(0).le)               // comentario
            central.append(UInt16(0).le)               // disco
            central.append(UInt16(0).le)               // atributos internos
            central.append(UInt32(0).le)               // atributos externos
            central.append(UInt32(desplazamiento).le)
            central.append(nombre)
        }
        let inicioCentral = salida.count
        salida.append(central)
        salida.append(UInt32(0x0605_4B50).le)          // fin del directorio
        salida.append(UInt16(0).le)
        salida.append(UInt16(0).le)
        salida.append(UInt16(entradas.count).le)
        salida.append(UInt16(entradas.count).le)
        salida.append(UInt32(central.count).le)
        salida.append(UInt32(inicioCentral).le)
        salida.append(UInt16(0).le)                    // sin comentario
        return salida
    }

    /// Entradas en el orden del archivo. Se lee por las cabeceras
    /// locales, como el `ZipInputStream` del original: así un zip con
    /// descriptor de datos (bit 3) también se lee si el directorio
    /// central da los tamaños.
    /// `maximoTotal`: tope de la suma descomprimida REAL, no
    /// la declarada. Sin él, un zip cuyo directorio central
    /// declara poco pero cuyas entradas inflan hasta el tope
    /// por entrada (96 MiB × 1025) mataba la app aunque el
    /// llamador hubiera comprobado el total declarado antes.
    /// `maximoEntradas`: el tope del formato .pnc por
    /// defecto; un mod/partida/companion en zip declara el
    /// suyo (200k/100k/20k) y con el del .pnc un zip de
    /// 1026 archivos no se podía ni escenificar, con un
    /// mensaje que decía otra cosa.
    static func leer(_ datos: Data, maximoTotal: Int? = nil,
                     maximoEntradas: Int = FormatoPncV2.maxEntradas + 1)
        throws -> [(nombre: String, datos: Data)] {
        let bytes = [UInt8](datos)
        // Directorio central: tamaños y CRC fiables por desplazamiento.
        var central: [Int: (comprimido: Int, descomprimido: Int,
                            crc: UInt32)] = [:]
        if let fin = buscarFin(bytes) {
            // r137 (06-8): cada registro central ocupa >= 46
            // bytes; una cabecera mentirosa no reserva de más
            central.reserveCapacity(
                min(fin.entradas, bytes.count / 46 + 1))
            var cursor = fin.inicioCentral
            for _ in 0..<fin.entradas {
                guard cursor + 46 <= bytes.count,
                      u32(bytes, cursor) == 0x0201_4B50 else { break }
                let nombreLargo = Int(u16(bytes, cursor + 28))
                let extraLargo = Int(u16(bytes, cursor + 30))
                let comentarioLargo = Int(u16(bytes, cursor + 32))
                let desplazamiento = Int(u32(bytes, cursor + 42))
                central[desplazamiento] = (Int(u32(bytes, cursor + 20)),
                                           Int(u32(bytes, cursor + 24)),
                                           u32(bytes, cursor + 16))
                cursor += 46 + nombreLargo + extraLargo + comentarioLargo
            }
        }
        var salida: [(String, Data)] = []
        // r137 (06-8): cada cabecera local ocupa >= 30 bytes
        salida.reserveCapacity(
            max(0, min(maximoEntradas, bytes.count / 30 + 1)))
        var totalReal = 0
        var cursor = 0
        while cursor + 30 <= bytes.count, u32(bytes, cursor) == 0x0403_4B50 {
            let banderas = u16(bytes, cursor + 6)
            let metodo = u16(bytes, cursor + 8)
            var crc = u32(bytes, cursor + 14)
            var comprimido = Int(u32(bytes, cursor + 18))
            var descomprimido = Int(u32(bytes, cursor + 22))
            let nombreLargo = Int(u16(bytes, cursor + 26))
            let extraLargo = Int(u16(bytes, cursor + 28))
            let inicioNombre = cursor + 30
            let inicioDatos = inicioNombre + nombreLargo + extraLargo
            guard inicioDatos <= bytes.count else { throw ErrorPnc.zipIlegible }
            let nombre = String(decoding: bytes[inicioNombre..<inicioNombre + nombreLargo],
                                as: UTF8.self)
            // Entrada vacía stored sin descriptor es
            // legítima sin central (r105, 05-4): tamaño y
            // CRC (0) la juzgan abajo; solo el descriptor
            // o un descomprimido sin comprimido exigen
            // el dato del central.
            if banderas & 0x08 != 0
                || (comprimido == 0 && descomprimido != 0) {
                // Descriptor de datos o tamaño solo en el central.
                guard let dato = central[cursor] else { throw ErrorPnc.zipIlegible }
                comprimido = dato.comprimido
                descomprimido = dato.descomprimido
                crc = dato.crc
            }
            guard inicioDatos + comprimido <= bytes.count else {
                throw ErrorPnc.zipIlegible
            }
            let crudo = Data(bytes[inicioDatos..<inicioDatos + comprimido])
            // Lo que queda del tope total manda al inflar, no
            // el tamaño que la entrada declara: una que miente
            // se corta al llegar al tope, no tras inflar 96 MiB.
            let queda = maximoTotal.map { $0 - totalReal }
            if let queda, queda < 0 { throw ErrorPnc.zipIlegible }
            let contenido: Data
            switch metodo {
            case 0: contenido = crudo
            case 8: contenido = try Inflar.descomprimir(
                        crudo, maximo: queda
                            ?? FormatoPncV2.maxDesempaquetado)
            default: throw ErrorPnc.zipIlegible
            }
            // El tamaño real es el declarado o el zip miente:
            // aceptar otro dejaba que la comprobación previa
            // del total (sobre el central) no valiera nada.
            guard contenido.count == descomprimido,
                  crc32(contenido) == crc else {
                throw ErrorPnc.zipIlegible
            }
            totalReal += contenido.count
            if let maximoTotal, totalReal > maximoTotal {
                throw ErrorPnc.zipIlegible
            }
            salida.append((nombre, contenido))
            cursor = inicioDatos + comprimido
            if banderas & 0x08 != 0 {
                // Descriptor: firma opcional + crc + tamaños (4 u 8 bytes).
                if cursor + 4 <= bytes.count, u32(bytes, cursor) == 0x0807_4B50 {
                    cursor += 4
                }
                cursor += 12
                // Descriptor zip64 (tamaños de 8): quedaban
                // 8 bytes y el bucle paraba en silencio con
                // las entradas siguientes sin leer, como si
                // el zip acabara ahí (r56).
                if cursor + 4 <= bytes.count,
                   u32(bytes, cursor) != 0x0403_4B50,
                   u32(bytes, cursor) != 0x0201_4B50,
                   u32(bytes, cursor) != 0x0605_4B50,
                   cursor + 8 <= bytes.count,
                   [0x0403_4B50, 0x0201_4B50, 0x0605_4B50]
                       .contains(u32(bytes, cursor + 8)) {
                    cursor += 8
                }
            }
            if salida.count > maximoEntradas {
                throw ErrorPnc.demasiadosArchivos
            }
        }
        guard !salida.isEmpty else { throw ErrorPnc.zipIlegible }
        return salida
    }

    /// Extrae un zip de disco entrada a entrada sin
    /// retenerlo entero (r103, 06-4): restaurar una
    /// partida cargaba el zip (512 MiB), lo copiaba a
    /// [UInt8] y retenía todas las entradas
    /// descomprimidas (~1,5 GiB en el tope) antes de
    /// escribir el primer archivo. Aquí el directorio
    /// central se juzga primero —entradas, total
    /// descomprimido, método, cifrado, ZIP64— y
    /// `antesDeEscribir` recibe ese total y la cuenta
    /// de entradas para el preflight de espacio
    /// (r251: el bloque/metadatos por entrada también
    /// ocupan, como cuenta la nube); después cada cabecera
    /// local casa con su central y la entrada se
    /// vuelca a disco en trozos (stored copiando del
    /// archivo, deflate inflando a un destino en
    /// flujo), verificando tamaño real y CRC antes de
    /// darla por buena. Deflate también se lee en
    /// flujo desde el archivo (r104, 06-5): antes la
    /// entrada comprimida entera —hasta ~512 MiB en
    /// el tope, lo que pesa un archivo incompresible
    /// guardado como deflate— vivía en memoria,
    /// asimétrico con stored.
    /// `entrada` valida el nombre y, si es archivo,
    /// llama a `escribir` con su destino; no llamarlo
    /// es zip ilegible, no una entrada saltada.
    static func extraerEnFlujo(
        _ url: URL, maximoTotal: Int, maximoEntradas: Int,
        antesDeEscribir: (Int, Int) throws -> Void,
        entrada: (_ nombre: String, _ descomprimido: Int,
                  _ escribir: (URL) throws -> Void) throws -> Void)
        throws {
        guard let lector = ModKits.lectorRegular(url),
              let tamano = try? lector.seekToEnd(), tamano >= 22
        else { throw ErrorPnc.zipIlegible }
        defer { try? lector.close() }
        func leer(_ desde: UInt64, _ cuanto: Int) -> Data? {
            guard cuanto >= 0,
                  (try? lector.seek(toOffset: desde)) != nil,
                  let datos = try? lector.read(upToCount: cuanto),
                  datos.count == cuanto else { return nil }
            return datos
        }
        func u16(_ b: Data, _ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
        }
        func u32(_ b: Data, _ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
                | Int(b[b.startIndex + en + 2]) << 16
                | Int(b[b.startIndex + en + 3]) << 24
        }
        let cola = Int(min(tamano, UInt64(22 + 65535)))
        guard let fin = leer(tamano - UInt64(cola), cola)
        else { throw ErrorPnc.zipIlegible }
        var eocd: Int?
        var cursorCola = cola - 22
        while cursorCola >= 0 {
            if u32(fin, cursorCola) == 0x0605_4B50,
               cursorCola + 22 + u16(fin, cursorCola + 20) == cola {
                eocd = cursorCola
                break
            }
            cursorCola -= 1
        }
        guard let eocd else { throw ErrorPnc.zipIlegible }
        let entradas = u16(fin, eocd + 10)
        let centralBytes = u32(fin, eocd + 12)
        let centralEn = u32(fin, eocd + 16)
        let finAbsoluto = Int(tamano) - cola + eocd
        guard entradas > 0, u16(fin, eocd + 4) == 0,
              u16(fin, eocd + 6) == 0,
              u16(fin, eocd + 8) == entradas,
              centralBytes <= 16 << 20,
              centralEn + centralBytes == finAbsoluto,
              let central = leer(UInt64(centralEn), centralBytes)
        else { throw ErrorPnc.zipIlegible }
        guard entradas <= maximoEntradas else {
            throw ErrorPnc.demasiadosArchivos
        }
        struct Central {
            var nombre: String
            var banderas: Int
            var metodo: Int
            var crc: UInt32
            var comprimido: Int
            var descomprimido: Int
        }
        var centrales: [Int: Central] = [:]
        var total = 0
        var en = 0
        for _ in 0..<entradas {
            guard en + 46 <= central.count,
                  u32(central, en) == 0x0201_4B50
            else { throw ErrorPnc.zipIlegible }
            let nombreLargo = u16(central, en + 28)
            let extraLargo = u16(central, en + 30)
            let comentarioLargo = u16(central, en + 32)
            let comprimido = u32(central, en + 20)
            let descomprimido = u32(central, en + 24)
            let desplazamiento = u32(central, en + 42)
            guard en + 46 + nombreLargo + extraLargo
                      + comentarioLargo <= central.count,
                  [0, 8].contains(u16(central, en + 10)),
                  u16(central, en + 8) & 0x01 == 0,
                  comprimido != 0xFFFF_FFFF,
                  descomprimido != 0xFFFF_FFFF,
                  desplazamiento != 0xFFFF_FFFF,
                  u16(central, en + 34) == 0,
                  let nombre = String(
                      bytes: central[
                          (central.startIndex + en + 46)
                          ..<(central.startIndex + en + 46
                              + nombreLargo)],
                      encoding: .utf8),
                  centrales[desplazamiento] == nil
            else { throw ErrorPnc.zipIlegible }
            total += descomprimido
            guard total <= maximoTotal else {
                throw ErrorPnc.demasiadoGrande(
                    "el total descomprimido pasa del tope")
            }
            centrales[desplazamiento] = Central(
                nombre: nombre,
                banderas: u16(central, en + 8),
                metodo: u16(central, en + 10),
                crc: UInt32(u32(central, en + 16)),
                comprimido: comprimido,
                descomprimido: descomprimido)
            en += 46 + nombreLargo + extraLargo + comentarioLargo
        }
        guard en == centralBytes else {
            throw ErrorPnc.zipIlegible
        }
        try antesDeEscribir(total, entradas)
        var cursor = 0
        var leidas = 0
        var totalReal = 0
        while cursor < centralEn {
            guard cursor + 30 <= centralEn,
                  let cabecera = leer(UInt64(cursor), 30),
                  u32(cabecera, 0) == 0x0403_4B50,
                  let dato = centrales[cursor]
            else { throw ErrorPnc.zipIlegible }
            let banderas = u16(cabecera, 6)
            let metodo = u16(cabecera, 8)
            let nombreLargo = u16(cabecera, 26)
            let extraLargo = u16(cabecera, 28)
            let inicioDatos = cursor + 30 + nombreLargo + extraLargo
            guard banderas & 0x01 == 0,
                  (banderas & 0x08) == (dato.banderas & 0x08),
                  metodo == dato.metodo,
                  inicioDatos <= centralEn,
                  nombreLargo == dato.nombre.utf8.count,
                  let nombreLocal = leer(
                      UInt64(cursor + 30), nombreLargo),
                  nombreLocal.elementsEqual(dato.nombre.utf8),
                  inicioDatos + dato.comprimido <= centralEn
            else { throw ErrorPnc.zipIlegible }
            if banderas & 0x08 == 0 {
                guard UInt32(u32(cabecera, 14)) == dato.crc,
                      u32(cabecera, 18) == dato.comprimido,
                      u32(cabecera, 22) == dato.descomprimido
                else { throw ErrorPnc.zipIlegible }
            }
            let queda = maximoTotal - totalReal
            guard dato.descomprimido <= queda else {
                throw ErrorPnc.zipIlegible
            }
            var escrita = false
            let escribir: (URL) throws -> Void = { destino in
                guard !escrita else { throw ErrorPnc.zipIlegible }
                escrita = true
                let fd = Darwin.open(
                    destino.path,
                    O_WRONLY | O_CREAT | O_EXCL, 0o644)
                guard fd >= 0 else { throw ErrorPnc.zipIlegible }
                let salida = FileHandle(
                    fileDescriptor: fd, closeOnDealloc: true)
                var crc: UInt32 = 0xFFFF_FFFF
                var escritos = 0
                do {
                    if dato.metodo == 0 {
                        var desde = inicioDatos
                        var faltan = dato.comprimido
                        while faltan > 0 {
                            let trozo = min(faltan, 1 << 16)
                            guard let datos = leer(
                                UInt64(desde), trozo)
                            else { throw ErrorPnc.zipIlegible }
                            crc = crc32Actualizando(crc, datos)
                            try salida.write(contentsOf: datos)
                            escritos += datos.count
                            desde += trozo
                            faltan -= trozo
                        }
                    } else {
                        escritos = try Inflar
                            .descomprimirEnFlujo(
                                archivo: lector,
                                desde: UInt64(inicioDatos),
                                cuanto: dato.comprimido,
                                maximo: queda) { trozo in
                            crc = crc32Actualizando(crc, trozo)
                            try salida.write(contentsOf: trozo)
                        }
                    }
                    try salida.close()
                } catch {
                    try? salida.close()
                    throw error
                }
                guard escritos == dato.descomprimido,
                      crc ^ 0xFFFF_FFFF == dato.crc
                else { throw ErrorPnc.zipIlegible }
            }
            try entrada(dato.nombre, dato.descomprimido, escribir)
            // Una carpeta no se escribe; un archivo que
            // la validación aceptó y no se volcó dejaría
            // la partida sin él diciendo «restaurada».
            guard dato.nombre.hasSuffix("/") || escrita else {
                throw ErrorPnc.zipIlegible
            }
            totalReal += dato.descomprimido
            leidas += 1
            cursor = inicioDatos + dato.comprimido
            if banderas & 0x08 != 0 {
                // Descriptor, como lo juzga
                // zipConArchivos: firma opcional y
                // crc/tamaños de 4 bytes que casan con
                // el central (el de 8, ZIP64, ya se
                // rechaza allí y aquí igual).
                if cursor + 4 <= centralEn,
                   let firma = leer(UInt64(cursor), 4),
                   u32(firma, 0) == 0x0807_4B50 {
                    cursor += 4
                }
                guard cursor + 12 <= centralEn,
                      let descriptor = leer(UInt64(cursor), 12),
                      UInt32(u32(descriptor, 0)) == dato.crc,
                      u32(descriptor, 4) == dato.comprimido,
                      u32(descriptor, 8) == dato.descomprimido
                else { throw ErrorPnc.zipIlegible }
                cursor += 12
            }
            guard cursor <= centralEn else {
                throw ErrorPnc.zipIlegible
            }
        }
        guard leidas == entradas, cursor == centralEn,
              totalReal == total
        else { throw ErrorPnc.zipIlegible }
    }

    private static func buscarFin(_ bytes: [UInt8])
        -> (entradas: Int, inicioCentral: Int)? {
        guard bytes.count >= 22 else { return nil }
        let desde = max(0, bytes.count - 22 - 65535)
        var cursor = bytes.count - 22
        while cursor >= desde {
            // Solo el EOCD de verdad: su comentario cierra
            // el archivo y el central acaba donde él
            // empieza. Una firma PK\x05\x06 dentro del
            // comentario se tomaba por el fin, el central
            // salía vacío y una entrada con descriptor
            // que el original en flujo lee se rechazaba
            // (r55 nombrado, r56).
            if u32(bytes, cursor) == 0x0605_4B50,
               cursor + 22 + Int(u16(bytes, cursor + 20))
                   == bytes.count,
               Int(u32(bytes, cursor + 16))
                   + Int(u32(bytes, cursor + 12)) == cursor {
                return (Int(u16(bytes, cursor + 10)),
                        Int(u32(bytes, cursor + 16)))
            }
            cursor -= 1
        }
        return nil
    }

    private static func u16(_ bytes: [UInt8], _ posicion: Int) -> UInt16 {
        UInt16(bytes[posicion]) | UInt16(bytes[posicion + 1]) << 8
    }
    private static func u32(_ bytes: [UInt8], _ posicion: Int) -> UInt32 {
        UInt32(bytes[posicion]) | UInt32(bytes[posicion + 1]) << 8
            | UInt32(bytes[posicion + 2]) << 16 | UInt32(bytes[posicion + 3]) << 24
    }

    private static let tablaCRC: [UInt32] = (0..<256).map { inicial in
        var crc = UInt32(inicial)
        for _ in 0..<8 {
            crc = crc & 1 != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }

    static func crc32(_ datos: Data) -> UInt32 {
        crc32Actualizando(0xFFFF_FFFF, datos) ^ 0xFFFF_FFFF
    }

    /// CRC en curso, sin el XOR final: la extracción
    /// en flujo lo lleva trozo a trozo sin retener la
    /// entrada entera.
    static func crc32Actualizando(
        _ crc: UInt32, _ datos: Data) -> UInt32 {
        var crc = crc
        for byte in datos {
            crc = tablaCRC[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}

private extension UInt16 {
    var le: Data { Data([UInt8(self & 0xFF), UInt8(self >> 8)]) }
}
private extension UInt32 {
    var le: Data {
        Data([UInt8(self & 0xFF), UInt8((self >> 8) & 0xFF),
              UInt8((self >> 16) & 0xFF), UInt8(self >> 24)])
    }
}

/// Inflate (RFC 1951) en Swift llano: bloques stored, Huffman fijo y
/// Huffman dinámico. Tope de salida: el del formato (96 MiB), para que
/// una entrada tramposa no infle sin fin antes de que el lector zip
/// aplique sus límites por entrada.
enum Inflar {
    static func descomprimir(
        _ datos: Data,
        maximo: Int = FormatoPncV2.maxDesempaquetado) throws -> Data {
        var salida = Data()
        _ = try descomprimirEnFlujo(datos, maximo: maximo) {
            salida.append($0)
        }
        return salida
    }

    /// Infla emitiendo trozos sin retener la salida
    /// (r103, 06-4): solo la ventana de 32 KiB que
    /// las distancias deflate pueden mirar atrás y
    /// un búfer de emisión. Devuelve el total.
    static func descomprimirEnFlujo(
        _ datos: Data, maximo: Int,
        emitir: (Data) throws -> Void) throws -> Int {
        try descomprimirEnFlujo(
            lector: LectorBits(bytes: datos),
            maximo: maximo, emitir: emitir)
    }

    /// Lo mismo leyendo la entrada comprimida del
    /// archivo en ventanas (r104, 06-5), sin cargarla
    /// entera: `cuanto` bytes desde `desde` y ni uno
    /// más, que tras la entrada viene el descriptor
    /// o la siguiente cabecera. Mismos topes y
    /// rechazos que inflando desde memoria.
    static func descomprimirEnFlujo(
        archivo: FileHandle, desde: UInt64, cuanto: Int,
        maximo: Int,
        emitir: (Data) throws -> Void) throws -> Int {
        try descomprimirEnFlujo(
            lector: try LectorBits(archivo: archivo,
                                   desde: desde,
                                   cuanto: cuanto),
            maximo: maximo, emitir: emitir)
    }

    private static func descomprimirEnFlujo(
        lector lectorInicial: LectorBits, maximo: Int,
        emitir: (Data) throws -> Void) throws -> Int {
        var lector = lectorInicial
        let salida = Destino(maximo: maximo, emitir: emitir)
        var ultimo = false
        while !ultimo {
            ultimo = try lector.bits(1) == 1
            switch try lector.bits(2) {
            case 0:
                lector.alinearByte()
                let largo = try lector.bits(16)
                let complemento = try lector.bits(16)
                guard largo == (complemento ^ 0xFFFF) else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                guard salida.total + largo <= maximo else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                for _ in 0..<largo {
                    try salida.byte(UInt8(try lector.bits(8)))
                }
            case 1:
                let literales = try Huffman(longitudes:
                    [UInt8](repeating: 8, count: 144)
                    + [UInt8](repeating: 9, count: 112)
                    + [UInt8](repeating: 7, count: 24)
                    + [UInt8](repeating: 8, count: 8))
                let distancias = try Huffman(longitudes:
                    [UInt8](repeating: 5, count: 30))
                try bloque(lector: &lector, literales: literales,
                           distancias: distancias, salida: salida,
                           maximo: maximo)
            case 2:
                let literalesN = try lector.bits(5) + 257
                let distanciasN = try lector.bits(5) + 1
                let codigoN = try lector.bits(4) + 4
                let orden = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                var longitudesCodigo = [UInt8](repeating: 0, count: 19)
                for i in 0..<codigoN {
                    longitudesCodigo[orden[i]] = UInt8(try lector.bits(3))
                }
                let codigo = try Huffman(longitudes: longitudesCodigo)
                var longitudes: [UInt8] = []
                longitudes.reserveCapacity(literalesN + distanciasN) // r136 (06-10)
                while longitudes.count < literalesN + distanciasN {
                    let simbolo = try codigo.decodificar(&lector)
                    switch simbolo {
                    case 0...15:
                        longitudes.append(UInt8(simbolo))
                    case 16:
                        guard let anterior = longitudes.last else {
                            throw FormatoPncV2.ErrorPnc.zipIlegible
                        }
                        let veces = try lector.bits(2) + 3
                        longitudes.append(contentsOf:
                            [UInt8](repeating: anterior, count: veces))
                    case 17:
                        let veces = try lector.bits(3) + 3
                        longitudes.append(contentsOf:
                            [UInt8](repeating: 0, count: veces))
                    case 18:
                        let veces = try lector.bits(7) + 11
                        longitudes.append(contentsOf:
                            [UInt8](repeating: 0, count: veces))
                    default:
                        throw FormatoPncV2.ErrorPnc.zipIlegible
                    }
                }
                guard longitudes.count == literalesN + distanciasN else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                let literales = try Huffman(longitudes:
                    Array(longitudes[..<literalesN]))
                let distancias = try Huffman(longitudes:
                    Array(longitudes[literalesN...]))
                try bloque(lector: &lector, literales: literales,
                           distancias: distancias, salida: salida,
                           maximo: maximo)
            default:
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
            guard salida.total <= maximo else {
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
        }
        try salida.vaciar()
        return salida.total
    }

    /// Destino en flujo: ventana circular de 32 KiB
    /// para las copias por distancia y búfer de
    /// 64 KiB hacia quien emite (disco o memoria).
    private final class Destino {
        let maximo: Int
        let emitir: (Data) throws -> Void
        private(set) var total = 0
        // r135 (06-4): sin poner a cero los 32 KiB; copia
        // solo lee posiciones ya escritas (distancia <=
        // total), nunca el cero inicial.
        private var ventana = [UInt8](
            unsafeUninitializedCapacity: 32_768
        ) { _, inicializados in
            inicializados = 32_768
        }
        private var bufer: [UInt8] = []

        init(maximo: Int, emitir: @escaping (Data) throws -> Void) {
            self.maximo = maximo
            self.emitir = emitir
            // r133 (06-7): el búfer de 64 KiB crecía duplicando
            // y copiando en la primera llenada de cada destino.
            bufer.reserveCapacity(1 << 16)
        }

        func byte(_ byte: UInt8) throws {
            guard total < maximo else {
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
            ventana[total % ventana.count] = byte
            total += 1
            bufer.append(byte)
            if bufer.count >= 1 << 16 { try vaciar() }
        }

        func copia(distancia: Int, largo: Int) throws {
            guard distancia >= 1, distancia <= total,
                  total + largo <= maximo
            else { throw FormatoPncV2.ErrorPnc.zipIlegible }
            for _ in 0..<largo {
                try byte(ventana[
                    (total - distancia) % ventana.count])
            }
        }

        func vaciar() throws {
            guard !bufer.isEmpty else { return }
            try emitir(Data(bufer))
            bufer.removeAll(keepingCapacity: true)
        }
    }

    private static let basesLargo = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17,
                                     19, 23, 27, 31, 35, 43, 51, 59, 67, 83,
                                     99, 115, 131, 163, 195, 227, 258]
    private static let extraLargo = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
                                     2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let basesDistancia = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33,
                                         49, 65, 97, 129, 193, 257, 385, 513,
                                         769, 1025, 1537, 2049, 3073, 4097,
                                         6145, 8193, 12289, 16385, 24577]
    private static let extraDistancia = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4,
                                         5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
                                         11, 11, 12, 12, 13, 13]

    private static func bloque(lector: inout LectorBits,
                               literales: Huffman,
                               distancias: Huffman,
                               salida: Destino,
                               maximo: Int) throws {
        while true {
            let simbolo = try literales.decodificar(&lector)
            switch simbolo {
            case 0..<256:
                // También literal a literal: un bloque sin
                // coincidencias no miraba el tope hasta el final.
                guard salida.total < maximo else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                try salida.byte(UInt8(simbolo))
            case 256:
                return
            case 257...285:
                let indice = simbolo - 257
                guard indice < basesLargo.count else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                let largo = basesLargo[indice]
                    + (try lector.bits(extraLargo[indice]))
                let distanciaSimbolo = try distancias.decodificar(&lector)
                guard distanciaSimbolo < basesDistancia.count else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                let distancia = basesDistancia[distanciaSimbolo]
                    + (try lector.bits(extraDistancia[distanciaSimbolo]))
                guard distancia >= 1, distancia <= salida.total else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                guard salida.total + largo <= maximo else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                try salida.copia(distancia: distancia,
                                 largo: largo)
                guard salida.total <= maximo else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
            default:
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
        }
    }

    /// Bits LSB primero sobre una ventana: la entrada
    /// en memoria tal cual (r103, 06-4: copiarla a
    /// [UInt8] la duplicaba solo para leerla bit a
    /// bit) o el archivo en trozos de 64 KiB (r104,
    /// 06-5), sin pasar de los bytes de la entrada.
    final class LectorBits {
        private var ventana: Data
        private var enVentana = 0
        private var archivo: FileHandle?
        private var quedanArchivo = 0
        private var byteActual: UInt8 = 0
        private var bitsEnByte = 0

        init(bytes: Data) {
            ventana = bytes
        }

        init(archivo: FileHandle, desde: UInt64,
             cuanto: Int) throws {
            ventana = Data()
            self.archivo = archivo
            quedanArchivo = cuanto
            guard cuanto >= 0,
                  (try? archivo.seek(toOffset: desde)) != nil
            else {
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
        }

        private func siguienteByte() throws -> UInt8 {
            if enVentana < ventana.count {
                defer { enVentana += 1 }
                return ventana[ventana.startIndex + enVentana]
            }
            guard let archivo, quedanArchivo > 0,
                  let trozo = try? archivo.read(
                      upToCount: min(quedanArchivo, 1 << 16)),
                  !trozo.isEmpty
            else {
                throw FormatoPncV2.ErrorPnc.zipIlegible
            }
            quedanArchivo -= trozo.count
            ventana = trozo
            enVentana = 1
            return trozo[trozo.startIndex]
        }

        func bits(_ cantidad: Int) throws -> Int {
            var valor = 0
            for i in 0..<cantidad {
                if bitsEnByte == 0 {
                    byteActual = try siguienteByte()
                    bitsEnByte = 8
                }
                valor |= Int(byteActual & 1) << i
                byteActual >>= 1
                bitsEnByte -= 1
            }
            return valor
        }

        func alinearByte() {
            // En frontera (bitsEnByte == 0) no se salta
            // nada; a mitad de byte se tira su resto.
            bitsEnByte = 0
        }
    }

    /// Huffman canónico por longitudes, decodificado bit a bit (un
    /// `.pnc` pesa KB; no hace falta tabla rápida).
    struct Huffman {
        /// (código, longitud) → símbolo
        private let tabla: [Int: Int]
        private let maxLongitud: Int

        init(longitudes: [UInt8]) throws {
            var cuenta = [Int](repeating: 0, count: 16)
            for longitud in longitudes where longitud > 0 {
                guard longitud <= 15 else {
                    throw FormatoPncV2.ErrorPnc.zipIlegible
                }
                cuenta[Int(longitud)] += 1
            }
            // r135 (06-5): nace por append; el array a cero se
            // sobrescribia entero en 1...15 y [0] no se lee.
            var siguiente = [0]
            siguiente.reserveCapacity(16)
            var codigo = 0
            for longitud in 1...15 {
                codigo = (codigo + cuenta[longitud - 1]) << 1
                siguiente.append(codigo)
            }
            var tabla: [Int: Int] = [:]
            for (simbolo, longitud) in longitudes.enumerated() where longitud > 0 {
                let clave = (Int(longitud) << 16) | siguiente[Int(longitud)]
                tabla[clave] = simbolo
                siguiente[Int(longitud)] += 1
            }
            self.tabla = tabla
            self.maxLongitud = cuenta.lastIndex(where: { $0 > 0 }) ?? 0
        }

        func decodificar(_ lector: inout LectorBits) throws -> Int {
            var codigo = 0
            for longitud in 1...max(1, maxLongitud) {
                codigo = (codigo << 1) | (try lector.bits(1))
                if let simbolo = tabla[(longitud << 16) | codigo] {
                    return simbolo
                }
            }
            throw FormatoPncV2.ErrorPnc.zipIlegible
        }
    }
}

/// Conversión entre el documento del original y la disposición que la
/// app iOS dibuja (`DisposicionTactil`). Lo que la disposición iOS no
/// tiene (diseños, skins, otras pantallas…) no se
/// pierde en silencio: vuelve nombrado en `quedaFuera`, y el paquete
/// entero sigue disponible para reexportarlo tal cual.
extension FormatoPncV2 {
    /// id del original → id de la disposición iOS.
    private static let idAIOS: [String: String] = [
        "zl": "ZL", "l": "L", "zr": "ZR", "r": "R", "minus": "menos",
        "plus": "mas", "stick_l": "stickL", "dpad": "cruceta",
        "l3": "L3", "a": "A", "b": "B", "x": "X", "y": "Y",
        "stick_r": "stickR", "r3": "R3", "home": "home", "capture": "capture",
    ]
    private static let etiquetaIOS: [String: String] = [
        "ZL": "ZL", "L": "L", "ZR": "ZR", "R": "R", "menos": "−",
        "mas": "+", "stickL": "◉", "cruceta": "✚", "L3": "L3",
        "A": "A", "B": "B", "X": "X", "Y": "Y", "stickR": "◉",
        "R3": "R3", "home": "⌂", "capture": "▣",
    ]

    /// La disposición iOS de un paquete importado: la pantalla
    /// apaisada más ancha (el iPhone juega en apaisado), los ajustes
    /// que la disposición tiene, y la lista de lo que queda fuera.
    static func disposicion(de paquete: Paquete)
        -> (disposicion: DisposicionTactil, quedaFuera: [String]) {
        var fuera = paquete.quedaFuera
        var disposicion = DisposicionTactil()
        if let layout = paquete.layout {
            aplicar(layout, a: &disposicion, fuera: &fuera)
            if let opacidad = layout.look.opacidad {
                // 0,1 como rango() valida: el 0,2 subía
                // un look al 10 % a 20 al importar (r60).
                disposicion.opacidadGlobal =
                    min(max(opacidad, 0.1), 1)
                disposicion.opacidadGlobalFijada = true
            }
            if let tamano = layout.look.tamano {
                // v1: el tamaño general va en look; sin
                // aplicarlo el importado volvía al
                // 100 % (r61). El scale de ajustes, si
                // viene, pisa después.
                disposicion.espaciado = min(max(tamano, 0.6), 1.5)
            }
        }
        aplicarAjustes(paquete.ajustes, a: &disposicion, fuera: &fuera)
        // A la rejilla del editor (r239-07.1/2): el
        // .pnc trae continuos y sin esto lo enseñado
        // redondeaba lo aplicado hasta reabrir, cuando
        // el decode ya cuantiza.
        disposicion.normalizarRejillaEditor()
        if !paquete.juegos.isEmpty {
            fuera.append("la disposición propia de " + textoCantidad(paquete.juegos.count, "juego", "juegos"))
        }
        if !paquete.preajustes.isEmpty {
            fuera.append("las disposiciones con nombre de " + textoCantidad(paquete.preajustes.count, "juego", "juegos"))
        }
        if !paquete.disenos.isEmpty {
            fuera.append("sus " + textoCantidad(paquete.disenos.count, "diseño", "diseños") + " de color " + (paquete.disenos.count == 1 ? "guardado" : "guardados"))
        }
        if !paquete.skins.isEmpty {
            fuera.append((paquete.skins.count == 1 ? "su skin: " : "sus skins: ") + paquete.skins.keys.sorted(by: antesUTF16).joined(separator: ", "))
        }
        if paquete.fondo != nil {
            fuera.append("su foto de fondo del editor")
        }
        if !paquete.fotos.isEmpty {
            fuera.append("el sitio de la foto del juego en cada pantalla")
        }
        return (disposicion, fuera)
    }

    private static func aplicar(_ layout: DocumentoControles,
                                a disposicion: inout DisposicionTactil,
                                fuera: inout [String]) {
        // La pantalla apaisada de mayor aspecto; si no hay, la primera.
        let formas = layout.pantallas.keys.sorted(by: antesUTF16)
        let elegida = formas.max { aspecto($0) < aspecto($1) } ?? ""
        if formas.count > 1 {
            fuera.append("las pantallas \(formas.filter { $0 != elegida }.joined(separator: ", ")) (se usa la \(elegida))")
        }
        guard let controles = layout.pantallas[elegida] else { return }
        var elementos: [ElementoTactil] = []
        // r137 (06-9): controles más los de serie que falten
        elementos.reserveCapacity(
            controles.count
                + DisposicionTactil.elementosPorDefecto.count)
        var combinados: [String] = []
        combinados.reserveCapacity(controles.count)
        for control in controles {
            // Turbo, macro e interruptor viajan al elemento
            // y se ejecutan en juego (ControlesTactiles);
            // antes quedaban fuera nombrados al importar.
            let macro = control.macro?.map {
                PasoMacroTactil(pulsa: $0.pulsa,
                                mantiene: $0.mantiene,
                                pausa: $0.pausa)
            }
            if control.id.hasPrefix("extra") {
                let nombres = (control.pulsa ?? []).map { nombreBoton($0) }
                combinados.append(nombres.joined(separator: "+"))
                elementos.append(ElementoTactil(
                    id: control.id, etiqueta: nombres.joined(separator: "+"),
                    x: control.x, y: control.y, escala: control.tamano,
                    visible: control.mostrado,
                    opacidad: control.opacidad ?? 1,
                    color: nombreColor(control.color),
                    opacidadPropia: control.opacidad,
                    turbo: control.turbo,
                    turboSegundos: control.turboSegundos,
                    interruptor: control.interruptor,
                    macro: macro, pulsa: control.pulsa))
                continue
            }
            guard let idIOS = idAIOS[control.id] else { continue }
            // Lo que iOS no tiene se nombra, no se pierde
            // en silencio (r74): stick oculto y forma/centro
            // de la cruceta en cruz. La reasignación de un
            // botón normal viaja en `pulsa` y pulsa eso.
            let pulsaPropia = control.tipo == "button"
                && control.pulsa != nil
                && control.pulsa != [control.id]
                ? control.pulsa : nil
            if control.tipo == "stick", control.modo == "hidden" {
                fuera.append("el stick oculto ("
                    + (control.id == "stick_l"
                       ? "izquierdo" : "derecho") + ")")
            }
            if control.tipo == "dpad",
               control.brazo != 1 || control.ancho != 1
                || control.alto != 1 || control.centro {
                fuera.append("la forma de la cruceta en cruz")
            }
            if control.tipo == "dpad", control.estilo == "cross" {
                disposicion.crucetaSeparada = true
            }
            if control.tipo == "stick", control.modo == "floating" {
                disposicion.sticksNacenBajoPulgar = true
            }
            if control.id == "stick_r", control.modo == "swipe" {
                disposicion.stickDerechoCamara = true
            }
            elementos.append(ElementoTactil(
                id: idIOS, etiqueta: etiquetaIOS[idIOS] ?? idIOS,
                x: control.x, y: control.y, escala: control.tamano,
                visible: control.mostrado,
                opacidad: control.opacidad ?? 1,
                color: nombreColor(control.color),
                opacidadPropia: control.opacidad,
                turbo: control.turbo,
                turboSegundos: control.turboSegundos,
                interruptor: control.interruptor,
                macro: macro, pulsa: pulsaPropia))
        }
        // Los que el archivo no trae quedan ocultos en su sitio, como
        // el original hace con los que una conversión no trae.
        for defecto in DisposicionTactil.elementosPorDefecto
        where !elementos.contains(where: { $0.id == defecto.id }) {
            var oculto = defecto
            oculto.visible = false
            elementos.append(oculto)
        }
        disposicion.elementos = elementos
        disposicion.botonesCombinados = sinDuplicados(combinados)
        // Colors.fill: sin color propio manda look.base
        // aunque el preset sea default; un base rojo con
        // preset default y sin colores propios pintaba
        // todo de rojo allí y aquí ni se aplicaba ni se
        // nombraba fuera.
        if layout.look.preset != "default"
            || !layout.look.colores.isEmpty
            || layout.look.base != nil {
            fuera.append("los colores de su diseño ("
                + (layout.look.preset != "default"
                   ? layout.look.preset : "color base") + ")")
        }
    }

    private static func aplicarAjustes(_ ajustes: [String: ValorJSON],
                                       a disposicion: inout DisposicionTactil,
                                       fuera: inout [String]) {
        for (clave, valor) in ajustes.sorted(by: { antesUTF16($0.key, $1.key) }) {
            switch clave {
            case "opacity":
                // En el rango del editor/decode: importado sin
                // clamp mandaba en memoria hasta reabrir (una
                // sensibilidad enorme daba eje NaN y crash).
                if let n = valor.numero, n.isFinite {
                    disposicion.opacidadGlobal = min(max(n, 0.1), 1)
                    disposicion.opacidadGlobalFijada = true
                }
            case "haptics":
                if let b = valor.booleano { disposicion.vibracion = b }
            case "haptic_strength":
                if let n = valor.numero {
                    disposicion.fuerzaVibracion = min(max(n, 0.1), 1)
                }
            case "button":
                if let b = valor.booleano { disposicion.botonMostrarOcultar = b }
            case "hide_after":
                if let n = valor.entero {
                    // AutoHide.AFTER: un .pnc del original
                    // con 30 caía a «Nunca» en silencio.
                    disposicion.ocultarTrasSegundos =
                        [0, 3, 5, 10, 30].contains(n) ? n : 0
                }
            case "grid":
                if let b = valor.booleano { disposicion.rejilla = b }
            case "invert_y":
                if let b = valor.booleano { disposicion.invertirStickDerecho = b }
            case "swipe":
                if let n = valor.numero, n.isFinite {
                    disposicion.sensibilidadDeslizar =
                        min(max(n, 0.25), 3)
                }
            case "stick_l", "stick_r":
                if valor.texto == "floating" {
                    disposicion.sticksNacenBajoPulgar = true
                }
                if clave == "stick_r", valor.texto == "swipe" {
                    disposicion.stickDerechoCamara = true
                }
            case "scale":
                // Tamaño global 60–250 % (r61): antes
                // quedaba fuera y el importado volvía
                // al 100 %.
                if let n = valor.numero, n.isFinite {
                    disposicion.espaciado = min(max(n, 0.6), 2.5)
                }
            case "spacing_x@landscape", "spacing_y@landscape",
                 "offset_x@landscape", "offset_y@landscape",
                 "spacing_x@portrait", "spacing_y@portrait",
                 "offset_x@portrait", "offset_y@portrait":
                // Apaisado y vertical (@portrait): antes el
                // vertical quedaba fuera al importar (r63).
                if let n = valor.numero, n.isFinite {
                    let v = min(max(n, -0.2), 0.2)
                    switch clave {
                    case "spacing_x@landscape":
                        disposicion.espaciadoX = v
                    case "spacing_y@landscape":
                        disposicion.espaciadoY = v
                    case "offset_x@landscape":
                        disposicion.desplazamientoX = v / 0.05
                    case "offset_y@landscape":
                        disposicion.desplazamientoY = v / 0.05
                    case "spacing_x@portrait":
                        disposicion.espaciadoXVertical = v
                    case "spacing_y@portrait":
                        disposicion.espaciadoYVertical = v
                    case "offset_x@portrait":
                        disposicion.desplazamientoXVertical =
                            v / 0.05
                    default:
                        disposicion.desplazamientoYVertical =
                            v / 0.05
                    }
                }
            case "grid_size":
                if let n = valor.entero,
                   [8, 12, 16, 24, 32].contains(n) {
                    disposicion.tamanoRejilla = n
                }
            case "invert_x":
                if let b = valor.booleano {
                    disposicion.invertirStickDerechoX = b
                }
            case "beside":
                if let b = valor.booleano {
                    disposicion.toqueJuntoBotones = b
                }
            case "backdrop":
                switch valor.texto {
                case "own": disposicion.fondoEditor = "Foto propia"
                case "game": disposicion.fondoEditor = "Último juego"
                case "none": disposicion.fondoEditor = "Oscuro"
                default: break
                }
            case "mode":
                // AutoHide.mode: 0 automático, 1 siempre,
                // 2 nunca; antes se perdía al importar (r62).
                if let n = valor.entero {
                    disposicion.mostrarMando = n == 1
                        ? "Siempre" : n == 2 ? "Nunca"
                        : "Automático"
                }
            case "fit":
                if let b = valor.booleano {
                    disposicion.ajustarPantalla = b
                }
            case "haptic_feel":
                if let texto = valor.texto,
                   SensacionVibracion.presets
                       .contains(where: { $0.0 == texto }) {
                    disposicion.sensacionVibracion = texto
                }
            case "haptic_own":
                if let texto = valor.texto {
                    disposicion.vibracionPropia =
                        SensacionVibracion.escribir(
                            SensacionVibracion
                                .pasosPropios(texto))
                }
            case "skin":
                // «Negrita» es el aspecto iOS sin imágenes y
                // viaja con ese nombre (r77); una skin con
                // imágenes sigue fuera, nombrada arriba.
                if valor.texto == "Negrita" {
                    disposicion.skin = "Negrita"
                } else if valor.texto != "Plano" {
                    fuera.append("el ajuste «\(clave)» del mando")
                }
            default:
                if clave.hasPrefix("spacing_") || clave.hasPrefix("offset_") {
                    fuera.append("el ajuste «\(clave)» del mando")
                }
            }
        }
    }

    private static func aspecto(_ forma: String) -> Double {
        let partes = forma.split(separator: "x")
        // r289 (03-1): solo el alto se juzgaba > 0; una
        // clave importada «infx1» daba aspecto infinito y
        // ganaba a la apaisada real al elegir pantalla, y
        // «nanx1»/«-5x1»/«0x1» no son una forma. Ambos
        // lados finitos y > 0, como el aspecto manual.
        guard partes.count == 2, let ancho = Double(partes[0]),
              let alto = Double(partes[1]),
              ancho.isFinite, alto.isFinite,
              ancho > 0, alto > 0 else { return 0 }
        return ancho / alto
    }

    private static func nombreBoton(_ pulsa: String) -> String {
        switch pulsa {
        case "minus": return "−"
        case "plus": return "+"
        default: return pulsa.uppercased()
        }
    }

    /// El color propio de un control, al nombre más cercano de los que
    /// el editor iOS ofrece; sin color, Blanco.
    private static func nombreColor(_ hex: String?) -> String {
        guard let hex, hex.count >= 7 else { return "Blanco" }
        let valor = UInt32(hex.dropFirst().prefix(6), radix: 16) ?? 0xFFFFFF
        let r = Double((valor >> 16) & 0xFF) / 255
        let g = Double((valor >> 8) & 0xFF) / 255
        let b = Double(valor & 0xFF) / 255
        let candidatos: [(String, Double, Double, Double)] = [
            ("Blanco", 1, 1, 1), ("Amarillo", 1, 0.85, 0.2),
            ("Verde", 0.2, 0.8, 0.4), ("Azul", 0.2, 0.5, 1),
            ("Rosa", 1, 0.5, 0.8),
        ]
        return candidatos.min {
            pow($0.1 - r, 2) + pow($0.2 - g, 2) + pow($0.3 - b, 2)
                < pow($1.1 - r, 2) + pow($1.2 - g, 2) + pow($1.3 - b, 2)
        }?.0 ?? "Blanco"
    }

    /// Inverso de nombreColor para exportar: el color
    /// elegido en el editor iOS no salía en el .pnc y al
    /// compartirlo volvía blanco. Blanco = sin color,
    /// como el NONE del original.
    private static func hexColor(_ nombre: String) -> String? {
        ["Amarillo": "#FFD933", "Verde": "#33CC66",
         "Azul": "#3380FF", "Rosa": "#FF80CC"][nombre]
    }

    /// Turbo/interruptor/macro del elemento al control que
    /// sale: sin esto, compartir y reimportar el propio
    /// `.pnc` los perdía aunque ya se ejecutan en juego.
    private static func copiarComportamiento(
        _ elemento: ElementoTactil,
        a control: inout DocumentoControles.Control) {
        control.turbo = elemento.turbo
        control.turboSegundos = elemento.turboSegundos
        control.interruptor = elemento.interruptor
        control.macro = elemento.macro?.map {
            DocumentoControles.PasoMacro(
                pulsa: $0.pulsa, mantiene: $0.mantiene,
                pausa: $0.pausa)
        }
    }

    /// El paquete v2 de la disposición iOS actual, para compartir:
    /// una pantalla apaisada (la forma del iPhone, 20x9 como el
    /// original nombra las suyas en pasos de 40 unidades) y los
    /// ajustes que la disposición tiene. Los botones combinados salen
    /// como `extra1`, `extra2`… pulsando los suyos.
    static func paquete(de disposicion: DisposicionTactil,
                        formaPantalla: String = "20x9") -> Paquete {
        var controles: [DocumentoControles.Control] = []
        controles.reserveCapacity(disposicion.elementos.count) // r137 (06-10)
        var extras: [DocumentoControles.Control] = []
        extras.reserveCapacity(disposicion.elementos.count
                               + disposicion.botonesCombinados.count)
        var numeroExtra = 0
        var idsVistos: Set<String> = []
        idsVistos.reserveCapacity(disposicion.elementos.count)
        for elemento in disposicion.elementos {
            if elemento.id.hasPrefix("extra") {
                // Sin pulsación reconocida no sale: antes
                // salía pulsando A inventado (r73). La
                // asignación guardada manda sobre la
                // etiqueta, que es solo su dibujo.
                let pulsa = elemento.pulsa ?? pulsaciones(
                    deEtiqueta: elemento.etiqueta)
                if pulsa.isEmpty { continue }
                numeroExtra += 1
                var extra = DocumentoControles.Control(
                    id: "extra\(numeroExtra)", tipo: "button",
                    pulsa: pulsa,
                    x: elemento.x, y: elemento.y, tamano: elemento.escala,
                    mostrado: elemento.visible)
                // Color y opacidad propia del extra, como
                // los de serie: salían sin ellos y volvían
                // blancos y opacos al reimportar.
                extra.color = hexColor(elemento.color)
                if let propia = elemento.opacidadPropia {
                    extra.opacidad = max(0.1, propia)
                }
                copiarComportamiento(elemento, a: &extra)
                extras.append(extra)
                continue
            }
            guard let id = idAIOS.first(where: { $0.value == elemento.id })?.key,
                  let tipo = DocumentoControles.tipoDe(id),
                  idsVistos.insert(id).inserted else { continue }
            var control = DocumentoControles.Control(
                id: id, tipo: tipo, x: elemento.x, y: elemento.y,
                tamano: elemento.escala, mostrado: elemento.visible)
            if tipo == "button" {
                control.pulsa = elemento.pulsa ?? [id]
                copiarComportamiento(elemento, a: &control)
            }
            if tipo == "stick" {
                control.stick = id == "stick_l" ? "left" : "right"
                control.modo = id == "stick_r" && disposicion.stickDerechoCamara
                    ? "swipe"
                    : (disposicion.sticksNacenBajoPulgar ? "floating" : "fixed")
            }
            if tipo == "dpad" {
                control.estilo = disposicion.crucetaSeparada ? "cross" : "round"
            }
            if let propia = elemento.opacidadPropia {
                control.opacidad = max(0.1, propia)
            }
            control.color = hexColor(elemento.color)
            controles.append(control)
        }
        for combinado in disposicion.botonesCombinados
        where !(controles + extras).contains(where: {
            $0.id.hasPrefix("extra")
                && ($0.pulsa ?? []).map { nombreBoton($0) }
                    .joined(separator: "+") == combinado
        }) {
            let pulsa = pulsaciones(deEtiqueta: combinado)
            if pulsa.isEmpty { continue }
            numeroExtra += 1
            extras.append(DocumentoControles.Control(
                id: "extra\(numeroExtra)", tipo: "button",
                pulsa: pulsa,
                x: 0.5, y: 0.5, mostrado: true))
        }
        // Ida y vuelta: leer rechaza más de 24 controles
        // de anfitrión por pantalla (maxAnfitrion) y un
        // extra100 no es un id válido, pero exportar no
        // miraba ninguno: una disposición con decenas de
        // combinados (RetroArch, JSON legado) compartía
        // un .pnc que ni esta app ni el original podían
        // reimportar. Los de serie primero; los extra
        // que no caben quedan fuera y quien comparte lo
        // dice (controlesExportables cuenta lo mismo).
        let anfitriones = controles.filter {
            ["button", "dpad", "stick"].contains($0.tipo)
        }.count
        let caben = max(0, DocumentoControles.maxAnfitrion
                            - anfitriones)
        controles += extras.prefix(min(caben, 99))
        var layout = DocumentoControles()
        layout.nombre = "Mi disposición"
        layout.pantallas[formaPantalla] = controles
        var paquete = Paquete()
        paquete.entero = true
        paquete.layout = layout
        paquete.ajustes = [
            "opacity": .numero(disposicion.opacidadGlobal),
            "haptics": .booleano(disposicion.vibracion),
            "haptic_strength": .numero(disposicion.fuerzaVibracion),
            "button": .booleano(disposicion.botonMostrarOcultar),
            "hide_after": .numero(Double(disposicion.ocultarTrasSegundos)),
            "grid": .booleano(disposicion.rejilla),
            "invert_y": .booleano(disposicion.invertirStickDerecho),
            // stick_l/stick_r de Pnc.SETTINGS: el modo
            // viajaba solo en el layout y el ajuste que
            // el original lee al importar no salía.
            "stick_l": .texto(disposicion.sticksNacenBajoPulgar
                              ? "floating" : "fixed"),
            "stick_r": .texto(disposicion.stickDerechoCamara
                              ? "swipe"
                              : disposicion.sticksNacenBajoPulgar
                              ? "floating" : "fixed"),
            "swipe": .numero(disposicion.sensibilidadDeslizar),
            "scale": .numero(disposicion.espaciado),
            "spacing_x@landscape": .numero(disposicion.espaciadoX),
            "spacing_y@landscape": .numero(disposicion.espaciadoY),
            "offset_x@landscape":
                .numero(disposicion.desplazamientoX * 0.05),
            "offset_y@landscape":
                .numero(disposicion.desplazamientoY * 0.05),
            "spacing_x@portrait":
                .numero(disposicion.espaciadoXVertical),
            "spacing_y@portrait":
                .numero(disposicion.espaciadoYVertical),
            "offset_x@portrait": .numero(
                disposicion.desplazamientoXVertical * 0.05),
            "offset_y@portrait": .numero(
                disposicion.desplazamientoYVertical * 0.05),
            "fit": .booleano(disposicion.ajustarPantalla),
            "haptic_feel": .texto(
                disposicion.sensacionVibracion),
            "haptic_own": .texto(
                disposicion.vibracionPropia),
            "grid_size": .numero(Double(disposicion.tamanoRejilla)),
            "invert_x": .booleano(disposicion.invertirStickDerechoX),
            "beside": .booleano(disposicion.toqueJuntoBotones),
            "mode": .numero(disposicion.mostrarMando == "Siempre"
                            ? 1 : disposicion.mostrarMando == "Nunca"
                            ? 2 : 0),
            "backdrop": .texto(disposicion.fondoEditor == "Foto propia"
                               ? "own"
                               : disposicion.fondoEditor == "Último juego"
                                   ? "game" : "none"),
        ]
        // Sin esto «Negrita» se perdía al reimportar el
        // propio .pnc; «Plano» es el defecto y no viaja,
        // como la skin vacía del original (r77).
        if disposicion.skin == "Negrita" {
            paquete.ajustes["skin"] = .texto("Negrita")
        }
        return paquete
    }

    /// Cuántos combinados/extra no caben en el .pnc
    /// exportado (ver paquete): para decirlo al
    /// compartir en vez de perderlos en silencio.
    static func extrasQueNoCaben(
        _ disposicion: DisposicionTactil) -> Int {
        let paquete = paquete(de: disposicion)
        let enPaquete = paquete.layout?.pantallas.values
            .first?.filter { $0.id.hasPrefix("extra") }.count ?? 0
        let etiquetasExtra = Set(disposicion.elementos
            .filter { $0.id.hasPrefix("extra") }
            .map(\.etiqueta))
        let combinados = sinDuplicados(
            disposicion.botonesCombinados.filter {
                !etiquetasExtra.contains($0)
            }).count
        let total = disposicion.elementos.filter {
            $0.id.hasPrefix("extra")
        }.count + combinados
        return max(0, total - enPaquete)
    }

    /// «ZL+ZR» → ["zl", "zr"]; «−++» → ["minus", "plus"].
    /// La misma lectura que bitsCombinado (el toque en
    /// juego): antes toda parte vacía era Plus («A+»
    /// exportaba A+Plus y en juego pulsaba solo A; «   »
    /// exportaba Plus y no pulsaba nada) y una etiqueta
    /// sin botón conocido salía pulsando A inventado.
    /// Sin pulsación reconocida, [] y quien exporta lo
    /// deja fuera avisando (extrasQueNoCaben) (r73).
    private static func pulsaciones(deEtiqueta etiqueta: String) -> [String] {
        var salida: [String] = []
        let limpio = etiqueta.trimmingCharacters(
            in: .whitespaces)
        if limpio == "+" || limpio.contains("++")
            || (limpio.hasPrefix("+") && limpio.count > 1) {
            salida.append("plus")
        }
        for parte in etiqueta.split(separator: "+", omittingEmptySubsequences: false) {
            let nombre = parte.trimmingCharacters(in: .whitespaces)
            let pulsa: String
            switch nombre {
            case "−", "-": pulsa = "minus"
            case "←": pulsa = "left"
            case "↑": pulsa = "up"
            case "→": pulsa = "right"
            case "↓": pulsa = "down"
            default: pulsa = nombre.lowercased()
            }
            if DocumentoControles.pulsaciones.contains(pulsa),
               !salida.contains(pulsa) {
                salida.append(pulsa)
            }
        }
        return salida
    }
}

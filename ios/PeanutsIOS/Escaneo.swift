import Foundation

/// Bandera de cancelación del escaneo: el trabajo va en una
/// tarea detached (fuera del hilo principal) y cancelar la
/// tarea de la Tienda no lo detenía.
final class BanderaCancelacionEscaneo: @unchecked Sendable {
    private let cerrojo = NSLock()
    private var valor = false
    var cancelada: Bool {
        cerrojo.lock()
        defer { cerrojo.unlock() }
        return valor
    }
    func cancelar() {
        cerrojo.lock()
        valor = true
        cerrojo.unlock()
    }
}

/// Escaneo real de la carpeta de juegos, como el LibraryScanner del original:
/// detecta NSP/XCI/NSZ/XCZ (y `.nup` ya construidos), subcarpetas por title ID
/// y carpetas de juego volcadas (romfs/exefs), y lo cruza con el catálogo de
/// perfiles. Solo lee nombres y la carátula si la carpeta la trae; no abre
/// los juegos ni descarga nada. Las claves y el firmware no se tocan aquí.
enum EscaneoBiblioteca {

    struct Detectado {
        var titleID: String?          // nil si el nombre no lo trae
        var nombreVisible: String
        var archivos: [ArchivoJuego] = []
        var rutaCaratulaRelativa: String? = nil
        var datosCaratula: Data? = nil
        /// Fecha del archivo base (o la más vieja de
        /// sus partes): LibrarySort.firstSeen del
        /// original. Sin ella todo juego importado de
        /// una carpeta vieja salía añadido hoy, «Nuevo»
        /// y primero en recientes (r71).
        var fechaArchivo: Date? = nil
        var fechaEsBase = false
    }

    struct Resultado {
        var detectados: [Detectado] = []
        var archivosIgnorados: Int = 0
        /// Se alcanzó el tope de juegos o de archivos por
        /// juego: lo aplicado es parcial y se dice.
        var truncado = false
        /// La raíz no se pudo leer (permiso caducado, carpeta movida…):
        /// quien aplica NO debe tocar la biblioteca con este resultado,
        /// porque «no detectado» aquí no significa «ya no existe».
        var errorRaiz: String? = nil
    }

    private static let extensionesJuego: Set<String> = ["nsp", "xci", "nsz", "xcz", "nup"]
    private static let extensionesImagen: Set<String> = ["jpg", "jpeg", "png"]
    // Orden fijo al buscar la carátula gemela: iterar el
    // Set daba jpg/png según la semilla de hash del
    // proceso y la carátula cambiaba entre arranques
    // cuando existían las dos (r55).
    private static let extensionesImagenOrden = ["jpg", "jpeg", "png"]
    private static let nombresCaratula: Set<String> = [
        "cover", "caratula", "carátula", "icon", "icono", "banner", "artwork", "front"
    ]
    // Regex compiladas una vez (r166-07.2,
    // r166-07.3, r166-07.4): titleID, version
    // y nombreLimpio compilaban la suya (una,
    // hasta cuatro y tres) en cada llamada,
    // y se llaman por archivo y carpeta del
    // escaneo (hasta 200.000 entradas); de lo
    // más caro de Foundation, como el
    // DateFormatter de las tarjetas. Los
    // patrones son los mismos, en su orden;
    // uno que no compilara se salta igual que
    // antes (try? por patrón).
    private static let regexTitleID = try? NSRegularExpression(
        pattern: "(?<![0-9A-Fa-f])[0-9A-Fa-f]{16}(?![0-9A-Fa-f])")
    private static let regexVersiones: [NSRegularExpression?] = [
        "\\[v([0-9]+(?:\\.[0-9]+)+)\\]",
        "\\[v([0-9]+)\\]",
        // Boundary ASCII, no \\b de ICU (Unicode):
        // «v1.2é» no tenía versión y «év1.2»
        // tampoco, por la é pegada (r53).
        "(?<![0-9A-Za-z_])v([0-9]+(?:\\.[0-9]+)+)"
            + "(?![0-9A-Za-z_])",
        "\\[([0-9]+(?:\\.[0-9]+)+)\\]",
    ].map { try? NSRegularExpression(pattern: $0) }
    private static let regexNombreLimpio:
        [(prefijo: String, regex: NSRegularExpression)] = [
        ("[", "\\[[0-9A-Fa-f]{16}\\]"),
        ("[", "\\[v?[0-9]+(?:\\.[0-9]+)*\\]"),
        ("(", "\\((?:USA|EUR|JPN|World|En|Es)[^)]*\\)"),
    ].compactMap { prefijo, patron in
        (try? NSRegularExpression(pattern: patron))
            .map { (prefijo: prefijo, regex: $0) }
    }
    private static let formatosJuego: [String: String] = [
        "nsp": "NSP", "xci": "XCI", "nsz": "NSZ",
        "xcz": "XCZ", "nup": "NUP"]
    // Extensión ya en minúsculas sin copiar
    // (r167-07.2): lowercased copiaba la
    // extensión de cada entrada del escaneo
    // (hasta 200.000) aunque ya fuera la de
    // juego/imagen en minúsculas, que es lo
    // normal; fuera de los conjuntos manda
    // el lowercased de siempre.
    private static func extensionEnMinusculas(
        _ cruda: String) -> String {
        extensionesJuego.contains(cruda)
            || extensionesImagen.contains(cruda)
            ? cruda : cruda.lowercased()
    }
    private static let profundidadMaxima = 6
    private static let tamanoMaximoCaratula = 5 * 1024 * 1024

    /// Escanea `carpeta` (ya con acceso de seguridad activo si hacía falta).
    static func escanear(carpeta: URL,
                         cancelado: @escaping () -> Bool = { false })
        -> Resultado {
        var resultado = Resultado()
        // Raíz ilegible = error, no biblioteca vacía: sin esto, un
        // bookmark caducado borraba todas las entradas y sus ajustes.
        var esCarpeta: ObjCBool = false
        guard FileManager.default.fileExists(atPath: carpeta.path,
                                             isDirectory: &esCarpeta),
              esCarpeta.boolValue else {
            resultado.errorRaiz = "La carpeta de juegos ya no está donde "
                + "estaba. Vuelve a elegirla en Importar; tu biblioteca "
                + "y tus ajustes se han conservado."
            return resultado
        }
        guard hijosSuperficiales(carpeta, maximo: 1,
                                 saltarOcultos: true) != nil else {
            resultado.errorRaiz = "No se pudo leer la carpeta de "
                + "juegos. Vuelve a elegirla en Importar; tu "
                + "biblioteca y tus ajustes se han conservado."
            return resultado
        }
        var porClave: [String: Int] = [:]   // clave -> índice en detectados
        var visitadas: Set<String> = []     // carpetas canónicas ya recorridas
        var entradasVisitadas = 0
        var bytesCaratulas = 0
        var archivosVistos: Set<String> = []

        func registrar(_ detectado: Detectado, archivo: ArchivoJuego,
                       caratula: (ruta: String, datos: Data?)?,
                       fecha: Date? = nil) {
            // Sin bajar a minúsculas: APFS de iOS distingue
            // mayúsculas y «Juego.nsp»/«juego.nsp» son dos
            // copias; con la clave en minúsculas se fundían
            // en una entrada con los archivos de ambas.
            let clave = detectado.titleID
                ?? "sin-id:\(archivo.rutaRelativa)"
            // Mismos topes que al cargar el estado guardado
            // (10.000 juegos, 4.096 archivos por juego): el
            // escaneo admitía hasta 200.000 detectados y al
            // aplicarlos la biblioteca quedaba enorme en el
            // hilo principal, el guardado pasaba de 64 MiB y
            // al reabrir desaparecía todo lo que pasara del
            // tope de carga, sin decirlo.
            if let i = porClave[clave] {
                guard resultado.detectados[i].archivos.count < 4096
                else {
                    resultado.truncado = true
                    return
                }
            } else {
                guard resultado.detectados.count < 10_000 else {
                    resultado.truncado = true
                    return
                }
            }
            // Carátulas retenidas con presupuesto: cada una
            // tenía tope (5 MiB) pero miles de juegos las
            // retenían todas y el escaneo moría por memoria.
            // Pasado el presupuesto queda la ruta, sin datos.
            // El presupuesto se gasta solo si la carátula se
            // retiene de verdad: contarla también cuando la
            // entrada ya tenía la suya (base/actualización/
            // DLC comparten carpeta y carátula) lo agotaba
            // con copias descartadas y los juegos de después
            // se quedaban sin datos.
            func caratulaRetenida(
                _ caratula: (ruta: String, datos: Data?)?
            ) -> (ruta: String, datos: Data?)? {
                guard let caratula, let datos = caratula.datos
                else { return caratula }
                if bytesCaratulas + datos.count <= 64 << 20 {
                    bytesCaratulas += datos.count
                    return caratula
                }
                return (ruta: caratula.ruta, datos: nil)
            }
            if let i = porClave[clave] {
                if archivosVistos.insert(
                    clave + "\u{1}" + archivo.rutaRelativa).inserted {
                    resultado.detectados[i].archivos.append(archivo)
                }
                // La fecha del base manda sobre la de una
                // actualización/DLC registrada antes; entre
                // bases, la más vieja.
                let esBase = archivo.tipo == .base
                    || archivo.tipo == .carpeta
                    || archivo.tipo == .construido
                if let fecha,
                   resultado.detectados[i].fechaArchivo == nil
                    || (esBase
                        && !resultado.detectados[i].fechaEsBase)
                    || (esBase
                        == resultado.detectados[i].fechaEsBase
                        && fecha
                            < resultado.detectados[i]
                                .fechaArchivo!) {
                    resultado.detectados[i].fechaArchivo = fecha
                    resultado.detectados[i].fechaEsBase = esBase
                }
                if resultado.detectados[i].rutaCaratulaRelativa == nil,
                   let caratula = caratulaRetenida(caratula) {
                    resultado.detectados[i].rutaCaratulaRelativa = caratula.ruta
                    resultado.detectados[i].datosCaratula = caratula.datos
                }
            } else {
                let caratula = caratulaRetenida(caratula)
                var nuevo = detectado
                nuevo.archivos = [archivo]
                nuevo.fechaArchivo = fecha
                nuevo.fechaEsBase = archivo.tipo == .base
                    || archivo.tipo == .carpeta
                    || archivo.tipo == .construido
                archivosVistos.insert(
                    clave + "\u{1}" + archivo.rutaRelativa)
                if let caratula {
                    nuevo.rutaCaratulaRelativa = caratula.ruta
                    nuevo.datosCaratula = caratula.datos
                }
                porClave[clave] = resultado.detectados.count
                resultado.detectados.append(nuevo)
            }
        }

        func recorrer(_ directorio: URL, profundidad: Int, titleIDPadre: String?) {
            // Cancelar la tarea de la Tienda no cancelaba el
            // trabajo detached: un escaneo sustituido seguía
            // recorriendo hasta 200.000 entradas con el acceso
            // de seguridad abierto, compitiendo con el nuevo.
            guard !cancelado(), profundidad <= profundidadMaxima
            else { return }
            // Sin ciclos por enlaces simbólicos ni duplicados por la
            // misma carpeta alcanzada por dos rutas.
            let canonica = directorio.resolvingSymlinksInPath().path
            guard visitadas.insert(canonica).inserted else { return }
            guard resultado.errorRaiz == nil,
                  let listado = hijosSuperficiales(
                      directorio,
                      maximo: max(0, 200_001 - entradasVisitadas),
                      saltarOcultos: true) else { return }
            let entradas = listado.hijos
            // Presupuesto de entradas: elegir una carpeta
            // enorme (todo el disco) recorría millones de
            // archivos y congelaba o mataba la app. Se aborta
            // como error de raíz: la biblioteca se conserva y
            // se pide una carpeta más concreta, en vez de
            // aplicar un escaneo a medias como completo.
            entradasVisitadas += entradas.count
            guard !listado.truncado,
                  entradasVisitadas <= 200_000 else {
                resultado.errorRaiz = "Esa carpeta tiene "
                    + "demasiados archivos para escanearla "
                    + "entera. Elige la carpeta donde están "
                    + "solo tus juegos; tu biblioteca y tus "
                    + "ajustes se han conservado."
                resultado.detectados = []
                return
            }

            // Carátula de esta carpeta (cover.jpg, icon.png…), si la trae.
            var caratulaCarpeta: (ruta: String, datos: Data?)? = nil
            // Orden fijo, no el del sistema de archivos:
            // cover.jpg e icon.png en la misma carpeta
            // ganaban según el listado (r55).
            // Ordenadas una vez (r166-07.1): la
            // carátula y el recorrido ordenaban
            // las mismas entradas dos veces por
            // carpeta (hasta 200.000), con
            // lastPathComponent en cada
            // comparación de las dos.
            // Nombres una vez (r167-07.1): el
            // comparador pedía lastPathComponent
            // en cada comparación (n log n
            // asignaciones por carpeta, hasta
            // 200.000 entradas). sorted es
            // estable y los índices parten en
            // el mismo orden: misma lista.
            let nombresEntradas = entradas.map {
                $0.lastPathComponent
            }
            // Índices y extensiones una vez
            // (r168-07.1): ordenadas copiaba el
            // array de URL por carpeta y el
            // recorrido pedía otra vez
            // lastPathComponent y pathExtension
            // de cada entrada, ya pedidos para
            // ordenar y para la carátula.
            let extensionesEntradas = entradas.map {
                extensionEnMinusculas($0.pathExtension)
            }
            let ordenadas = entradas.indices.sorted {
                antesUTF16(nombresEntradas[$0],
                           nombresEntradas[$1])
            }
            for indice in ordenadas {
                let entrada = entradas[indice]
                // Extensión antes que la base
                // (r166-07.5): deletingPathExtension
                // y el lowercased de la base se
                // pagaban en cada entrada aunque
                // no fuera imagen, que es lo
                // normal; la base solo manda si
                // la extensión es de imagen.
                let ext = extensionesEntradas[indice]
                guard extensionesImagen.contains(ext)
                else { continue }
                let baseCruda = entrada
                    .deletingPathExtension()
                    .lastPathComponent
                let base = nombresCaratula
                    .contains(baseCruda)
                    ? baseCruda : baseCruda.lowercased()
                // Solo archivo regular: una carpeta
                // «cover.jpg» tapaba la carátula real
                // (icon.png) y dejaba su ruta muerta (r56).
                if nombresCarpetaEsCaratula(base),
                   (try? entrada.resourceValues(
                       forKeys: [.isRegularFileKey]))?
                       .isRegularFile == true {
                    caratulaCarpeta = (relativa(entrada, desde: carpeta), leerCaratula(entrada))
                    break
                }
            }

            for indice in ordenadas {
                let entrada = entradas[indice]
                let esCarpeta = (try? entrada.resourceValues(forKeys: [.isDirectoryKey]))?
                    .isDirectory ?? false
                let nombre = nombresEntradas[indice]
                if esCarpeta {
                    let idCarpeta = titleID(en: nombre)
                    // Carpeta de volcado del original (base/,
                    // updates/<versión>/, dlc/<title ID>/ dentro):
                    // UNA entrada, la carpeta entera, que es lo que
                    // pack_dump.scan lee. Sin esto se registraban
                    // base/, updates/… y dlc/… como carpetas sueltas
                    // y el constructor recibía base/ a secas, sin
                    // actualización ni DLC.
                    if esCarpetaDeVolcado(entrada) {
                        let id = idCarpeta ?? titleIDPadre
                        let archivo = ArchivoJuego(
                            nombre: nombre,
                            rutaRelativa: relativa(entrada, desde: carpeta),
                            formato: "carpeta",
                            tipo: .carpeta,
                            versionDetectada: version(en: nombre))
                        registrar(Detectado(titleID: id,
                                            nombreVisible: nombreLimpio(nombre)),
                                  archivo: archivo,
                                  caratula: caratulaEn(entrada, raiz: carpeta) ?? caratulaCarpeta,
                                  fecha: (try? entrada.resourceValues(
                                      forKeys: [.contentModificationDateKey]))?
                                      .contentModificationDate)
                    } else if esCarpetaDeJuego(entrada) {
                        // Carpeta de juego volcada: romfs/ o exefs/ dentro.
                        let id = idCarpeta ?? titleIDPadre
                        let archivo = ArchivoJuego(
                            nombre: nombre,
                            rutaRelativa: relativa(entrada, desde: carpeta),
                            formato: "carpeta",
                            tipo: .carpeta,
                            versionDetectada: version(en: nombre))
                        registrar(Detectado(titleID: id,
                                            nombreVisible: nombreLimpio(nombre)),
                                  archivo: archivo,
                                  caratula: caratulaEn(entrada, raiz: carpeta) ?? caratulaCarpeta,
                                  fecha: (try? entrada.resourceValues(
                                      forKeys: [.contentModificationDateKey]))?
                                      .contentModificationDate)
                    } else if profundidad >= profundidadMaxima {
                        // Más hondo no se baja: sin decirlo,
                        // un juego a 7 carpetas de profundidad
                        // faltaba en silencio y su entrada
                        // anterior quedaba huérfana oculta
                        // como si el archivo ya no estuviera.
                        resultado.truncado = true
                    } else {
                        recorrer(entrada, profundidad: profundidad + 1,
                                 titleIDPadre: idCarpeta ?? titleIDPadre)
                    }
                    continue
                }

                let ext = extensionesEntradas[indice]
                guard extensionesJuego.contains(ext) else {
                    if !extensionesImagen.contains(ext) { resultado.archivosIgnorados += 1 }
                    continue
                }
                let id = titleID(en: nombre) ?? titleIDPadre
                var tipo: TipoArchivoJuego
                if ext == "nup" {
                    tipo = .construido
                } else if let id {
                    tipo = tipoPorTitleID(id)
                } else {
                    tipo = .base
                }
                // Nombre típico de volcado con el title ID del base
                // pero marcador de parte: «Juego [0100…000][v65536]
                // [UPD].nsp» es la actualización y «…[DLC].nsp» un
                // DLC, aunque el ID del nombre sea el del base. El
                // importador confirma por contenido al construir;
                // aquí solo se agrupa con su juego.
                // Sin «[» ni «(» no hay marcador
                // (r166-07.6): uppercased copiaba
                // el nombre de cada archivo base
                // para buscar cinco marcadores que
                // empiezan por corchete o
                // paréntesis.
                if tipo == .base,
                   nombre.contains("[")
                    || nombre.contains("(") {
                    let mayusculas = nombre.uppercased()
                    if mayusculas.contains("[UPD]")
                        || mayusculas.contains("(UPD)")
                        || mayusculas.contains("[UPDATE]") {
                        tipo = .actualizacion
                    } else if mayusculas.contains("[DLC]")
                        || mayusculas.contains("(DLC)") {
                        tipo = .dlc
                    }
                }
                let archivo = ArchivoJuego(
                    nombre: nombre,
                    rutaRelativa: relativa(entrada, desde: carpeta),
                    formato: formatosJuego[ext]
                        ?? ext.uppercased(),
                    tipo: tipo,
                    versionDetectada: version(en: nombre))
                // Carátula con el mismo nombre que el juego, si existe.
                var caratula = caratulaCarpeta
                for extImagen in extensionesImagenOrden {
                    let candidata = entrada.deletingPathExtension()
                        .appendingPathExtension(extImagen)
                    if (try? candidata.resourceValues(
                           forKeys: [.isRegularFileKey]))?
                           .isRegularFile == true {
                        caratula = (relativa(candidata, desde: carpeta),
                                    leerCaratula(candidata))
                        break
                    }
                }
                registrar(Detectado(titleID: id,
                                    nombreVisible: nombreLimpio(
                                        entrada.deletingPathExtension().lastPathComponent)),
                          archivo: archivo, caratula: caratula,
                          fecha: (try? entrada.resourceValues(
                              forKeys: [.contentModificationDateKey]))?
                              .contentModificationDate)
            }
        }

        recorrer(carpeta, profundidad: 0, titleIDPadre: nil)
        return resultado
    }

    // MARK: Piezas

    /// Carátula en la raíz de una carpeta de juego (cover.jpg, icon.png…).
    private static func caratulaEn(_ carpetaJuego: URL, raiz: URL)
        -> (ruta: String, datos: Data?)? {
        guard let entradas = hijosSuperficiales(
            carpetaJuego, maximo: 4096,
            saltarOcultos: true)?.hijos else { return nil }
        // Nombres una vez (r167-07.1), como
        // en recorrer.
        let nombresEntradas = entradas.map {
            $0.lastPathComponent
        }
        // Sin copiar las URL ordenadas
        // (r168-07.1), como en recorrer.
        for indice in entradas.indices.sorted(by: {
            antesUTF16(nombresEntradas[$0],
                       nombresEntradas[$1])
        }) {
            let entrada = entradas[indice]
            // Como en recorrer (r166-07.5): la
            // base solo si la extensión es de
            // imagen.
            let ext = extensionEnMinusculas(
                entrada.pathExtension)
            guard extensionesImagen.contains(ext)
            else { continue }
            let baseCruda = entrada
                .deletingPathExtension()
                .lastPathComponent
            let base = nombresCaratula.contains(baseCruda)
                ? baseCruda : baseCruda.lowercased()
            if nombresCaratula.contains(base),
               (try? entrada.resourceValues(
                   forKeys: [.isRegularFileKey]))?
                   .isRegularFile == true {
                return (relativa(entrada, desde: raiz), leerCaratula(entrada))
            }
        }
        return nil
    }

    private static func nombresCarpetaEsCaratula(_ base: String) -> Bool {
        nombresCaratula.contains(base)
    }

    /// Carpeta de volcado en el formato del original: `base/` con
    /// exefs/romfs/program dentro, `updates/<versión numérica>/`, o
    /// un `nsp-direct.tsv` (directo ya importado). Su actualización
    /// y sus DLC viven dentro (`updates/`, `dlc/`).
    private static func esCarpetaDeVolcado(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent("nsp-direct.tsv").path) {
            return true
        }
        let base = url.appendingPathComponent("base", isDirectory: true)
        for marca in ["exefs", "romfs", "program"] {
            var esCarpeta: ObjCBool = false
            if fm.fileExists(atPath: base.appendingPathComponent(marca).path,
                             isDirectory: &esCarpeta), esCarpeta.boolValue {
                return true
            }
        }
        let updates = url.appendingPathComponent("updates", isDirectory: true)
        if let versiones = hijosSuperficiales(
            updates, maximo: 4096, saltarOcultos: true)?.hijos,
           versiones.contains(where: {
               !$0.lastPathComponent.isEmpty
                   // Dígitos ASCII: isNumber acepta «²» y una
                   // carpeta updates/² contaba como versión
                   // (r50; el original mira dígitos decimales).
                   && $0.lastPathComponent.allSatisfy {
                       $0.isASCII && $0.isNumber
                   }
           }) {
            return true
        }
        return false
    }

    private static func esCarpetaDeJuego(_ url: URL) -> Bool {
        let fm = FileManager.default
        for marca in ["romfs", "exefs"] {
            var esCarpeta: ObjCBool = false
            if fm.fileExists(atPath: url.appendingPathComponent(marca).path,
                             isDirectory: &esCarpeta), esCarpeta.boolValue {
                return true
            }
        }
        return false
    }

    private static func leerCaratula(_ url: URL) -> Data? {
        // Por trozos con tope y solo archivo regular: mirar
        // el tamaño y luego Data(contentsOf:) dejaba pasar
        // un FIFO (tamaño 0, lectura que bloquea el escaneo)
        // y un archivo que crece entre medias.
        url.datosSiNoPasaDe(tamanoMaximoCaratula)
    }

    private static func relativa(_ url: URL, desde raiz: URL) -> String {
        rutaRelativa(url, desde: raiz)
    }

    /// Ruta relativa a la carpeta de juegos. Primero
    /// léxica, sin resolver enlaces: una subcarpeta
    /// enlazada a fuera de la carpeta daba rutas de su
    /// destino, que no cuelgan de la raíz, y quedaba solo
    /// el nombre — el constructor apuntaba a una ruta
    /// que no existe y la vía 04… no casaba con la
    /// entrada SINID del mismo archivo. Si la léxica no
    /// cuelga de la raíz (/var frente a /private/var),
    /// se resuelven enlaces como antes.
    static func rutaRelativa(_ url: URL, desde raiz: URL)
        -> String {
        func relativa(_ destino: [String],
                      _ base: [String]) -> String? {
            // Sin copiar el prefijo (r166-07.7):
            // Array(prefix) copiaba los
            // componentes de la raíz por archivo
            // escaneado para compararlos;
            // starts(with:) compara en sitio.
            guard destino.count > base.count,
                  destino.starts(with: base)
            else { return nil }
            return destino.dropFirst(base.count)
                .joined(separator: "/")
        }
        if let lexico = relativa(url.pathComponents,
                                 raiz.pathComponents) {
            return lexico
        }
        return relativa(
            url.resolvingSymlinksInPath().pathComponents,
            raiz.resolvingSymlinksInPath().pathComponents)
            ?? url.lastPathComponent
    }

    /// Title ID de 16 hex en el nombre, p. ej. `Juego [0100C49025D3E000][v1.0].nsp`.
    static func titleID(en texto: String) -> String? {
        // Con límites: 16 hex dentro de un hash más largo no es un
        // title ID. Se miran todos, no solo el primero: un
        // hash de 16 hex antes del title ID («Juego
        // [DEADBEEFDEADBEEF] [0100…000].nsp») lo tapaba y el
        // juego quedaba sin id. Y 04… también es title ID
        // (programa 1 de una edición Switch 2, ver
        // tipoPorTitleID): exigir 01 dejaba esa rama muerta
        // y su carpeta/archivo nunca se detectaba (r59).
        // Sin «01» ni «04» no hay title ID
        // (r168-07.2): la coincidencia que
        // vale empieza por uno de los dos y
        // la regex escaneaba cada nombre de
        // archivo/carpeta aunque no llevara
        // ninguno.
        guard texto.contains("01")
                || texto.contains("04"),
              let regex = regexTitleID else { return nil }
        // Sin materializar todas las
        // coincidencias ni subir cada una
        // (r167-07.5): matches construía el
        // array entero y uppercased copiaba
        // cada hash de 16 hex del nombre por
        // archivo/carpeta, también tras dar
        // con el title ID. Se para en el
        // primero 01/04 y solo ese se sube;
        // el prefijo son dígitos, iguales
        // antes y después de uppercased.
        var encontrado: String?
        regex.enumerateMatches(
            in: texto,
            range: NSRange(texto.startIndex...,
                           in: texto)) { m, _, parar in
            guard let m,
                  let rango = Range(m.range, in: texto)
            else { return }
            let trozo = texto[rango]
            if trozo.hasPrefix("01")
                || trozo.hasPrefix("04") {
                encontrado = String(trozo).uppercased()
                parar.pointee = true
            }
        }
        return encontrado
    }

    /// Versión en el nombre: `[v1.2.0]`, `[v65536]` (número de versión
    /// de Switch tal cual), `v1.2.0` o `[1.2.0]`.
    static func version(en texto: String) -> String? {
        // Despacho por lo que cada patrón
        // exige (r168-07.3): las cuatro regex
        // escaneaban cada nombre por archivo/
        // carpeta aunque no llevara «[» ni
        // «v» seguida de dígito. El orden de
        // prioridad 1-4 no cambia; un patrón
        // sin su arranque no puede casar.
        var hayCorcheteV = false
        var hayVNumero = false
        var hayCorcheteNumero = false
        var previo: Character?
        for caracter in texto {
            if previo == "[" {
                if caracter == "v" { hayCorcheteV = true }
                if caracter.isASCII, caracter.isNumber {
                    hayCorcheteNumero = true
                }
            }
            if previo == "v", caracter.isASCII,
               caracter.isNumber {
                hayVNumero = true
            }
            previo = caracter
        }
        let posibles = [hayCorcheteV, hayCorcheteV,
                        hayVNumero, hayCorcheteNumero]
        for (indice, regex) in regexVersiones.enumerated()
        where indice >= posibles.count
            || posibles[indice] {
            if let regex,
               let m = regex.firstMatch(in: texto,
                                        range: NSRange(texto.startIndex..., in: texto)),
               m.numberOfRanges > 1,
               let rango = Range(m.range(at: 1), in: texto) {
                return String(texto[rango])
            }
        }
        return nil
    }

    /// Base `…000`, actualización `…800`, DLC el resto, como en
    /// Switch. Un title ID `04…` es el programa 1 de una edición
    /// Switch 2 (su DLC conserva el `01…` del base, pack_dump.py):
    /// es un juego, no un DLC.
    static func tipoPorTitleID(_ id: String) -> TipoArchivoJuego {
        if id.hasPrefix("04") { return .base }
        if id.hasSuffix("000") { return .base }
        if id.hasSuffix("800") { return .actualizacion }
        return .dlc
    }

    /// Title ID base de una actualización/DLC, para cruzar con el
    /// catálogo y agrupar las partes con su juego. La cuenta del
    /// original (pack_dump.dlc_index): DLC = base + 0x1000 + índice
    /// (índice 1…2000 en los 12 bits bajos), actualización =
    /// base + 0x800, parche de datos de un DLC = DLC + 0x800. La
    /// versión anterior (quitar los 3 últimos dígitos y poner 000)
    /// solo acertaba con la actualización: un DLC 01007EF00011F001
    /// daba base 01007EF00011F000 en vez de 01007EF00011E000 y
    /// quedaba como juego suelto sin perfil, nunca junto a su base.
    static func titleIDBase(_ id: String) -> String {
        guard id.count == 16, !id.hasPrefix("04"),
              let valor = UInt64(id, radix: 16) else { return id }
        let bajo = valor & 0xFFF
        let base: UInt64
        if bajo == 0 {
            base = valor
        } else if bajo == 0x800 {
            base = valor - 0x800                    // actualización
        } else if bajo > 0x800 {
            let dlc = valor - 0x800                 // parche de datos
            base = dlc - 0x1000 - (dlc & 0xFFF)
        } else {
            base = valor - 0x1000 - bajo            // DLC
        }
        return String(format: "%016llX", base)
    }

    /// Índice AOC de un DLC para su juego (pack_dump.dlc_index, el
    /// nombre en DM_AOC_DIR y en las filas aoc de pack.tsv), o nil
    /// si ese title ID no es un DLC de ese base (índice 1…2000).
    static func indiceDLC(_ id: String, base baseID: String) -> Int? {
        guard let tid = UInt64(id, radix: 16),
              let app = UInt64(baseID, radix: 16) else { return nil }
        let mascara: UInt64 = 0x00FF_FFFF_FFFF_FFFF
        let indice = Int64(tid & mascara)
            - Int64(app & mascara & ~UInt64(0xFF)) - 0x1000
        return (1...2000).contains(indice) ? Int(indice) : nil
    }

    /// Nombre visible sin title ID, versión ni corchetes de volcado.
    static func nombreLimpio(_ texto: String) -> String {
        var nombre = texto
        // Prefiltro por el primer carácter
        // del patrón (r167-07.6): las tres
        // sustituciones copiaban el nombre
        // por juego aunque no llevara «[» ni
        // «(», que es lo normal; sin ese
        // carácter la regex no puede casar.
        for (prefijo, regex) in regexNombreLimpio
        where nombre.contains(prefijo) {
            nombre = regex.stringByReplacingMatches(
                in: nombre,
                range: NSRange(nombre.startIndex..., in: nombre),
                withTemplate: "")
        }
        // Sin «_» no se copia (r166-07.4):
        // replacingOccurrences copiaba el
        // nombre aunque no llevara guion bajo.
        if nombre.contains("_") {
            nombre = nombre.replacingOccurrences(of: "_", with: " ")
        }
        nombre = nombre.trimmingCharacters(in: .whitespaces)
        // Colapso en una pasada por escalares
        // (r167-07.6): el while copiaba el
        // nombre por cada nivel de la racha
        // de espacios. Repetir «  » -> « »
        // deja un espacio por racha de
        // U+0020, que es lo que hace esto;
        // por escalares, como la sustitución
        // (un espacio con marca combinada
        // sigue contando como espacio).
        if nombre.contains("  ") {
            var vista = String.UnicodeScalarView()
            var espacioPrevio = false
            for escalar in nombre.unicodeScalars {
                if escalar == " " {
                    if espacioPrevio { continue }
                    espacioPrevio = true
                } else {
                    espacioPrevio = false
                }
                vista.append(escalar)
            }
            nombre = String(vista)
        }
        // Invisibles/bidi fuera, como el nombre de
        // usuario/Mii: una carpeta «Juego\u{202E}[UPD]»
        // se pintaba disfrazada en la biblioteca y su
        // SINID-… llevaba el bidi a rutas y registros.
        let seguro = ModsYTrucosAplicados
            .nombreVisibleSeguro(nombre)
            .trimmingCharacters(in: .whitespaces)
        return seguro.isEmpty
            ? ModsYTrucosAplicados.nombreVisibleSeguro(texto)
            : seguro
    }
}

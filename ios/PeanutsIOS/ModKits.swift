import CryptoKit
import Darwin
import Foundation

/// «Get mods», mod kits y disposiciones de mod, traducción de
/// `mods/ModCatalog.java`, `mods/ModSource.java`,
/// `build/ModKits.java`, `mods/ModPort.java` y el detector de
/// `mods/ModImporter.java` del original 0.2.3.
///
/// - Peanuts no tiene catálogo de mods que descargue mods: «Get
///   mods» enseña los probados y **Obtener** abre la página de
///   descarga del mod en el navegador. La app nunca descarga un
///   mod ni un truco.
/// - Lo único que baja para mods es el mod kit (la receta que
///   convierte un mod de otra versión), de las releases del
///   original, solo tras el sí del jugador, con la lista firmada
///   (ECDSA P-256, la clave pública de `kits/signing-key.pub`) y
///   el SHA-256 de cada kit comprobado. Un kit es solo datos.
/// - La receta se analiza y se planifica aquí (qué archivos van
///   dónde); aplicar sus ediciones sobre los archivos del juego
///   (texto, texturas, paneles) necesita la RomFS del juego y la
///   instalación de mods del motor, y se declara.
enum ModKits {
    /// Nivel de receta que esta app sabe leer (ModPort.LEVEL).
    static let nivelReceta = 2
    static let maxKit = 1 << 20
    static let maxLista = 1 << 20
    /// La release de kits de la línea 0.2 (Kits.tag del original).
    static let base = "https://github.com/igawa6/peanuts-native"
        + "/releases/download/kits-0.2/"
    private static let anfitriones = ["github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"]
    /// Clave pública de las releases (kits/signing-key.pub del
    /// original, SPKI en base64): con ella se verifica la lista.
    private static let clavePublicaSPKI =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqiFdh7Ic5uuyMd0tgHXulOuZ6wxe"
        + "m+5QKSmoWn/CqFn4naBB2gByWWcYMVR2Ot5JiLeIFB4pKC32Puf2FTp31g=="
    // La clave construida una vez
    // (r153-08.6): firmado() decodificaba el
    // base64 y construía la P256 en cada
    // verificación de lista/kit.
    private static let clavePublica:
        P256.Signing.PublicKey? = {
            guard let spki = Data(
                base64Encoded: clavePublicaSPKI),
                  spki.count >= 65
            else { return nil }
            return try? P256.Signing.PublicKey(
                x963Representation: spki.suffix(65))
        }()

    /// CRLF/CR a LF y corte por LF, por
    /// bytes (r195-08.4): contains/range/
    /// hasPrefix/dropFirst y split por
    /// grafemas no cortaban como el
    /// split("\n") de Java tras normalizar
    /// —un LF con marca combinada detrás
    /// es un solo Character distinto de
    /// "\n" y la línea no se partía, y el
    /// CRLF con marca tras el LF dejaba
    /// una línea de más—. Los bytes 13/10
    /// solo aparecen en CR/LF. Mismas
    /// líneas que el original, vacías
    /// incluidas; las env no van por aquí
    /// (lineasEnv/lineasManuales casan
    /// entre sí como hasta ahora).
    private static func saltosFisicos(
        _ texto: some StringProtocol) -> String {
        guard texto.utf8.contains(13) else {
            return String(texto)
        }
        var salida: [UInt8] = []
        salida.reserveCapacity(texto.utf8.count)
        var trasCR = false
        for byte in texto.utf8 {
            if trasCR {
                trasCR = false
                if byte == 10 { continue }
            }
            if byte == 13 {
                salida.append(10)
                trasCR = true
            } else {
                salida.append(byte)
            }
        }
        return String(decoding: salida, as: UTF8.self)
    }

    /// Trozos por LF byte a byte, vacías
    /// incluidas, sin copiar el texto.
    private static func trozosPorLF<S: StringProtocol>(
        _ texto: S) -> [Substring] {
        var trozos: [Substring] = []
        var inicio = texto.startIndex
        for indice in texto.utf8.indices
        where texto.utf8[indice] == 10 {
            trozos.append(texto[inicio..<indice])
            inicio = texto.index(after: indice)
        }
        trozos.append(texto[inicio...])
        return trozos
    }

    /// Líneas físicas (CRLF/CR/LF), como el `split("\n")`
    /// tras normalizar del original. `components(
    /// separatedBy: .newlines)` también corta en
    /// U+0085/U+2028/U+2029 y en VT/FF: una nota de la
    /// lista firmada, un nombre de truco o un comentario
    /// de .pchtxt con uno de esos caracteres se partía
    /// en dos «líneas» y la segunda tumbaba el análisis
    /// entero o escondía la cabecera (r45). Los env no
    /// usan esto: al arrancar, `lineasManuales` parte
    /// solo por «\n» (r69) y sus detectores casan con
    /// eso vía `lineasEnv`, no con el original.
    static func lineasFisicas(_ texto: String) -> [String] {
        trozosFisicos(texto).map(String.init)
    }

    /// lineasFisicas en trozos sin copiar (r92): el
    /// manifiesto de copia (32 MiB) copiaba cada
    /// línea y cada campo, y retenía una ruta de
    /// megas en el mapa antes de juzgar su largo.
    /// El trozo retiene el texto normalizado.
    static func trozosFisicos<S: StringProtocol>(
        _ texto: S) -> [Substring] {
        // Genérico (r95): analizarLista copiaba el
        // resto de la lista a String solo para
        // partirlo; un Substring comparte el texto.
        if texto.utf8.contains(13) {
            return trozosPorLF(saltosFisicos(texto))
        }
        return trozosPorLF(texto)
    }

    /// Líneas env como el arranque tras r69: solo
    /// «\n», como el `envLines` del original.
    /// `isNewline` también cortaba en CR suelto,
    /// VT/FF, NEL y U+2028/U+2029: el detector veía
    /// una manual tras uno de esos caracteres que
    /// al arrancar es parte del valor anterior y no
    /// corre, y al re-unir el entorno extra con «\n»
    /// esa manual pasaba a mandar de verdad (r70).
    /// El «\r» de un CRLF queda al final de la línea
    /// y lo quita el recorte Java de cada detector,
    /// como en `lineasManuales`.
    static func lineasEnv(_ texto: String) -> [String] {
        texto.split(separator: "\n").map(String.init)
    }

    /// lineasEnv en trozos sin copiar (r94): la
    /// huella Local copiaba cada línea del
    /// entorno extra en cada render, antes de
    /// mirar su caché. Nombre propio (r95): se
    /// llamaba igual que el de vacías incluidas
    /// de abajo, con la misma firma, y eso no
    /// compila (redeclaración inválida).
    static func trozosEnvSinVacias(
        _ texto: String) -> [Substring] {
        texto.split(separator: "\n")
    }

    /// El entorno extra en trozos sin copiar (r92):
    /// emitir (tres claves), trucos y Companion
    /// copiaban cada línea a String, filtraban dos
    /// veces y unían el resultado entero para
    /// compararlo con el original en cada
    /// sincronización —un entorno guardado de megas
    /// en una línea se copiaba varias veces aunque
    /// nada cambiara—. Trozos con vacías incluidas:
    /// unidas tal cual devuelven el original.
    static func trozosEnv(_ texto: String) -> [Substring] {
        texto.split(separator: "\n",
                    omittingEmptySubsequences: false)
    }

    /// recortarJava sobre un trozo, sin copiarlo.
    static func recortarJavaTrozo(
        _ texto: Substring) -> Substring {
        let escalares = texto.unicodeScalars
        var inicio = escalares.startIndex
        while inicio < escalares.endIndex,
              escalares[inicio].value <= 0x20 {
            inicio = escalares.index(after: inicio)
        }
        var fin = escalares.endIndex
        while fin > inicio {
            let previo = escalares.index(before: fin)
            guard escalares[previo].value <= 0x20
            else { break }
            fin = previo
        }
        return texto[inicio..<fin]
    }

    /// Texto nuevo del entorno extra, o nil si no hay
    /// que tocarlo: sin cambio y sin líneas vacías
    /// (recorte Java) el unido es el original y no se
    /// construye. Con cambio se unen los trozos no
    /// vacíos, como el filtro de antes.
    static func reescribirEnv(_ lineas: [Substring],
                              cambio: Bool,
                              original: String) -> String? {
        // Una pasada (r178-08.1): contains
        // buscaba una línea vacía, filter las
        // re-juzgaba todas, joined copiaba el
        // entorno entero (megas) y la igualdad
        // con el original lo re-escaneaba. Se
        // monta solo si hay cambio o vacía, y
        // la igualdad se lleva byte a byte al
        // montar: mismo nil y mismo texto.
        var vacias: Set<Int> = []
        // Por índices (r202-08.1):
        // enumerated copiaba cada línea
        // del entorno (megas) en las dos
        // pasadas para juzgarla/unirla.
        for indice in lineas.indices
        where recorteJavaVacio(lineas[indice]) {
            vacias.insert(indice)
        }
        guard cambio || !vacias.isEmpty else { return nil }
        var nuevo = ""
        var primero = true
        var igualAlOriginal = true
        var indiceOriginal = original.utf8.startIndex
        func comparar(_ trozo: Substring) {
            guard igualAlOriginal else { return }
            for byte in trozo.utf8 {
                guard indiceOriginal < original.utf8.endIndex,
                      original.utf8[indiceOriginal] == byte
                else {
                    igualAlOriginal = false
                    return
                }
                indiceOriginal = original.utf8
                    .index(after: indiceOriginal)
            }
        }
        for indice in lineas.indices
        where !vacias.contains(indice) {
            if !primero {
                nuevo += "\n"
                comparar("\n")
            }
            primero = false
            nuevo += lineas[indice]
            comparar(lineas[indice])
        }
        if igualAlOriginal,
           indiceOriginal != original.utf8.endIndex {
            igualAlOriginal = false
        }
        return igualAlOriginal ? nil : nuevo
    }

    /// Recorte como el `trim()` de Java del original: solo
    /// escalares ≤ U+0020. `.whitespaces` recorta también
    /// los Zs (NBSP incluido) y deja controles como U+0001:
    /// una nota de solo NBSP anulaba la lista firmada aquí
    /// y valía allí, una de solo U+0001 al revés, y un
    /// campo de receta o una línea «@nsobid-» con U+0001
    /// delante no se juzgaba aquí y sí allí (r47).
    static func recortarJava(_ texto: String) -> String {
        // Sin nada que recortar, el mismo texto (r88):
        // reconstruirlo copiaba entero un title_id o una
        // versión de megas de un package.json/manifiesto
        // companion (hasta 64 MiB) antes de validarlos
        // contra 16/32 caracteres, y cada línea de env
        // en cada render de la huella Local. Devolver el
        // original comparte almacenamiento (CoW) y el
        // valor es idéntico.
        if let primero = texto.unicodeScalars.first,
           let ultimo = texto.unicodeScalars.last,
           primero.value > 0x20, ultimo.value > 0x20 {
            return texto
        }
        var escalares = texto.unicodeScalars[...]
        while let primero = escalares.first, primero.value <= 0x20 {
            escalares = escalares.dropFirst()
        }
        while let ultimo = escalares.last, ultimo.value <= 0x20 {
            escalares = escalares.dropLast()
        }
        return String(String.UnicodeScalarView(escalares))
    }

    /// Plegado de nombre como lo ve APFS: el plegado
    /// completo de caja (ſ→s, ς→σ, µ→μ, ß→ss, ﬀ→ff,
    /// K→k), el mismo que ya usan la identidad de
    /// carpetas de Modelos (r56) y la clave de
    /// duplicados del zip companion (r53). Aquí se
    /// hacía `lowercased()` más el trío ſ/ς/µ (r55) y
    /// «straße/…» y «strasse/…» (o «ﬀ…» y «ff…») eran
    /// claves distintas en duplicados de partidas,
    /// mods, staging y huella, siendo la misma ruta
    /// al extraer/escenificar: la segunda pisaba la
    /// ya validada (r88). Sin el trío, además,
    /// «romfſ/» no era romfs, «romfs/ſkyline/
    /// pluginſ/*.nro» no era código y se escenificaba
    /// en el overlay —en APFS esa ruta ES skyline/
    /// plugins y el cargador la lee—, un «.ipſ» no
    /// era parche para la puerta de build y la receta
    /// aceptaba «romfs/x.nſo» como datos (r55). Solo
    /// para nombres que nombran archivo/carpeta en
    /// este sistema de archivos o que el motor busca
    /// por ruta; la identidad de máquina (title ID,
    /// hex, host, tier) sigue con su plegado
    /// ASCII/Java de antes. Los llamadores que cortan
    /// el original por la longitud de un prefijo
    /// plegado («.parcial-», «.tmp-»…) no se
    /// desalinean: ninguna expansión (ß→ss, ﬀ→ff)
    /// puede formar esos prefijos, y si la hubiera
    /// dentro de la zona, el resto no parsea como
    /// UUID/id y no se toca nada.
    /// Escalares cuyo plegado de caja y forma
    /// canónica son ellos mismos (r146-08.11):
    /// latinas minúsculas sin ß, griegas sin ς,
    /// cirílicas minúsculas, kana, CJK, hangul
    /// precompuesto, hebreas y árabes sin
    /// marcas. Sin marcas combinadas en los
    /// rangos, la precomposición tampoco mueve
    /// la secuencia. Fuera de aquí manda ICU.
    static func esIdentidadPlegadoAPFS(
        _ texto: String) -> Bool {
        texto.unicodeScalars.allSatisfy { escalar in
            switch escalar.value {
            case 0..<128, 0xE0...0xF6, 0xF8...0xFE,
                 0xFF, 0x3B1...0x3C1, 0x3C3...0x3CB,
                 0x430...0x44F, 0x451,
                 0x3041...0x3096, 0x30A1...0x30FA,
                 0x4E00...0x9FFF, 0xAC00...0xD7A3,
                 0x5D0...0x5EA, 0x627...0x64A:
                return true
            default:
                return false
            }
        }
    }

    // Caché de plegados cortos (r146-08.11): el
    // mismo componente envoltorio no ASCII se
    // plegaba con ICU por cada nombre del mod.
    private static let cerrojoPlegadoAPFS = NSLock()
    nonisolated(unsafe) private static var
        cachePlegadoAPFS: [String: String] = [:]
    nonisolated(unsafe) private static var
        cacheClaveAPFS: [String: String] = [:]

    private static func plegadoAPFSCacheado(
        _ texto: String,
        clave: Bool) -> String {
        // Tope por prefijo (r175-08.5):
        // utf8.count recorría entero un
        // componente de zip de 64 KiB por
        // entrada para no cachearlo, y la
        // clave resumida contaba y copiaba
        // a Data un id de megas por
        // sincronización/render.
        let cacheable = texto.utf8.prefix(65).count <= 64
        if cacheable {
            cerrojoPlegadoAPFS.lock()
            let guardado = clave
                ? cacheClaveAPFS[texto]
                : cachePlegadoAPFS[texto]
            cerrojoPlegadoAPFS.unlock()
            if let guardado { return guardado }
        }
        let plegado = texto.folding(
            options: [.caseInsensitive], locale: nil)
        let resultado = clave
            ? plegado
                .precomposedStringWithCanonicalMapping
            : plegado
        if cacheable {
            cerrojoPlegadoAPFS.lock()
            if clave {
                if cacheClaveAPFS.count < 8192 {
                    cacheClaveAPFS[texto] = resultado
                }
            } else if cachePlegadoAPFS.count < 8192 {
                cachePlegadoAPFS[texto] = resultado
            }
            cerrojoPlegadoAPFS.unlock()
        }
        return resultado
    }

    static func plegadoAPFS(_ texto: String) -> String {
        // ASCII sin ICU (r145-08.11): el plegado de
        // caja de un texto ASCII es bajar A-Z y
        // nada más, pero se pagaba una llamada ICU
        // por componente de ruta: un mod artesanal
        // de 162 098 nombres «a/a/…/romfs/f» (100
        // componentes cada uno, dentro de los
        // topes de nombresEnZip) eran ~16 millones
        // de plegados al canonicalizar y filtrar.
        var hayMayuscula = false
        var hayNoASCII = false
        for byte in texto.utf8 {
            if byte >= 128 { hayNoASCII = true }
            if (65...90).contains(byte) {
                hayMayuscula = true
            }
        }
        if !hayNoASCII {
            return hayMayuscula
                ? minusculasASCII(texto) : texto
        }
        // No ASCII identidad o repetido
        // (r146-08.11): «é/é/…/romfs/f» en
        // 162 098 nombres pagaba ICU por
        // componente igual que el «a/a/…» de
        // r145; la vía ASCII no lo cubría.
        if esIdentidadPlegadoAPFS(texto) {
            return hayMayuscula
                ? minusculasASCII(texto) : texto
        }
        return plegadoAPFSCacheado(texto,
                                   clave: false)
    }

    /// Sufijo/prefijo del plegado APFS sin plegar la
    /// ruta entera (r94): esParche, tocaCodigo y el
    /// parche suelto plegaban cada nombre de hasta
    /// 1 KiB —200.000 por mod— para mirar sus
    /// últimos bytes. Solo se pliega la cola (o la
    /// cabeza) que puede formar el sufijo: cada
    /// escalar plegado sale de uno de ≤4 bytes
    /// (ß→ss y ligaduras expanden, nunca borran),
    /// así que 4 bytes por carácter buscado bastan
    /// y un corte a mitad de escalar en el borde
    /// solo deja un reemplazo antes del sufijo.
    /// Mismo veredicto que
    /// plegadoAPFS(texto).hasSuffix(sufijo),
    /// «.ipſ» incluido.
    static func sufijoPlegadoAPFS(
        _ texto: some StringProtocol,
        _ sufijo: String) -> Bool {
        let cola = texto.utf8.suffix(4 * sufijo.utf8.count)
        return plegadoAPFS(String(decoding: cola,
                                  as: UTF8.self))
            .hasSuffix(sufijo)
    }

    static func prefijoPlegadoAPFS(
        _ texto: some StringProtocol,
        _ prefijo: String) -> Bool {
        let cabeza = texto.utf8.prefix(4 * prefijo.utf8.count)
        return plegadoAPFS(String(decoding: cabeza,
                                  as: UTF8.self))
            .hasPrefix(prefijo)
    }

    /// Alguno de varios sufijos con un solo
    /// plegado de la cola (r95): esParche y la
    /// disposición plegaban la cola tres o
    /// cuatro veces por nombre —200.000 por
    /// mod— para mirar .ips/.ips32/.pchtxt/
    /// .mncf, cada uno con su llamada ICU.
    /// La cola del sufijo más largo contiene
    /// la de los demás, como en
    /// sufijoPlegadoAPFS.
    static func algunSufijoPlegadoAPFS(
        _ texto: some StringProtocol,
        _ sufijos: [String]) -> Bool {
        // Mayor sin array (r154-08.4): map
        // construía la lista de largos por
        // nombre (hasta 200 000 en la
        // disposición) para quedarse con el
        // máximo de tres o cuatro sufijos.
        var mayor = 0
        for sufijo in sufijos {
            // Sufijo vacío casa siempre, como
            // hasSuffix("") de antes.
            if sufijo.isEmpty { return true }
            if sufijo.utf8.count > mayor {
                mayor = sufijo.utf8.count
            }
        }
        guard mayor > 0 else { return false }
        let cola = texto.utf8.suffix(4 * mayor)
        let plegada = plegadoAPFS(
            String(decoding: cola, as: UTF8.self))
        return sufijos.contains {
            plegada.hasSuffix($0)
        }
    }

    /// Contiene ASCII sin distinguir caja, por
    /// bytes (r94): el prefiltro de codigoEnRomfs
    /// hacía dos range(caseInsensitive) ICU por
    /// nombre —200.000 por mod— para buscar
    /// «kyline» y «.nro». La aguja es ASCII y sus
    /// variantes plegadas (ſkyline, sKyline) siguen
    /// conteniendo «yline» en crudo.
    // Agujas del prefiltro, una vez
    // (r154-08.3): contieneASCII asignaba
    // la aguja bajada y la ventana en cada
    // nombre (200 000 por mod, dos agujas)
    // y removeFirst desplazaba la ventana
    // en cada byte, con la comparación
    // entera ventana==aguja también por
    // byte. KMP sobre la aguja estática:
    // sin asignar y una pasada. Los pi de
    // «yline» y «.nro» son cero (ningún
    // prefijo se repite como sufijo).
    private static let agujaYline: [UInt8] =
        Array("yline".utf8)
    private static let agujaNro: [UInt8] =
        Array(".nro".utf8)

    static func contieneYline(_ texto: String) -> Bool {
        contieneASCII(texto, aguja: agujaYline)
    }

    static func contieneNro(_ texto: String) -> Bool {
        contieneASCII(texto, aguja: agujaNro)
    }

    /// Las dos agujas en una pasada
    /// (r158-08.5): codigoEnRomfs
    /// escaneaba cada nombre entero dos
    /// veces (yline y .nro, hasta
    /// 200 000 nombres de 1 KiB). Los pi
    /// de las dos son cero, como en
    /// contieneASCII, y el veredicto es
    /// el mismo: las dos presentes.
    static func contieneYlineYNro(
        _ texto: String) -> Bool {
        var casadosY = 0
        var casadosN = 0
        var hayY = false
        var hayN = false
        for byte in texto.utf8 {
            let bajo = byte >= 65 && byte <= 90
                ? byte + 32 : byte
            if !hayY {
                while casadosY > 0,
                      bajo != agujaYline[casadosY] {
                    casadosY = 0
                }
                if bajo == agujaYline[casadosY] {
                    casadosY += 1
                    if casadosY == agujaYline.count {
                        hayY = true
                    }
                }
            }
            if !hayN {
                while casadosN > 0,
                      bajo != agujaNro[casadosN] {
                    casadosN = 0
                }
                if bajo == agujaNro[casadosN] {
                    casadosN += 1
                    if casadosN == agujaNro.count {
                        hayN = true
                    }
                }
            }
            if hayY, hayN { return true }
        }
        return false
    }

    private static func contieneASCII(
        _ texto: String, aguja: [UInt8]) -> Bool {
        // Sin copiar el nombre a [UInt8] (r95):
        // eran hasta 200.000 copias de 1 KiB por
        // mod para buscar «yline» y «.nro».
        // La aguja ya va en minúsculas; el
        // texto se baja byte a byte, como la
        // ventana de antes: mismo veredicto,
        // también con solapes (pi cero basta
        // para estas dos agujas: al fallar, el
        // byte que falla se reintenta como
        // inicio, que es lo que KMP haría con
        // pi cero).
        var casados = 0
        for byte in texto.utf8 {
            let bajo = byte >= 65 && byte <= 90
                ? byte + 32 : byte
            while casados > 0, bajo != aguja[casados] {
                casados = 0
            }
            if bajo == aguja[casados] {
                casados += 1
                if casados == aguja.count {
                    return true
                }
            }
        }
        return false
    }

    /// Hex en minúsculas sin String(format:) por
    /// byte (r94): sha256Hex y los hex de amiibo/
    /// Mii/feed formateaban 32–64 cadenas por
    /// huella, miles de veces en la huella Local,
    /// la firma de carpeta y cada truco.
    private static let digitosHex: [UInt8] = Array(
        "0123456789abcdef".utf8)

    static func hexMinusculas<S: Collection>(
        _ bytes: S) -> String where S.Element == UInt8 {
        // Tabla una vez y salida reservada
        // (r95): la tabla se asignaba por
        // llamada y la salida crecía a dobles.
        var salida: [UInt8] = []
        salida.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            salida.append(digitosHex[Int(byte >> 4)])
            salida.append(digitosHex[Int(byte & 0xF)])
        }
        return String(decoding: salida, as: UTF8.self)
    }

    /// Clave de duplicado APFS: plegado y forma
    /// canónica («caſa»/«casa», «café» compuesta/
    /// descompuesta y «Foo»/«foo» son el mismo
    /// archivo). Sustituye al `lowercased()` +
    /// precompuesto que las claves de duplicado de
    /// datos usaban sin el trío (r55).
    static func claveAPFS(_ texto: String) -> String {
        // ASCII sin ICU (r145-08.11): plegado y
        // forma canónica de un ASCII son bajar
        // A-Z; la precomposición también se
        // pagaba por componente envoltorio.
        var hayMayuscula = false
        var hayNoASCII = false
        for byte in texto.utf8 {
            if byte >= 128 { hayNoASCII = true }
            if (65...90).contains(byte) {
                hayMayuscula = true
            }
            // Parada (r177-08.8): con las dos
            // banderas el resto del nombre (hasta
            // 200 000 por mod) se escaneaba igual.
            if hayMayuscula, hayNoASCII { break }
        }
        if !hayNoASCII
            || esIdentidadPlegadoAPFS(texto) {
            return hayMayuscula
                ? minusculasASCII(texto) : texto
        }
        return plegadoAPFSCacheado(texto,
                                   clave: true)
    }

    /// Clave APFS de un id/nombre guardado que puede
    /// ser de megas (r91): plegarlo entero y retenerlo
    /// en el conjunto de vivos/registrados en cada
    /// sincronización/render, aunque ningún
    /// componente de disco pasa de 255 bytes y el
    /// absurdo nunca casa con uno. Se resume por
    /// huella de sus bytes, como la clave presente
    /// de la migración (r89): dos absurdos iguales
    /// siguen contando como el mismo; dos que solo
    /// difieran en caja/forma ya no comparten
    /// carpeta posible, porque ninguno cabe en disco.
    static func claveAPFSResumida(_ texto: String) -> String {
        if texto.utf8.prefix(1025).count <= 1024 {
            // r245 (06-5): la corta va prefijada; sin
            // prefijo, un nombre literal
            // «sha256:<64 hex>» producía la misma
            // clave que el nombre largo cuya huella
            // es esa y uno bloqueaba al otro como
            // duplicado (sospecha r241-06-6). Con
            // «c:» en toda corta y «sha256:» solo en
            // la resumida, las dos formas no casan
            // nunca entre sí. Quien consulta un
            // conjunto de estas claves tiene que
            // pasar por esta función, no por
            // claveAPFS a secas.
            return "c:" + claveAPFS(texto)
        }
        // Huella sin copiar a Data, como
        // sha256HexLineas: mismos bytes.
        var hash = SHA256()
        if texto.utf8.withContiguousStorageIfAvailable({
            hash.update(bufferPointer:
                UnsafeRawBufferPointer($0))
        }) == nil {
            hash.update(data: Data(texto.utf8))
        }
        return "sha256:" + hexMinusculas(hash.finalize())
    }

    /// Forma ASCII exacta por bytes, sin regex (r92):
    /// analizarLista compilaba hasta nueve regex por
    /// fila —20.000 filas en la lista de 1 MiB— y el
    /// TXT Local, una por campo y sala en cada aviso
    /// de Bonjour. Las clases de esas regex son ASCII
    /// ([0-9A-Fa-f] y afines): por bytes es el mismo
    /// veredicto, también con ligaduras o ancho
    /// completo, que no son bytes de la clase.
    static func esHexASCII(_ texto: some StringProtocol,
                           minimo: Int, maximo: Int,
                           soloMayusculas: Bool = false,
                           soloMinusculas: Bool = false)
        -> Bool {
        // Tope por prefijo (r175-08.4): utf8.count
        // recorría entero un campo de megas de la
        // lista/receta (20 000 filas) para
        // rechazarlo por largo; igual en los
        // demás ayudantes ASCII de aquí.
        // r205-08.4: maximo+1 desbordaba
        // con Int.max y prefix(-) cerraba
        // con maximo < -1.
        let n = maximo < 0 ? Int.max
            : maximo == Int.max ? texto.utf8.count
            : texto.utf8.prefix(maximo + 1).count
        guard n >= minimo, n <= maximo else { return false }
        return texto.utf8.allSatisfy { b in
            (48...57).contains(b)
                || (!soloMinusculas && (65...70).contains(b))
                || (!soloMayusculas && (97...102).contains(b))
        }
    }

    static func esDigitosASCII(_ texto: some StringProtocol,
                               minimo: Int, maximo: Int)
        -> Bool {
        // r205-08.4: maximo+1 desbordaba
        // con Int.max y prefix(-) cerraba
        // con maximo < -1.
        let n = maximo < 0 ? Int.max
            : maximo == Int.max ? texto.utf8.count
            : texto.utf8.prefix(maximo + 1).count
        guard n >= minimo, n <= maximo else { return false }
        return texto.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// «[a-z]{1,16}» / «[a-z0-9-]{1,32}» de la lista.
    static func esClaveLista(
        _ texto: some StringProtocol,
        maximo: Int,
        conDigitosGuion: Bool) -> Bool {
        // r205-08.4: maximo+1 desbordaba
        // con Int.max y prefix(-) cerraba
        // con maximo < -1.
        let n = maximo < 0 ? Int.max
            : maximo == Int.max ? texto.utf8.count
            : texto.utf8.prefix(maximo + 1).count
        guard n >= 1, n <= maximo else { return false }
        return texto.utf8.allSatisfy { b in
            (97...122).contains(b)
                || (conDigitosGuion
                    && ((48...57).contains(b) || b == 45))
        }
    }

    /// Versión de kit «x.y.z» exacta (0|[1-9][0-9]{0,2}
    /// por trozo) y sus números, sin regex por
    /// comparación (r92): compararVersionesKit la
    /// compilaba dos veces por pareja al buscar el
    /// kit más nuevo entre miles.
    static func numerosVersionKit(_ texto: some StringProtocol)
        -> [Int]? {
        // Por bytes (r155-08.7): split
        // asignaba los tres trozos y cada
        // uno se recontaba y se convertía
        // con Int, por fila kit y por
        // comparación. Mismo formato:
        // tres trozos de 1-3 dígitos sin
        // cero a la izquierda salvo el 0.
        guard texto.utf8.prefix(12).count <= 11
        else { return nil }
        var salida: [Int] = []
        salida.reserveCapacity(3)
        var valor = 0
        var digitos = 0
        var primeroCero = false
        for byte in texto.utf8 {
            if byte == 46 {  // .
                guard digitos >= 1,
                      digitos == 1 || !primeroCero
                else { return nil }
                salida.append(valor)
                valor = 0
                digitos = 0
                primeroCero = false
            } else {
                guard byte >= 48, byte <= 57,
                      digitos < 3 else { return nil }
                if digitos == 0 { primeroCero = byte == 48 }
                valor = valor * 10 + Int(byte - 48)
                digitos += 1
            }
        }
        guard digitos >= 1, digitos == 1 || !primeroCero
        else { return nil }
        salida.append(valor)
        guard salida.count == 3 else { return nil }
        return salida
    }

    /// Fecha «yyyy-MM-dd» de la fila kit, por bytes.
    static func esFechaLista(_ texto: some StringProtocol) -> Bool {
        // Sin array de bytes ni de días
        // (r155-08.7): Array(utf8),
        // enumerated/allSatisfy, tres
        // reduce sobre rebanadas y el
        // literal de 12 días, por fila kit.
        guard texto.utf8.prefix(11).count == 10
        else { return false }
        var ano = 0
        var mes = 0
        var dia = 0
        var indice = 0
        for byte in texto.utf8 {
            if indice == 4 || indice == 7 {
                guard byte == 45 else { return false }
            } else {
                guard byte >= 48, byte <= 57
                else { return false }
                let digito = Int(byte - 48)
                if indice < 4 {
                    ano = ano * 10 + digito
                } else if indice < 7 {
                    mes = mes * 10 + digito
                } else {
                    dia = dia * 10 + digito
                }
            }
            indice += 1
        }
        // Fecha de calendario (r124-08.15): la forma
        // sola aceptaba 2026-02-30 y 2026-99-99.
        guard ano >= 1, mes >= 1, mes <= 12
        else { return false }
        let bisiesto = ano % 4 == 0
            && (ano % 100 != 0 || ano % 400 == 0)
        let diasMes: Int
        switch mes {
        case 2: diasMes = bisiesto ? 29 : 28
        case 4, 6, 9, 11: diasMes = 30
        default: diasMes = 31
        }
        return dia >= 1 && dia <= diasMes
    }

    /// Fecha de la lista enseñada en español
    /// (r263-08.1): el estado del catálogo
    /// salía con su fecha ISO cruda junto al
    /// resto de fechas es_ES de la UI. Sin
    /// pasar por Date/zona: es un día de
    /// calendario ya validado por esFechaLista.
    static func fechaVisibleLista(_ texto: String)
        -> String {
        guard esFechaLista(texto) else { return texto }
        let meses = ["ene", "feb", "mar", "abr",
                     "may", "jun", "jul", "ago",
                     "sept", "oct", "nov", "dic"]
        let partes = texto.split(separator: "-")
        guard partes.count == 3,
              let mes = Int(partes[1]),
              (1...12).contains(mes),
              let dia = Int(partes[2])
        else { return texto }
        return "\(dia) \(meses[mes - 1]) \(partes[0])"
    }

    /// «[1-9][0-9]{0,n-1}» de necesita/tamaño.
    static func esEnteroLista(_ texto: some StringProtocol,
                              maximoDigitos: Int) -> Bool {
        esDigitosASCII(texto, minimo: 1,
                       maximo: maximoDigitos)
            && texto.first != "0"
    }

    /// «[A-Za-z0-9_]{min,max}» por bytes (r93): la
    /// receta compilaba una regex por campo y fila
    /// —20.000 filas— y el catálogo/companion, otra
    /// por fila/activo. Clase ASCII exacta: mismo
    /// veredicto con ligaduras o ancho completo.
    static func esPalabraASCII(_ texto: String,
                               minimo: Int,
                               maximo: Int) -> Bool {
        // r205-08.4: maximo+1 desbordaba
        // con Int.max y prefix(-) cerraba
        // con maximo < -1.
        let n = maximo < 0 ? Int.max
            : maximo == Int.max ? texto.utf8.count
            : texto.utf8.prefix(maximo + 1).count
        guard n >= minimo, n <= maximo else { return false }
        return texto.utf8.allSatisfy { b in
            (48...57).contains(b) || (65...90).contains(b)
                || (97...122).contains(b) || b == 95
        }
    }

    /// «[0-9A-Za-z.\\-]{1,32}» (versión companion).
    static func esVersionCompanion(_ texto: String)
        -> Bool {
        let n = texto.utf8.prefix(33).count
        guard n >= 1, n <= 32 else { return false }
        return texto.utf8.allSatisfy { b in
            (48...57).contains(b) || (65...90).contains(b)
                || (97...122).contains(b) || b == 46
                || b == 45
        }
    }

    /// «-?[0-9]{1,4}(\\.[0-9]+)?» de textpane, y con
    /// `conSigno` en false, «[0-9]{1,3}(\\.[0-9]+)?».
    static func esDecimalReceta(_ texto: String,
                                conSigno: Bool) -> Bool {
        var resto = texto.utf8[...]
        if conSigno, resto.first == 45 {
            resto = resto.dropFirst()
        }
        var enteros = 0
        while let b = resto.first,
              (48...57).contains(b) {
            enteros += 1
            // Salida temprana (r149-08.6): pasado
            // el máximo de enteros el veredicto
            // ya es false y el resto del campo
            // (potencialmente enorme) no lo cambia.
            if enteros > (conSigno ? 4 : 3) {
                return false
            }
            resto = resto.dropFirst()
        }
        guard enteros >= 1,
              enteros <= (conSigno ? 4 : 3)
        else { return false }
        if resto.isEmpty { return true }
        guard resto.first == 46 else { return false }
        resto = resto.dropFirst()
        return !resto.isEmpty
            && resto.allSatisfy { (48...57).contains($0) }
    }

    /// Recorte Java vacío sin copiar (r92): emitir,
    /// sincronizarTrucos y Companion filtraban las
    /// líneas del entorno extra con
    /// recortarJava($0).isEmpty, que copia entera una
    /// línea de megas con un espacio al extremo en
    /// cada sincronización. Vacío tras el recorte es
    /// «ningún escalar > U+0020», y el contains corta
    /// en el primero útil.
    static func recorteJavaVacio(
        _ texto: some StringProtocol) -> Bool {
        !texto.unicodeScalars.contains { $0.value > 0x20 }
    }

    /// Texto como el `new String(bytes, UTF_8)` del
    /// original: lo malformado sale U+FFFD, no tumba el
    /// archivo entero. Con `String(data:encoding:)`
    /// estricto, una lista firmada o una receta con un
    /// byte Latin-1 en un nombre («Pok\xE9mon» de
    /// Windows) se rechazaba entera aquí y el original
    /// la leía con el reemplazo. Solo donde el original
    /// decodifica así: manifiesto de partida y
    /// pack.tsv van con `readAllLines` (estricto allí
    /// también) y los nombres de zip se quedan
    /// estrictos a propósito.
    static func textoJavaUTF8(_ datos: Data) -> String {
        String(decoding: datos, as: UTF8.self)
    }

    /// Entero como `Integer.parseInt`/`Long.parseLong`
    /// (base 10) del original: signo ASCII opcional y
    /// dígitos decimales Unicode del BMP (categoría Nd,
    /// el `Character.digit` de Java), no solo ASCII.
    /// Con `Int64(texto)`/regex `[0-9]`, un serial del
    /// feed o un `layout` de manifiesto firmado/guardado
    /// con dígitos arábigos valía allí y aquí el feed
    /// se rechazaba o la copia salía dañada (residual
    /// r52). Superíndices y numerales romanos no son Nd
    /// y Java tampoco los acepta; un dígito fuera del
    /// BMP tampoco, porque parseInt lee unidades char
    /// y las mitades surrogate no son dígitos. Ceros a
    /// la izquierda sin límite y desbordamiento exacto
    /// según 32 o 64 bits, incluido el mínimo.
    static func enteroJava<S: StringProtocol>(
        _ texto: S, bits: Int) -> Int64? {
        var negativo = false
        var primero = true
        var digitos = 0
        var magnitud: UInt64 = 0
        for escalar in texto.unicodeScalars {
            if primero {
                primero = false
                if escalar.value == 0x2B { continue }
                if escalar.value == 0x2D {
                    negativo = true
                    continue
                }
            }
            // Vía rápida ASCII (r149-08.6): las
            // propiedades Unicode se consultaban
            // por dígito, y un campo de megas de
            // ceros a la izquierda (sin desbordar)
            // se escaneaba entero con ellas. Fuera
            // de ASCII, Nd y numericValue como
            // antes.
            let valor: Double
            if (48...57).contains(escalar.value) {
                valor = Double(escalar.value - 48)
            } else {
                guard escalar.value <= 0xFFFF,
                      escalar.properties.generalCategory
                          == .decimalNumber,
                      let numerico = escalar.properties
                          .numericValue,
                      numerico >= 0, numerico <= 9,
                      numerico == numerico.rounded()
                else { return nil }
                valor = numerico
            }
            digitos += 1
            // Desbordado, el veredicto ya es nil (r91):
            // se seguía recorriendo el campo entero
            // —un serial/tamaño de megas en el feed
            // firmado, un layout de manifiesto— con
            // properties por escalar, aunque ningún
            // dígito más puede des-desbordarlo y un
            // no-dígito después también da nil.
            let digito = UInt64(valor)
            let limite: UInt64 = bits == 32
                ? (negativo ? 2_147_483_648
                            : 2_147_483_647)
                : (negativo
                    ? 9_223_372_036_854_775_808
                    : 9_223_372_036_854_775_807)
            if magnitud > (limite - digito) / 10 {
                return nil
            }
            magnitud = magnitud * 10 + digito
        }
        guard digitos > 0 else { return nil }
        if negativo {
            if magnitud == 9_223_372_036_854_775_808 {
                return Int64.min
            }
            return -Int64(magnitud)
        }
        return Int64(magnitud)
    }

    // MARK: Permiso del jugador

    /// Descargas de mod kits: apagadas hasta el sí del jugador
    /// (Kits.allowed del original; un archivo `allowed` allí, una
    /// preferencia aquí).
    static var permitido: Bool {
        // Booleano de verdad, como en FeedKits (r83):
        // bool(forKey:) convierte «true»/1 en sí.
        get {
            // Tipo por byte (r151-08.4), como
            // el resto de lecturas JSON.
            return KitsPnk.esBoolJSON(
                UserDefaults.standard
                    .object(forKey: "modkits.allowed"),
                true)
        }
        set { UserDefaults.standard.set(newValue, forKey: "modkits.allowed") }
    }

    // MARK: La lista firmada (modkits.tsv)

    struct Kit: Identifiable, Equatable {
        let titleID: String
        let port: String
        let version: String
        let fecha: String
        let necesita: Int
        let archivo: String
        let tamano: Int
        let sha256: String
        var id: String { "\(titleID)/\(port)/\(version)" }
        var corre: Bool { necesita <= ModKits.nivelReceta }
    }

    struct ModConKit: Equatable {
        let titleID: String
        let port: String
        let nombre: String
        var coincide: [String] = []
    }

    /// Clave de duplicados de kit como
    /// tupla de trozos (r181-08.6): era la
    /// cadena interpolada «title/port/
    /// version» por fila (5 000). Los
    /// trozos referencian la lista sin
    /// copiarla; misma detección.
    private struct ClaveKitLista: Hashable {
        let titleID: Substring
        let port: Substring
        let version: Substring
    }

    /// ¿El archivo de la fila es el esperado
    /// «modkit-<title>-<port>-<sha12>.zip»,
    /// comparado por tramos sin interpolar
    /// la cadena esperada por fila
    /// (r181-08.6)? Title, port y sha ya
    /// vienen validados en ASCII, así que
    /// el cotejo por bytes da el mismo
    /// veredicto que la igualdad de cadenas.
    private static func archivoModKitCasa(
        _ archivo: Substring, titleID: Substring,
        port: Substring, sha256: Substring) -> Bool {
        var i = archivo.utf8.startIndex
        let fin = archivo.utf8.endIndex
        func consume(_ trozo: Substring) -> Bool {
            for byte in trozo.utf8 {
                guard i < fin, archivo.utf8[i] == byte
                else { return false }
                i = archivo.utf8.index(after: i)
            }
            return true
        }
        return consume("modkit-")
            && consume(titleID) && consume("-")
            && consume(port) && consume("-")
            && consume(sha256.prefix(12))
            && consume(".zip") && i == fin
    }

    struct Nota: Equatable {
        let titleID: String
        let port: String
        let version: String
        let tipo: String
        let texto: String
    }

    struct Libro {
        var kits: [Kit] = []
        var mods: [ModConKit] = []
        var notas: [Nota] = []
        var entradas: [[String]] = []   // filas del catálogo, tal cual
    }

    /// Análisis estricto como `ModKits.parse`: una fila mal formada
    /// anula la lista entera; una clase que esta app no conoce se
    /// salta (una lista sirve a toda la línea).
    static func analizarLista(_ texto: String) -> Libro? {
        let cabecera = "# mod kits\tformat 1"
        // CRLF/CR también: split(separator: "\n") no
        // corta en CRLF (es un solo Character en Swift)
        // y una lista firmada servida con saltos de
        // Windows se rechazaba entera por su cabecera.
        // Trozo sin copiar (r95): el resto de
        // la lista (1 MiB) se copiaba a String
        // y cada línea otra vez al partirla.
        let resto: Substring
        // r233 (05-1): la cabecera sola, sin salto
        // final, es la lista vacía como con «\n»
        // (la última fila tampoco lo exige); se
        // rechazaba entera.
        if texto == cabecera {
            resto = texto[text.endIndex...]
        } else if texto.hasPrefix(cabecera + "\r\n") {
            resto = texto.dropFirst(cabecera.count + 2)
        } else if texto.hasPrefix(cabecera + "\n")
                    || texto.hasPrefix(cabecera + "\r") {
            resto = texto.dropFirst(cabecera.count + 1)
        } else { return nil }
        var libro = Libro()
        var clavesKit: Set<ClaveKitLista> = []
        var filas = 0
        // Por índices (r204-08.1): el for
        // copiaba cada trozo de línea
        // (hasta 20 000 filas) para
        // juzgarla; se lee en el sitio.
        // Mismas filas y mismo libro.
        let lineasLista = trozosFisicos(resto)
        for indiceLinea in lineasLista.indices {
            if lineasLista[indiceLinea].isEmpty {
                continue
            }
            // Topes de filas/campos: 1 MiB de filas mínimas
            // (o una fila con cien mil campos) se guardaban
            // enteros en el libro y se recorrían en cada
            // pantalla de mods.
            filas += 1
            guard filas <= 20_000 else { return nil }
            // Clase desconocida se salta antes de
            // partir (r150-08.2): partir y copiar
            // los campos de una fila futura de
            // casi 1 MiB para saltarla entera era
            // el coste que r132-08.11 evitaba en
            // veredicto pero no en trabajo. El
            // primer campo en trozo dice lo mismo.
            // Clase desconocida se salta antes de
            // juzgar sus campos (r132-08.11): el
            // comentario de analizarLista lo promete
            // («una lista sirve a toda la línea»),
            // pero la guarda de abajo exigía antes
            // title ID hex16, puerto y 4-32 campos,
            // así que una fila de una clase futura
            // con otra forma anulaba la lista
            // firmada entera. Una clase sin forma
            // [a-z]{1,16} sigue anulando: no es una
            // clase, es una fila rota.
            let primeraClase = lineasLista[indiceLinea][
                ..<(lineasLista[indiceLinea]
                    .firstIndex(of: "\t")
                    ?? lineasLista[indiceLinea]
                        .endIndex)]
            // Sin array literal ni copia de la
            // clase por fila (r153-08.8): hasta
            // 20 000 filas por análisis de lista.
            if esClaveLista(primeraClase, maximo: 16,
                            conDigitosGuion: false),
               primeraClase != "kit",
               primeraClase != "note",
               primeraClase != "mod",
               primeraClase != "match",
               primeraClase != "entry" {
                continue
            }
            // maxSplits como en el manifiesto (r66): con
            // más de 32 campos c.count da 33 y la lista
            // se rechaza igual, sin materializarlos.
            // Trozos sin copiar (r161-08.4):
            // map(String.init) copiaba todos
            // los campos de cada fila (20 000),
            // también los que solo se validan
            // o se descartan; solo se copia lo
            // que el libro retiene.
            let c = lineasLista[indiceLinea]
                .split(separator: "\t", maxSplits: 32,
                                omittingEmptySubsequences: false)
            // Sin tope por campo: la lista entera ya viene
            // acotada a 1 MiB y el original no lo pone; una
            // nota o una URL de catálogo de más de 512
            // caracteres tumbaba la lista firmada entera y
            // los kits dejaban de actualizarse para siempre.
            // Lo que se enseña se corta al pintar el catálogo.
            // Por bytes (r92), no nueve regex por fila.
            guard c.count >= 4, c.count <= 32,
                  esClaveLista(c[0], maximo: 16,
                               conDigitosGuion: false),
                  esHexASCII(c[1], minimo: 16, maximo: 16,
                             soloMayusculas: true),
                  esClaveLista(c[2], maximo: 32,
                               conDigitosGuion: true),
                  !c[3].isEmpty
            else { return nil }
            if c[0] == "mod", c.count == 4 {
                guard libro.mods.count < 5000 else { return nil }
                // El nombre se enseña y se guarda en la fila
                // del mod: cortado como el del catálogo.
                // Sin copiar el campo entero
                // (r181-08.4): String(c[3]) copiaba
                // casi 1 MiB de una fila para
                // acotarlo a 128. Con los primeros
                // 256 bytes basta para el mismo
                // corte: un grafema que cruza el
                // tope de 128 queda fuera igual
                // recortado a 256, y el corte por
                // escalares solo mira 128 bytes.
                // Nombre de solo espacios
                // (r259-08.2): salía en blanco
                // en los avisos del kit; cae al
                // puerto, como el feed cae al
                // title ID sin nombre.
                let nombreMod = textoSeguroAcotado(
                    String(decoding: c[3].utf8
                        .prefix(256),
                           as: UTF8.self),
                    maximo: 128)
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                libro.mods.append(ModConKit(
                    titleID: String(c[1]),
                    port: String(c[2]),
                    // r266 (05-1): solo U+2800/U+FFFC
                    // tambien es en blanco (r265
                    // 05-3); el recorte de blancos
                    // no lo vacia y la fila salia
                    // en blanco en vez del puerto.
                    nombre: enBlancoVisible(nombreMod)
                        ? String(c[2]) : nombreMod))
                continue
            }
            if c[0] == "match", c.count == 4 {
                // En sitio (r155-08.5): copiar
                // el último mod y añadir a su
                // coincide copiaba el array por
                // CoW en cada fila match (hasta
                // 128 por mod, cuadrático).
                // Barra y «..» por bytes
                // (r198-08.6): hasPrefix y
                // contains buscaban por
                // grafemas en cada fila match
                // (hasta 128 por mod); el byte
                // 47 solo es «/» y el 46, «.».
                var hayDoblePunto = false
                var previoPunto = false
                for byte in c[3].utf8 {
                    if byte == 46, previoPunto {
                        hayDoblePunto = true
                        break
                    }
                    previoPunto = byte == 46
                }
                // Sin copiar el último mod
                // (r204-08.2): last copiaba el
                // ModConKit entero (con su
                // coincide de hasta 128 filas)
                // por fila match para leer
                // titleID/port/cuenta; se lee
                // en el sitio. Mismo juicio.
                guard !libro.mods.isEmpty,
                      libro.mods[libro.mods.count - 1]
                        .titleID == c[1],
                      libro.mods[libro.mods.count - 1]
                        .port == c[2],
                      c[3].utf8.first != 47, !hayDoblePunto
                else { return nil }
                guard libro.mods[libro.mods.count - 1]
                        .coincide.count < 128 else {
                    return nil
                }
                libro.mods[libro.mods.count - 1]
                    .coincide.append(String(c[3]))
                continue
            }
            if c[0] == "entry" {
                if c.count >= 5 {
                    guard libro.entradas.count < 5000 else {
                        return nil
                    }
                    // Por índices con reserva
                    // (r204-08.3): map copiaba
                    // cada campo a través del
                    // cierre y el array crecía
                    // realojando, por entrada
                    // (hasta 5 000 × 32 campos).
                    // Mismos campos y orden.
                    var campos: [String] = []
                    campos.reserveCapacity(c.count)
                    for indiceCampo in c.indices {
                        campos.append(
                            String(c[indiceCampo]))
                    }
                    libro.entradas.append(campos)
                }
                continue
            }
            guard c[0] == "kit" || c[0] == "note"
                    || c[0] == "mod" || c[0] == "match"
            else { continue }
            guard numerosVersionKit(c[3]) != nil
            else { return nil }
            if c[0] == "kit", c.count == 9 {
                guard esFechaLista(c[4]),
                      // Formas del original ([1-9]\d? y
                      // [1-9]\d{0,6}): Int aceptaba «+5»,
                      // «005» y un necesita de tres
                      // cifras que su parse anula entero.
                      esEnteroLista(c[5], maximoDigitos: 2),
                      let necesita = Int(c[5]),
                      esHexASCII(c[8], minimo: 64, maximo: 64,
                                 soloMinusculas: true),
                      esEnteroLista(c[7], maximoDigitos: 7),
                      let tamano = Int(c[7]),
                      tamano <= maxKit,
                      archivoModKitCasa(
                          c[6], titleID: c[1],
                          port: c[2], sha256: c[8]),
                      clavesKit.insert(ClaveKitLista(
                          titleID: c[1], port: c[2],
                          version: c[3])).inserted
                else { return nil }
                guard libro.kits.count < 5000 else { return nil }
                libro.kits.append(Kit(
                    titleID: String(c[1]),
                    port: String(c[2]),
                    version: String(c[3]),
                    fecha: String(c[4]),
                    necesita: necesita,
                    archivo: String(c[6]),
                    tamano: tamano,
                    sha256: String(c[8])))
            } else if c[0] == "note", c.count >= 6,
                      // Recortado una vez (r150-08.2):
                      // la guarda y la nota recortaban
                      // el texto (casi 1 MiB) dos veces.
                      let textoNota = String(
                          recortarJavaTrozo(c[5])),
                      !textoNota.isEmpty,
                      // KitNotes.note: tipo [a-z]{1,16} y
                      // texto no vacío ya recortado; una
                      // nota imposible anula la lista en
                      // el original y aquí entraba tal cual.
                      esClaveLista(c[4], maximo: 16,
                                   conDigitosGuion: false),
                      // trim() de Java, como KitNotes.note:
                      // solo NBSP vale allí y anulaba la
                      // lista aquí; solo U+0001 al revés.
                      true {
                guard libro.notas.count < 5000 else { return nil }
                libro.notas.append(Nota(
                    titleID: String(c[1]),
                    port: String(c[2]),
                    version: String(c[3]),
                    tipo: String(c[4]),
                    texto: textoNota))
            } else {
                return nil
            }
        }
        return libro
    }

    /// ¿La clave de las releases firmó estos bytes? ECDSA P-256
    /// sobre SHA-256, firma DER (Kits.signed del original).
    static func firmado(_ datos: Data, firma: Data) -> Bool {
        guard let clave = clavePublica,
              let firmaECDSA = try? P256.Signing.ECDSASignature(
                  derRepresentation: firma)
        else { return false }
        return clave.isValidSignature(firmaECDSA, for: datos)
    }

    /// modkits como archivo (r116-08.13), gemelo
    /// de kits/kits-feed de r115-08.13: carpeta()
    /// la devolvía igual y actualizar moría tras
    /// bajar la lista con «no se pudo guardar»,
    /// sin decir qué quitar; guardar un kit, con
    /// el Cocoa crudo. Mensaje con el nombre, o
    /// nil si no hay archivo.
    // Carpeta una vez (r153-08.5):
    // carpeta()/mensajeCarpetaComoArchivo()/
    // espacioLibreModKits() pagaban fm.urls
    // en cada llamada, y libroGuardado (que
    // modConKit pide por mod registrado,
    // hasta 500 en una selección) pasaba por
    // carpeta() con dos esEnlace, el mensaje
    // con fileExists+resourceValues y un
    // createDirectory aunque ya existiera.
    // La carpeta de la app no cambia en el
    // proceso; el juicio de enlace/archivo
    // se sigue haciendo en cada llamada, con
    // un lstat.
    private static let carpetaModKitsURL: URL? =
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first?
            .appendingPathComponent(
                "modkits", isDirectory: true)

    private static func mensajeCarpetaComoArchivo()
        -> String? {
        guard let carpeta = carpetaModKitsURL
        else { return nil }
        var estado = Darwin.stat()
        guard Darwin.lstat(carpeta.path,
                           &estado) == 0
        else { return nil }
        let tipo = estado.st_mode & S_IFMT
        guard tipo != S_IFLNK, tipo != S_IFDIR
        else { return nil }
        return "Hay un archivo donde va la carpeta "
            + "modkits de la app: quítalo y vuelve "
            + "a intentarlo."
    }

    /// Espacio libre donde va modkits
    /// (r117-08.17), gemelo del chequeo del
    /// feed: guardar un kit/lista sin mirarlo
    /// moría al escribir tras bajarlo, y la
    /// escritura atómica duplica un momento.
    private static func espacioLibreModKits()
        -> Int64? {
        guard var candidata = carpetaModKitsURL
        else { return nil }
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

    private static func carpeta() -> URL? {
        guard let carpeta = carpetaModKitsURL
        else { return nil }
        // Como enlace, la lista firmada y los kits se
        // leían/escribían en la carpeta apuntada; y crear
        // antes de mirar hacía nacer el destino de un
        // enlace colgante fuera de su sitio. Un lstat
        // (r153-08.5) dice lo mismo que esEnlace +
        // mensajeCarpetaComoArchivo: enlace o
        // archivo donde va la carpeta, nil;
        // carpeta de verdad, tal cual sin
        // createDirectory de adorno.
        var estado = Darwin.stat()
        if Darwin.lstat(carpeta.path, &estado) == 0 {
            return (estado.st_mode & S_IFMT) == S_IFDIR
                ? carpeta : nil
        }
        try? FileManager.default.createDirectory(
            at: carpeta, withIntermediateDirectories: true)
        // Solo si quedó carpeta de verdad (r217-08.4):
        // crearla fallaba (disco, permiso) y se
        // devolvía la URL ausente igual, así que
        // guardar moría con el Cocoa crudo en vez del
        // «no hay dónde guardar» de los llamadores.
        var estadoCreada = Darwin.stat()
        guard Darwin.lstat(carpeta.path,
                           &estadoCreada) == 0,
              (estadoCreada.st_mode & S_IFMT) == S_IFDIR
        else { return nil }
        return carpeta
    }

    // La lista analizada, cacheada por fecha y tamaño:
    // modConKit la pide por cada mod registrado (500 en
    // una selección) y cada vez se releía y reanalizaba
    // entera (hasta 1 MiB, regex por fila): registrar
    // mods en lote era reanalizar la lista 500 veces.
    private static let cerrojoLibro = NSLock()
    private static var cacheLibro:
        (sello: String, libro: Libro?)?

    /// Presión de memoria (r243, 05-2): las cachés
    /// puras de mods (libro analizado de hasta
    /// 5.000 kits/mods, índice por juego, «está
    /// aquí» y plegados APFS) quedaban residentes
    /// en el aviso de iOS, que solo soltaba el
    /// asignador y las cachés de búsqueda/Ajustes.
    /// Todo se reconstruye del disco al pedirlo;
    /// ningún veredicto cambia.
    static func soltarCachesPresion() {
        cerrojoLibro.lock()
        cacheLibro = nil
        cerrojoLibro.unlock()
        cerrojoModConKit.lock()
        cacheModConKit.removeAll()
        cerrojoModConKit.unlock()
        cerrojoKitAqui.lock()
        cacheKitAqui.removeAll()
        cerrojoKitAqui.unlock()
        cerrojoPlegadoAPFS.lock()
        cachePlegadoAPFS.removeAll()
        cacheClaveAPFS.removeAll()
        cerrojoPlegadoAPFS.unlock()
    }

    /// La lista guardada de la última descarga verificada, sin red.
    static func libroGuardado() -> Libro? {
        libroGuardadoConSello().libro
    }

    private static func libroGuardadoConSello()
        -> (libro: Libro?, sello: String) {
        // Con el mismo tope que la descarga: una lista
        // guardada enorme se cargaba entera en cada pantalla
        // de mods que la consulta.
        guard let carpeta = carpeta() else { return (nil, "") }
        let url = carpeta.appendingPathComponent("modkits.tsv")
        let urlFirma = carpeta
            .appendingPathComponent("modkits.tsv.sig")
        let urlFirmado = carpeta
            .appendingPathComponent("modkits.firmado")
        func selloDe(_ url: URL) -> String {
            // Fecha de creación también (r83): una
            // restauración/copia conserva tamaño y
            // mtime pero estrena archivo, y el sello
            // servía la lista verificada anterior.
            let valores = try? url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey,
                .creationDateKey])
            return "\(valores?.fileSize ?? -1)\u{1}"
                + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                + "\u{1}\((valores?.creationDate?.timeIntervalSince1970) ?? 0)"
        }
        // El sello lleva también la firma: cambiar solo el
        // .sig no dejaba la caché sirviendo la lista vieja.
        // Enlace en el sello (r118-08.18),
        // como el de la firma guardada
        // del feed: plantar un enlace a
        // un archivo con el mismo tamaño
        // y fechas reutilizaba la lista
        // verificada de la caché.
        let sello = selloDe(urlFirmado) + "\u{1}" + selloDe(url)
            + "\u{1}" + selloDe(urlFirma)
            + "\u{1}\((PartidasJuegoView.esEnlace(urlFirmado)))"
            + "\u{1}\((PartidasJuegoView.esEnlace(url)))"
            + "\u{1}\((PartidasJuegoView.esEnlace(urlFirma)))"
        cerrojoLibro.lock()
        if let guardado = cacheLibro, guardado.sello == sello {
            cerrojoLibro.unlock()
            return (guardado.libro, sello)
        }
        cerrojoLibro.unlock()
        // La firma se reverifica al leer, no solo al bajar:
        // la lista guardada se analizaba tal cual, así que
        // un modkits.tsv sustituido (copia restaurada,
        // contenedor tocado) era «lista de confianza» sin
        // firma: su catálogo mandaba «Obtener» a otra
        // página y un kit ajeno entraba por su huella.
        // Sin .sig (lista de antes de guardarlo) tampoco
        // vale: se comprueba otra vez con permiso.
        // Lista y firma van en un solo archivo
        // (modkits.firmado: «PNK1» + largo de la firma +
        // firma + lista) escrito atómicamente: con la
        // pareja de archivos, un corte o un disco lleno
        // entre las dos escrituras dejaba la pareja sin
        // casar y se perdía también la lista anterior,
        // que el aviso decía que se quedaba; sin red no
        // había catálogo ni kits hasta volver a comprobar.
        // La pareja antigua solo se lee si no hay firmado
        // (contenedor de antes); si el firmado no vale,
        // no se resucita la pareja vieja.
        let libro: Libro?
        // Firmado como enlace (roto incluido): no es
        // «no hay firmado». fileExists sigue el enlace
        // y un enlace roto resucitaba la pareja antigua
        // —una lista firmada vieja, rollback— aunque
        // actualizar() la hubiera retirado (r61, gemelo
        // del enlace roto de revocaciones de r60).
        if PartidasJuegoView.esEnlace(urlFirmado) {
            libro = nil
        } else if FileManager.default.fileExists(atPath: urlFirmado.path) {
            libro = urlFirmado
                .datosSiNoPasaDe(maxLista + 4096 + 8)
                .flatMap { paquete -> Libro? in
                    guard paquete.count >= 8,
                          paquete.prefix(4) == Data("PNK1".utf8)
                    else { return nil }
                    let largoFirma = paquete[4...7].reduce(0) {
                        ($0 << 8) | Int($1)
                    }
                    guard largoFirma >= 1, largoFirma <= 4096,
                          paquete.count >= 8 + largoFirma
                    else { return nil }
                    let firma = paquete.subdata(
                        in: 8..<(8 + largoFirma))
                    let datos = paquete.subdata(
                        in: (8 + largoFirma)..<paquete.count)
                    guard datos.count <= maxLista,
                          firmado(datos, firma: firma)
                    else { return nil }
                    return analizarLista(textoJavaUTF8(datos))
                }
        } else if !PartidasJuegoView.esEnlace(url),
           !PartidasJuegoView.esEnlace(urlFirma),
           let datos = url.datosSiNoPasaDe(maxLista),
           let firma = urlFirma.datosSiNoPasaDe(4096),
           firmado(datos, firma: firma) {
            libro = analizarLista(textoJavaUTF8(datos))
        } else {
            libro = nil
        }
        cerrojoLibro.lock()
        cacheLibro = (sello, libro)
        cerrojoLibro.unlock()
        return (libro, sello)
    }

    enum ErrorKits: Error {
        case mensaje(String)
        var texto: String {
            switch self { case .mensaje(let m): return m }
        }
    }

    /// Baja la lista firmada y el kit más nuevo utilizable de cada
    /// puerto que falte. Solo con permiso; la lista en mano se queda
    /// si la nueva no llega, no está firmada, está mal formada o es
    /// anterior (las releases solo añaden).
    // Una actualización a la vez y un kit a la vez: salir
    // y reentrar creaba estado nuevo mientras la tarea
    // anterior seguía, y dos escribían lista/kits a la vez.
    private static let cerrojoActualizar = NSLock()
    private static var actualizando = false
    private static var kitsDescargando: Set<String> = []

    /// ¿Hay una comprobación en curso (de esta pantalla
    /// o de la de otro juego)? Al reentrar, el botón se
    /// pintaba libre con una comprobación corriendo y
    /// tocarlo solo daba el error de «ya hay una».
    static var actualizandoAhora: Bool {
        cerrojoActualizar.lock()
        defer { cerrojoActualizar.unlock() }
        return actualizando
    }

    static func actualizar() async throws -> Libro {
        cerrojoActualizar.lock()
        guard !actualizando else {
            cerrojoActualizar.unlock()
            throw ErrorKits.mensaje(
                "Ya hay una comprobación de kits de mods en curso.")
        }
        actualizando = true
        cerrojoActualizar.unlock()
        defer {
            cerrojoActualizar.lock()
            actualizando = false
            cerrojoActualizar.unlock()
        }
        guard permitido else {
            throw ErrorKits.mensaje(
                "Las descargas de mod kits están apagadas.")
        }
        // modkits como archivo, antes de bajar la
        // lista (r116-08.13).
        if let mensaje = mensajeCarpetaComoArchivo() {
            throw ErrorKits.mensaje(mensaje)
        }
        // modkits.firmado como carpeta/enlace
        // (r117-08.18): la lista guardada se
        // leía muda como ausente y guardar la
        // nueva moría con «no se pudo guardar»
        // tras bajarla, sin decir qué quitar.
        if let carpeta = carpetaModKitsURL {
            let firmado = carpeta
                .appendingPathComponent(
                    "modkits.firmado")
            let esCarpeta = (try? firmado
                .resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey]))
                .map({ $0.isDirectory == true
                    && $0.isSymbolicLink != true })
                == true
            if esCarpeta
                || PartidasJuegoView.esEnlace(firmado) {
                throw ErrorKits.mensaje(
                    "Hay "
                    + (esCarpeta ? "una carpeta"
                       : "un enlace simbólico")
                    + " donde va la lista de mod "
                    + "kits (modkits.firmado): "
                    + "quítalo y vuelve a comprobar.")
            }
        }
        // Sin exigir el máximo antes de
        // bajarla (r119-08.16), gemelo de
        // r118-08.16 en el feed: una
        // lista de KiB se bloqueaba
        // pidiendo el doble del máximo;
        // el espacio real se juzga con
        // el paquete ya bajado, antes
        // de guardar, abajo.
        let (datos, firma) = try await bajarFirmado(
            "modkits.tsv", maximo: maxLista)
        guard let nuevo = analizarLista(
                  textoJavaUTF8(datos)) else {
            throw ErrorKits.mensaje(
                "La lista de mod kits de las releases no es una lista: "
                + "se queda la que había.")
        }
        if let guardado = libroGuardado(),
           !cubre(nuevo, guardado) {
            throw ErrorKits.mensaje(
                "La lista de las releases es anterior a la que ya hay: "
                + "se queda la que había.")
        }
        guard permitido else {
            throw ErrorKits.mensaje(
                "Las descargas de mod kits se apagaron mientras "
                + "comprobaba: se queda la lista que había.")
        }
        guard let carpeta = carpeta() else {
            throw ErrorKits.mensaje("No hay dónde guardar la lista.")
        }
        do {
            // Lista y firma en un solo archivo atómico: un
            // corte o un disco lleno al guardar deja la
            // lista anterior entera, como dice el aviso de
            // abajo; con la pareja de archivos se perdía
            // también la anterior y sin red no había
            // catálogo hasta volver a comprobar.
            var paquete = Data("PNK1".utf8)
            paquete.append(contentsOf: [
                UInt8((firma.count >> 24) & 0xFF),
                UInt8((firma.count >> 16) & 0xFF),
                UInt8((firma.count >> 8) & 0xFF),
                UInt8(firma.count & 0xFF)])
            paquete.append(firma)
            paquete.append(datos)
            // r267 (05-3): comprobar otra vez con la
            // misma lista reescribia el firmado identico
            // y exigia espacio para su temporal aunque
            // ya estaba guardada tal cual, como el kit
            // ya aqui de r257. Identico en disco no se
            // rehace; la pareja antigua se retira igual.
            let destinoFirmado = carpeta
                .appendingPathComponent("modkits.firmado")
            let yaGuardado = !PartidasJuegoView
                    .esEnlace(destinoFirmado)
                && destinoFirmado
                    .datosSiNoPasaDe(paquete.count)
                    == paquete
            // Espacio con el tamaño real
            // (r119-08.16): solo el
            // temporal atómico, el
            // paquete viejo ya ocupa su
            // sitio (r119-08.14).
            if !yaGuardado,
               let libre = espacioLibreModKits(),
               libre < Int64(paquete.count) {
                throw ErrorKits.mensaje(
                    "No hay espacio para guardar la "
                    + "lista de mod kits: "
                    + textoEspacioInsuficiente(
                        libre: libre,
                        necesario: Int64(paquete.count))
                    + ". "
                    + "Libera espacio y vuelve a "
                    + "intentarlo.")
            }
            if !yaGuardado {
                try paquete.write(
                    to: destinoFirmado, options: .atomic)
            }
            // La pareja antigua ya no manda: fuera, para
            // que un firmado borrado no resucite una lista
            // vieja. Si no se puede borrar, al leer manda
            // el firmado igual. Solo archivos regulares o
            // enlaces: una carpeta con ese nombre se
            // borraba recursiva entera.
            for nombre in ["modkits.tsv", "modkits.tsv.sig"] {
                let viejo = carpeta.appendingPathComponent(nombre)
                let valores = try? viejo.resourceValues(
                    forKeys: [.isRegularFileKey,
                              .isSymbolicLinkKey])
                if valores?.isRegularFile == true
                    || valores?.isSymbolicLink == true {
                    try? FileManager.default.removeItem(at: viejo)
                }
            }
        } catch let error as ErrorKits {
            // El motivo concreto (r217-08.3): el de
            // espacio de arriba salía tapado por el
            // genérico y no se sabía qué liberar.
            throw error
        } catch {
            throw ErrorKits.mensaje(
                "La lista se comprobó pero no se pudo guardar: "
                + "se queda la que había.")
        }
        // Kits guardados que la lista nueva ya no nombra:
        // cada versión baja a su <sha>.zip y la anterior
        // se quedaba en Application Support y en la copia
        // para siempre, aunque ningún camino la lee (solo
        // se lee el kit que nombra la lista). La lista
        // nueva cubre la guardada (cubre, arriba), así
        // que lo no nombrado no es un kit en uso ni el
        // traído de otro dispositivo, que también tiene
        // que estar en la lista para entrar.
        // Directo (r156-08.7): map asignaba
        // el array de huellas antes del
        // conjunto, por comprobación.
        var huellasVivas: Set<String> = []
        huellasVivas.reserveCapacity(nuevo.kits.count)
        // Por índices (r197-08.4): el for
        // copiaba cada Kit (hasta 5 000)
        // para leer su huella, y el
        // enumerated de abajo otro tanto
        // para titleID/port/version.
        for indice in nuevo.kits.indices {
            huellasVivas.insert(
                nuevo.kits[indice].sha256)
        }
        // r240 (05-4): la lista admite 5.000 kits y la
        // poda solo examinaba 4.096 hijos: con la carpeta
        // legítima llena, un zip ya no nombrado tras el
        // corte se quedaba para siempre (cada comprobación
        // cortaba en el mismo sitio). 20.000 cubre los
        // nombrados y el recambio de versiones entre
        // comprobaciones; pasado eso, parcial declarado.
        if let hijos = hijosSuperficiales(
            carpeta, maximo: 20_000)?.hijos {
            // Por índices (r204-08.6): el
            // for copiaba cada URL hija
            // (hasta 4 096) para leer su
            // nombre; la copia solo entra
            // si hay que borrarla. Mismo
            // barrido.
            for indiceHijo in hijos.indices {
                // Extensión por bytes del
                // nombre (r197-08.5):
                // pathExtension y
                // deletingPathExtension
                // reconstruían la URL y su
                // nombre por hijo (hasta
                // 4 096). «.zip» sin caso ASCII
                // con algo antes del punto es
                // la misma extensión (un
                // «.zip» a secas no la tiene) y
                // la huella es el nombre sin
                // esos cuatro bytes.
                let nombreHijo = hijos[indiceHijo]
                    .lastPathComponent
                // Largo por prefijo y cola
                // directa (r198-08.5):
                // utf8.count recorría el
                // nombre entero y el zip
                // asignaba el literal de
                // bytes por hijo (hasta
                // 4 096). Misma extensión.
                var esZip = nombreHijo.utf8
                    .prefix(5).count > 4
                if esZip {
                    var posicion = 0
                    for byte in nombreHijo.utf8.suffix(4) {
                        let esperado: UInt8 =
                            posicion == 0 ? 46
                            : posicion == 1 ? 122
                            : posicion == 2 ? 105 : 112
                        if byte != esperado,
                           posicion == 0
                            || byte != esperado - 32 {
                            esZip = false
                            break
                        }
                        posicion += 1
                    }
                    esZip = esZip && posicion == 4
                }
                guard esZip else { continue }
                // Huella por bytes y disco al
                // final (r152-08.8): lowercased()
                // copiaba extensión y nombre
                // enteros por hijo (hasta 4 096),
                // count contaba grafemas y
                // resourceValues se pagaba también
                // para nombres que no son huella.
                // Un carácter que lowercased()
                // bajara a letra no es hex ASCII,
                // mismo veredicto.
                let huella = minusculasASCII(
                    String(decoding: nombreHijo.utf8
                        .dropLast(4), as: UTF8.self))
                // Tope por prefijo (r178-08.6):
                // count recorría entero el nombre
                // por hijo (hasta 4 096) para
                // exigir los 64 de la huella.
                guard huella.utf8.prefix(65).count == 64,
                      huella.utf8.allSatisfy({
                          (48...57).contains($0)
                              || (97...102).contains($0)
                      }),
                      !huellasVivas.contains(huella)
                else { continue }
                // Solo el archivo regular: una carpeta
                // «<huella>.zip» se borraba recursiva.
                let valoresHijo = try? hijos[indiceHijo]
                    .resourceValues(
                    forKeys: [.isRegularFileKey,
                              .isSymbolicLinkKey])
                if valoresHijo?.isRegularFile == true,
                   valoresHijo?.isSymbolicLink != true {
                    try? FileManager.default.removeItem(
                        at: hijos[indiceHijo])
                }
            }
        }
        // El más nuevo por puerto en una pasada: preguntar
        // por cada kit contra toda la lista era cuadrático
        // con las miles de filas que caben en 1 MiB.
        // Por índices y clave par
        // (r156-08.6): la clave concatenada
        // asignaba una cadena por kit y el
        // diccionario copiaba cada Kit
        // elegido; ordenPuertos guardaba
        // las claves otra vez. Mismo orden
        // de primera aparición y mismo
        // ganador por versión.
        struct ClavePuerto: Hashable {
            let titleID: String
            let port: String
        }
        var masNuevos: [ClavePuerto: Int] = [:]
        var ordenPuertos: [Int] = []
        for indice in nuevo.kits.indices
        where nuevo.kits[indice].corre {
            let clave = ClavePuerto(
                titleID: nuevo.kits[indice].titleID,
                port: nuevo.kits[indice].port)
            if let actual = masNuevos[clave] {
                if compararVersionesKit(
                    nuevo.kits[indice].version,
                    nuevo.kits[actual].version) > 0 {
                    masNuevos[clave] = indice
                }
            } else {
                masNuevos[clave] = indice
                ordenPuertos.append(indice)
            }
        }
        // Conteo al terminar (r116-08.19): el
        // bucle rompía por tope, permiso apagado
        // o cancelación y actualizar devolvía el
        // libro como éxito sin decir que quedan
        // kits por bajar; y los fallos contaban
        // para el tope, así que 256 kits que
        // fallan siempre ocupaban cada
        // comprobación y el resto nunca se
        // intentaba. El tope cuenta bajados.
        // Una pasada (r154-08.5): compactMap
        // retenía todos los kits del libro y
        // filter volvía a copiar los que
        // faltan, en cada comprobación.
        // Agrupados por huella (r234, 05-1): dos
        // puertos ganadores con el mismo SHA son el
        // mismo <sha>.zip y se bajaba dos veces en
        // la misma comprobación, contando dos para
        // el tope. Un grupo baja una vez; si su
        // primera fila falla, la siguiente del grupo
        // (otro archivo) sigue siendo el reintento.
        var faltan: [[Kit]] = []
        var grupoPorHuella: [String: Int] = [:]
        for indice in ordenPuertos {
            // El ganador puede haber cambiado
            // tras la primera aparición: se
            // lee de masNuevos por su clave.
            let primero = nuevo.kits[indice]
            let ganador = masNuevos[ClavePuerto(
                titleID: primero.titleID,
                port: primero.port)] ?? indice
            let kit = nuevo.kits[ganador]
            if !estaAqui(kit) {
                if let grupo = grupoPorHuella[kit.sha256] {
                    faltan[grupo].append(kit)
                } else {
                    grupoPorHuella[kit.sha256] = faltan.count
                    faltan.append([kit])
                }
            }
        }
        var bajados = 0
        var fallidos = 0
        for grupo in faltan {
            // Apagar el permiso detiene las descargas que
            // quedan; y un tope por comprobación evita
            // bajar miles de kits de una lista enorme.
            // Cancelada la tarea tampoco sigue: el try?
            // tragaba la cancelación y se intentaban los
            // hasta 255 kits restantes, una petición
            // creada y cancelada al arrancar por kit (r72).
            guard permitido, !Task.isCancelled,
                  bajados < 256 else { break }
            var bajo = false
            for kit in grupo {
                do {
                    try await descargar(kit)
                    bajo = true
                    break
                } catch {
                    continue
                }
            }
            if bajo {
                bajados += 1
            } else {
                fallidos += 1
            }
        }
        let pendientes = faltan.count
            - bajados - fallidos
        if fallidos > 0 || pendientes > 0 {
            var mensaje = "Lista de kits de mods "
                + "comprobada y verificada. Kits "
                // r279 (08-1): fallidos puede pasar de
                // 999 (lista de 5.000) y salia crudo
                // junto a pendientes con miles.
                + "bajados: \(numeroEspanol(bajados)); "
                + "fallidos: \(numeroEspanol(fallidos)); "
                + "pendientes: "
                + "\(numeroEspanol(pendientes))." // r267-08.1
            if Task.isCancelled {
                mensaje += " Comprobación cancelada: "
                    + "vuelve a comprobar para seguir "
                    + "bajándolos."
            } else if !permitido {
                mensaje += " Las descargas de mod "
                    + "kits están apagadas: enciéndelas "
                    + "y vuelve a comprobar."
            } else {
                mensaje += " Vuelve a comprobar para "
                    + "seguir bajándolos."
            }
            throw ErrorKits.mensaje(mensaje)
        }
        return nuevo
    }

    private static func cubre(_ nuevo: Libro, _ guardado: Libro) -> Bool {
        // Kits con su huella y mods con kit: una lista
        // anterior que quite mods o cambie un sha con la
        // misma versión no es «la misma o más nueva».
        // Entero, no solo kits y puertos: una lista vieja
        // firmada con los mismos kits pero otra página de
        // catálogo, otras notas u otro «coincide» pasaba por
        // nueva y cambiaba a dónde manda «Obtener».
        // Como subsecuencia, no como conjunto (r97):
        // pertenencia a secas no veía la multiplicidad
        // ni el orden —una lista anterior con una sola
        // copia de una nota/entrada/mod que la guardada
        // trae dos veces pasaba por cubrirla, y reordenar
        // los mods cambiaba cuál casa primero en
        // modConKit sin quitar ninguno—. Las releases
        // solo añaden: cada fila guardada tiene que
        // seguir en la nueva, las veces que estaba y en
        // su orden relativo; lo nuevo se intercala donde
        // sea. Una pasada por clase, sin cuadrático.
        // Con longitudes, no solo separador: los campos
        // libres de entradas/coincide pueden traer el
        // propio «\u{1}» firmado, y una fila replay con
        // los campos desplazados («a\u{1}b»,«c» frente a
        // «a»,«b\u{1}c») producía la misma cadena y
        // pasaba por cubrir la guardada (r62).
        // Huella incremental, no la fila unida
        // retenida (r94): cubre construía la cadena
        // de cada kit/mod/nota/entrada de los dos
        // libros —miles de filas con textos— y las
        // guardaba todas para preguntar pertenencia.
        // Mismos campos con su longitud, hasheados
        // por partes; solo se retienen las huellas.
        // Nuevas en streaming (r154-08.2):
        // se materializaban las huellas de
        // los dos libros enteros (miles de
        // cadenas de 64) por clase, y cada
        // campo pagaba Data([0x01]) y la
        // cadena «largo:» con su Data. Solo
        // se retienen las viejas; las nuevas
        // se hashean y se juzgan al pasar,
        // parando en cuanto la subsecuencia
        // se completa. Misma huella: mismos
        // campos con su longitud y el mismo
        // separador 0x01 entre campos.
        let separador: [UInt8] = [0x01]
        // Campos sin array (r198-08.1):
        // cada fila nueva y vieja
        // asignaba su [String] de campos
        // —y el mod concatenaba su
        // coincide entero, hasta 128
        // referencias— solo para
        // hashearlos en orden. Cuenta y
        // campo por índice dicen lo
        // mismo; mismos bytes hasheados.
        func fila(_ cuenta: Int,
                  _ campo: (Int) -> String) -> String {
            var hash = SHA256()
            // Sin Data por campo (r179-08.8):
            // separador y «largo:» se copiaban a
            // Data por campo de cada fila (miles)
            // y el largo se contaba recorriendo
            // el campo antes de hashearlo; el
            // buffer contiguo ya trae su cuenta.
            // Mismos bytes hasheados.
            func prefijo(_ largoInicial: Int) {
                var largo = largoInicial
                var digitos: [UInt8] = []
                if largo == 0 {
                    digitos.append(48)
                }
                while largo > 0 {
                    digitos.append(
                        UInt8(48 + largo % 10))
                    largo /= 10
                }
                digitos.reverse()
                digitos.append(58)  // «:»
                digitos.withUnsafeBufferPointer {
                    hash.update(bufferPointer:
                        UnsafeRawBufferPointer($0))
                }
            }
            // Por índices (r197-08.6):
            // enumerated copiaba cada campo
            // de cada fila hasheada (miles).
            for i in 0..<cuenta {
                let campoI = campo(i)
                if i > 0 {
                    separador.withUnsafeBufferPointer {
                        hash.update(bufferPointer:
                            UnsafeRawBufferPointer($0))
                    }
                }
                // Sin copiar el campo ni insertar
                // al principio (r156-08.1):
                // Data(campo.utf8) copiaba cada
                // campo (notas/coincide de la
                // lista firmada) y el prefijo se
                // construía insertando en 0.
                // Mismos bytes: «largo:» y campo.
                if campoI.utf8
                    .withContiguousStorageIfAvailable({
                        prefijo($0.count)
                        hash.update(bufferPointer:
                            UnsafeRawBufferPointer($0))
                    }) == nil {
                    prefijo(campoI.utf8.count)
                    hash.update(
                        data: Data(campoI.utf8))
                }
            }
            return hexMinusculas(hash.finalize())
        }
        // Campos por lista e índice
        // (r197-08.6): el cierre recibía
        // la fila copiada (Kit/Mod/Nota)
        // por fila nueva y vieja juzgada.
        func cubreFilas<T>(_ nuevas: [T],
                           _ viejas: [T],
                           _ cuenta: ([T], Int) -> Int,
                           _ campo: ([T], Int, Int)
                               -> String)
            -> Bool {
            // Más cortas no cubren
            // (r156-08.1): una lista replay
            // con menos filas hasheaba todas
            // las viejas (miles) antes de
            // descubrir que la subsecuencia
            // no puede completarse.
            guard nuevas.count >= viejas.count
            else { return false }
            // Huella vieja perezosa
            // (r157-08.1): se hasheaban
            // todas las viejas (miles de
            // filas con textos) antes de
            // mirar la primera nueva; si
            // la primera vieja nunca casa
            // —el replay típico— bastaba
            // una. Solo se hashea la que
            // se está buscando y la
            // siguiente al casar. Mismo
            // veredicto de subsecuencia.
            var i = 0
            var buscada: String? = viejas.isEmpty
                ? nil : fila(cuenta(viejas, 0)) {
                    campo(viejas, 0, $0)
                }
            for indiceNueva in nuevas.indices {
                guard let huella = buscada
                else { break }
                if fila(cuenta(nuevas, indiceNueva), {
                        campo(nuevas, indiceNueva, $0)
                    }) == huella {
                    i += 1
                    buscada = i < viejas.count
                        ? fila(cuenta(viejas, i)) {
                            campo(viejas, i, $0)
                        }
                        : nil
                }
            }
            return i == viejas.count
        }
        return cubreFilas(
                nuevo.kits, guardado.kits,
                { _, _ in 8 }) { lista, i, j in
                switch j {
                case 0: return lista[i].titleID
                case 1: return lista[i].port
                case 2: return lista[i].version
                case 3: return lista[i].fecha
                case 4: return String(lista[i].necesita)
                case 5: return lista[i].archivo
                case 6: return String(lista[i].tamano)
                default: return lista[i].sha256
                }
            }
            && cubreFilas(
                nuevo.mods, guardado.mods,
                { lista, i in
                    3 + lista[i].coincide.count
                }) { lista, i, j in
                switch j {
                case 0: return lista[i].titleID
                case 1: return lista[i].port
                case 2: return lista[i].nombre
                default:
                    return lista[i].coincide[j - 3]
                }
            }
            && cubreFilas(
                nuevo.notas, guardado.notas,
                { _, _ in 5 }) { lista, i, j in
                switch j {
                case 0: return lista[i].titleID
                case 1: return lista[i].port
                case 2: return lista[i].version
                case 3: return lista[i].tipo
                default: return lista[i].texto
                }
            }
            && cubreFilas(
                nuevo.entradas, guardado.entradas,
                { lista, i in lista[i].count }
            ) { lista, i, j in
                lista[i][j]
            }
    }

    /// Números de una versión Companion, para
    /// ordenar sin reparsear en cada comparación
    /// (r94): el catálogo ordenaba miles de
    /// entradas y compararVersiones partía y
    /// parseaba las dos versiones por pareja.
    static func claveVersion(_ texto: String) -> [Int] {
        // Como CompanionFile.compareVersions: trozos por
        // punto y guión, número inicial de cada trozo. Antes
        // «1.0-beta» valía 1.0 y «2a» valía 0: bajar de
        // versión podía pasar por subir.
        // Por bytes en una pasada
        // (r155-08.6): split + map + prefix
        // + dropWhile asignaban el array de
        // trozos y dos vistas por trozo.
        // Sin omitir vacíos, como el
        // split("[.-]") de Java: «1..2» es
        // [1,0,2] allí y con el split de
        // Swift era [1,2], empatado con
        // «1.2» en vez de más viejo. Los
        // vacíos de cola que Java tira
        // valen 0, como el trozo que falta.
        // Solo manda el número inicial de
        // cada trozo: dígitos ASCII hasta
        // el primer no dígito, y el resto
        // del trozo se salta hasta el
        // separador (los bytes «.»/«-» no
        // aparecen dentro de un escalar
        // multibyte). El tope cuenta
        // dígitos significativos, no ceros
        // a la izquierda: el parseInt del
        // original lee «0000000001» como 1
        // y aquí valía 999999999, así que
        // una versión vieja con ceros
        // pasaba por nueva frente a la
        // instalada (r53); más de 9
        // significativos vale 999999999,
        // como antes con el desborde.
        var salida: [Int] = []
        var valor = 0
        var significativos = 0
        var enDigitos = true
        for byte in texto.utf8 {
            if byte == 46 || byte == 45 {  // . -
                salida.append(significativos > 9
                    ? 999_999_999 : valor)
                valor = 0
                significativos = 0
                enDigitos = true
            } else if enDigitos,
                      byte >= 48, byte <= 57 {
                if byte != 48 || significativos > 0 {
                    significativos += 1
                    if significativos <= 9 {
                        valor = valor * 10
                            + Int(byte - 48)
                    }
                }
            } else {
                enDigitos = false
            }
        }
        salida.append(significativos > 9
            ? 999_999_999 : valor)
        return salida
    }

    static func compararClavesVersion(
        _ x: [Int], _ y: [Int]) -> Int {
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0
            let q = i < y.count ? y[i] : 0
            if p != q { return p < q ? -1 : 1 }
        }
        return 0
    }

    static func compararVersiones(_ a: String, _ b: String) -> Int {
        compararClavesVersion(claveVersion(a),
                              claveVersion(b))
    }

    /// Versiones de kit/catálogo como `KitNotes.compare`
    /// del original: solo el formato exacto
    /// «(0|[1-9]\\d{0,2})\\.(0|[1-9]\\d{0,2})\\.(0|[1-9]\\d{0,2})»
    /// cuenta y lo demás es lo más viejo (-1,-1,-1). Con
    /// la de Companion, un estado «01.0.0» del catálogo
    /// (su fila admite \\d{1,3}) empataba con «1.0.0» y
    /// podía tapar el estado bueno; allí es el más viejo.
    /// `compararVersiones` se queda para Companion, que
    /// es la suya.
    static func compararVersionesKit(_ a: String, _ b: String) -> Int {
        func numeros(_ texto: String) -> [Int] {
            // Por bytes (r92), sin regex por pareja.
            numerosVersionKit(texto) ?? [-1, -1, -1]
        }
        let x = numeros(a), y = numeros(b)
        for i in 0..<3 where x[i] != y[i] {
            return x[i] < y[i] ? -1 : 1
        }
        return 0
    }

    /// El kit más nuevo que esta app puede correr, si lo hay.
    static func masNuevo(titleID: String, port: String,
                         en libro: Libro) -> Kit? {
        // Invariante fuera del filtro (r90):
        // mayusculasASCII copia la cadena escalar a
        // escalar y se recalculaba por kit/mods del
        // libro; con un titleID guardado de megas
        // eran miles de copias enteras por consulta.
        // Longitud real antes de copiar (r91): la
        // fila es hex16 y un titleID guardado de
        // megas se copiaba entero en cada consulta
        // para no casar nunca (r90 solo quitó la
        // copia por kit).
        guard titleID.utf8.prefix(17).count == 16 else { return nil }
        let titulo = mayusculasASCII(titleID)
        // Una pasada sin copiar el filtro ni
        // reparsear la versión del mejor en cada
        // comparación (r94). Empate: se queda el
        // primero, como el max de antes.
        var mejor: Kit?
        var mejorNumeros: [Int] = []
        // Por índices (r197-08.3): el for
        // copiaba cada Kit del libro
        // (hasta 5 000) por consulta para
        // leer titleID/port/corre; la
        // copia solo al quedarse el mejor.
        for indice in libro.kits.indices
        where libro.kits[indice].titleID == titulo
            && libro.kits[indice].port == port
            && libro.kits[indice].corre {
            // ASCII: la fila ya es hex16 en mayúsculas
            // (analizarLista) y un titleID con ligadura
            // fabricaba el de otro juego con uppercased()
            // y ofrecía su kit aquí (r54).
            let numeros = numerosVersionKit(
                libro.kits[indice].version)
                ?? [-1, -1, -1]
            if mejor == nil
                || numeros.lexicographicallyPrecedes(
                    mejorNumeros) == false
                    && numeros != mejorNumeros {
                mejor = libro.kits[indice]
                mejorNumeros = numeros
            }
        }
        return mejor
    }

    // Verificación cacheada por sello (tamaño y fecha):
    // refrescar el catálogo y comprobar kits leían y
    // hasheaban enteros cada kit presente (hasta 1 MiB
    // por kit, miles en la lista) en cada aparición de
    // la pantalla. Guardar un kit invalida su entrada.
    private static let cerrojoKitAqui = NSLock()
    // r191 (06-9): el sello era una String con tres
    // Double interpolados por kit y refresco; por
    // valores, misma igualdad.
    private struct SelloKitAqui: Equatable {
        var tamanoArchivo: Int
        var modificado: Double
        var creado: Double
        var tamanoKit: Int
        var enlace: Bool
    }
    private static var cacheKitAqui:
        [String: (sello: SelloKitAqui, aqui: Bool)] = [:]

    static func estaAqui(_ kit: Kit) -> Bool {
        guard let url = archivoCache(kit) else { return false }
        let valores = try? url.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
            .creationDateKey])
        // Creación en el sello (r83, como el libro):
        // sustituir el kit conservando tamaño/mtime
        // decía «aquí» y se saltaba su descarga.
        let sello = SelloKitAqui(
            tamanoArchivo: valores?.fileSize ?? -1,
            modificado: valores?.contentModificationDate?
                .timeIntervalSince1970 ?? 0,
            creado: valores?.creationDate?
                .timeIntervalSince1970 ?? 0,
            tamanoKit: kit.tamano,
            // Enlace en el sello
            // (r118-08.18), como el libro.
            enlace: PartidasJuegoView.esEnlace(url))
        cerrojoKitAqui.lock()
        if let guardado = cacheKitAqui[kit.sha256],
           guardado.sello == sello {
            cerrojoKitAqui.unlock()
            return guardado.aqui
        }
        cerrojoKitAqui.unlock()
        let aqui = bytes(kit) != nil
        cerrojoKitAqui.lock()
        if cacheKitAqui.count > 4096 { cacheKitAqui.removeAll() }
        cacheKitAqui[kit.sha256] = (sello, aqui)
        cerrojoKitAqui.unlock()
        return aqui
    }

    private static func archivoCache(_ kit: Kit) -> URL? {
        carpeta()?.appendingPathComponent("\(kit.sha256).zip")
    }

    /// Los bytes del kit si están aquí y son los que nombra la lista.
    static func bytes(_ kit: Kit) -> Data? {
        // Como enlace se leía de fuera
        // (r118-08.18), gemelo del
        // firmado enlace: «está aquí»
        // con el kit viviendo en la
        // carpeta apuntada, y guardar
        // ese mismo sitio sí se
        // rechazaba por enlace.
        guard let url = archivoCache(kit),
              !PartidasJuegoView.esEnlace(url),
              let datos = url.datosSiNoPasaDe(maxKit),
              sha256Hex(datos) == kit.sha256 else { return nil }
        return datos
    }

    static func sha256Hex(_ datos: Data) -> String {
        hexMinusculas(SHA256.hash(data: datos))
    }

    /// SHA-256 hex de líneas ya ordenadas unidas
    /// por «\n», sin construir el unido ni su Data
    /// (r94): la firma de carpeta de un mod
    /// ordenaba 200.000 líneas y luego las unía
    /// en una cadena de megas y la copiaba a Data
    /// en cada sincronización. Mismos bytes.
    static func sha256HexLineas(
        _ lineas: [String]) -> String {
        var hash = SHA256()
        // Salto una vez (r175-08.6): Data([0x0A])
        // se asignaba por línea (200 000) en
        // cada sincronización.
        // Por índices y salto por buffer
        // (r197-08.2): enumerated copiaba
        // cada línea (200 000) y el salto
        // viajaba como Data por línea.
        // Mismos bytes hasheados.
        let salto: [UInt8] = [0x0A]
        for i in lineas.indices {
            if i > 0 {
                salto.withUnsafeBufferPointer {
                    hash.update(bufferPointer:
                        UnsafeRawBufferPointer($0))
                }
            }
            if lineas[i].utf8
                .withContiguousStorageIfAvailable({
                    hash.update(bufferPointer:
                        UnsafeRawBufferPointer($0))
                }) == nil {
                hash.update(data: Data(lineas[i].utf8))
            }
        }
        return hexMinusculas(hash.finalize())
    }

    /// Baja un kit y lo guarda tras comprobar tamaño, huella y que
    /// dentro solo va su receta. Solo con permiso.
    static func descargar(_ kit: Kit) async throws {
        guard permitido else {
            throw ErrorKits.mensaje(
                "Las descargas de mod kits están apagadas.")
        }
        cerrojoActualizar.lock()
        guard kitsDescargando.insert(kit.sha256).inserted else {
            cerrojoActualizar.unlock()
            throw ErrorKits.mensaje(
                "Ese kit de mods ya se está descargando.")
        }
        cerrojoActualizar.unlock()
        defer {
            cerrojoActualizar.lock()
            kitsDescargando.remove(kit.sha256)
            cerrojoActualizar.unlock()
        }
        // Ya aquí y verificado por su huella
        // (r257, 05-1): repetir la descarga lo
        // bajaba entero otra vez para que guardar
        // lo descartara como idéntico (r234), y
        // con el disco justo moría por espacio
        // aunque el kit ya estaba. Como en
        // guardar, lo que ya casa no se rehace.
        if estaAqui(kit) { return }
        // modkits como archivo, antes de bajar
        // (r116-08.13).
        if let mensaje = mensajeCarpetaComoArchivo() {
            throw ErrorKits.mensaje(mensaje)
        }
        // Espacio antes de bajar (r117-08.17).
        // Solo el temporal atómico
        // (r119-08.14), como el kit del
        // feed: el viejo ya ocupa su
        // sitio en disco.
        if let libre = espacioLibreModKits(),
           libre < Int64(kit.tamano) {
            throw ErrorKits.mensaje(
                "No hay espacio para descargar este "
                + "kit de mods: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: Int64(kit.tamano)) + ". "
                + "Libera espacio y vuelve a "
                + "intentarlo.")
        }
        // Destino como carpeta/enlace
        // antes de bajar (r118-08.19),
        // gemelo de r117-08.18 en
        // guardar: se bajaba el kit
        // entero para morir en la
        // escritura con el nombre a
        // quitar ya conocido.
        if let destino = archivoCache(kit) {
            let destinoCarpeta = (try? destino
                .resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey]))
                .map({ $0.isDirectory == true
                    && $0.isSymbolicLink != true })
                == true
            if destinoCarpeta
                || PartidasJuegoView.esEnlace(
                    destino) {
                throw ErrorKits.mensaje(
                    "Hay "
                    + (destinoCarpeta
                       ? "una carpeta"
                       : "un enlace simbólico")
                    + " donde va el kit de mods "
                    + "(\(kit.sha256).zip): "
                    + "quítalo y vuelve a "
                    + "intentarlo.")
            }
        }
        let datos = try await bajar(kit.archivo, maximo: kit.tamano)
        try Task.checkCancellation()
        guard permitido else {
            throw ErrorKits.mensaje(
                "Las descargas de mod kits se apagaron mientras "
                + "descargaba: no se ha guardado.")
        }
        try guardar(datos, de: kit)
    }

    /// Un kit de un archivo traído de otro dispositivo: solo entra
    /// si una lista de confianza nombra su SHA-256.
    static func importarArchivo(_ datos: Data) throws -> Kit {
        guard let libro = libroGuardado() else {
            throw ErrorKits.mensaje(
                "Sin lista de mod kits no hay con qué comprobar ese "
                + "archivo. Permite las descargas y comprueba una vez, "
                + "o trae el kit con su lista.")
        }
        let huella = sha256Hex(datos)
        // El mismo SHA puede estar en varias filas de la
        // lista (otro título/versión): manda una que esta
        // app corra, no la primera que aparezca. Quedarse
        // con la primera rechazaba por «necesita una app
        // más nueva» un archivo que otra fila sí corre.
        // Una pasada (r154-08.6): filter
        // retenía todos los candidatos con
        // esa huella para quedarse con el
        // primero que corre o el primero.
        var primero: Kit?
        var primeroCorre: Kit?
        // Por índices (r202-08.2): el for
        // copiaba cada Kit del libro
        // (hasta 5 000) para leer su
        // huella; la copia solo entra si
        // casa. Mismo primero que corre.
        for indice in libro.kits.indices
        where libro.kits[indice].sha256 == huella {
            if primero == nil {
                primero = libro.kits[indice]
            }
            if libro.kits[indice].corre {
                primeroCorre = libro.kits[indice]
                break
            }
        }
        guard let kit = primeroCorre ?? primero
        else {
            throw ErrorKits.mensaje(
                "Ese archivo no es un mod kit de la lista.")
        }
        guard kit.corre else {
            throw ErrorKits.mensaje(
                "La versión \(kit.version) de este mod kit necesita un "
                + "Peanuts Native más nuevo.")
        }
        try guardar(datos, de: kit)
        return kit
    }

    private static func guardar(_ datos: Data, de kit: Kit) throws {
        // Tamaño y huella separados (r206-08.3): un
        // tamaño que no casa salía como huella mala.
        guard datos.count == kit.tamano else {
            throw ErrorKits.mensaje(
                "\(kit.archivo) no coincide con su "
                + "tamaño; se ha descartado.")
        }
        guard sha256Hex(datos) == kit.sha256 else {
            throw ErrorKits.mensaje(
                "\(kit.archivo) no coincide con su huella; se ha descartado.")
        }
        _ = try receta(de: datos, kit: kit)
        // modkits como archivo con su nombre
        // (r116-08.13), no el Cocoa crudo.
        if let mensaje = mensajeCarpetaComoArchivo() {
            throw ErrorKits.mensaje(mensaje)
        }
        guard let url = archivoCache(kit) else {
            throw ErrorKits.mensaje("No hay dónde guardar el kit.")
        }
        // Destino como carpeta/enlace
        // (r117-08.18): la escritura atómica
        // moría con el Cocoa crudo en cada
        // comprobación, sin nombrar el archivo.
        let destinoCarpeta = (try? url
            .resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey]))
            .map({ $0.isDirectory == true
                && $0.isSymbolicLink != true })
            == true
        if destinoCarpeta
            || PartidasJuegoView.esEnlace(url) {
            throw ErrorKits.mensaje(
                "Hay "
                + (destinoCarpeta ? "una carpeta"
                   : "un enlace simbólico")
                + " donde va el kit de mods "
                + "(\(kit.sha256).zip): quítalo y "
                + "vuelve a intentarlo.")
        }
        // Ya guardado idéntico (r234, 05-2):
        // reimportar el kit que ya está aquí no
        // necesita espacio para su temporal ni
        // reescribe nada; sin esto, con el disco
        // justo la reimportación fallaba por
        // espacio aunque el kit ya estaba. La
        // huella de lo guardado manda (bytes ya
        // juzga enlace y SHA) y la receta de los
        // datos ya se comprobó arriba.
        if bytes(kit) != nil {
            return
        }
        // Espacio antes de guardar (r117-08.17),
        // también al importar de otro dispositivo.
        if let libre = espacioLibreModKits(),
           libre < Int64(datos.count) {
            throw ErrorKits.mensaje(
                "No hay espacio para guardar este "
                + "kit de mods: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: Int64(datos.count)) + ". "
                + "Libera espacio y vuelve a "
                + "intentarlo.")
        }
        try datos.write(to: url, options: .atomic)
        cerrojoKitAqui.lock()
        cacheKitAqui[kit.sha256] = nil
        cerrojoKitAqui.unlock()
    }

    // MARK: Red (solo anfitriones de GitHub, HTTPS)

    /// Descarga con tope durante la transferencia: en cuanto
    /// lo recibido pasa del máximo se cancela. Antes se
    /// bajaba a archivo con `download(for:)` y el tamaño se
    /// miraba después: una respuesta enorme llenaba el disco
    /// (o la memoria al cargarla) antes de rechazarse, en
    /// LiveContainer eso mata la app sin decir nada. Si se
    /// dan anfitriones, una redirección fuera de ellos (o
    /// fuera de HTTPS) se rechaza.
    final class DescargaAcotada: NSObject, URLSessionDataDelegate {
        private let maximo: Int
        private let anfitriones: [String]?
        // Anfitrión que el jugador escribió él mismo en
        // Ajustes (la base de su feed): si es de su red
        // local, es su servidor y vale; cualquier otro
        // anfitrión privado sigue fuera. Sin esto, un
        // feed autoalojado en la LAN que el original
        // acepta se guardaba en Ajustes y cada búsqueda
        // fallaba rechazada sin decir por qué.
        private let anfitrionDelJugador: String?
        // Puerto de esa base: la excepción del jugador
        // es su servidor, no cualquier servicio del
        // mismo aparato (ver urlValida, r87).
        private let puertoDelJugador: Int?
        // Lo automático sin datos móviles permitidos
        // (r115-08.17): la sesión no puede pasar a
        // red cara/reducida a mitad de descarga.
        private let soloRedSinCosteNiReducida: Bool
        private var datos = Data()
        private var respuesta: URLResponse?
        private var continuacion:
            CheckedContinuation<(Data, URLResponse), Error>?
        private var terminada = false

        /// Host en minúsculas sin copiar el que ya
        /// lo está (r177-08.7): lowercased() copiaba
        /// el host entero en cada puerta/redirección
        /// también en minúsculas ASCII, lo normal.
        /// Sin mayúsculas ASCII ni no ASCII,
        /// lowercased es la identidad.
        private static func hostEnMinusculas(
            _ host: String) -> String {
            host.utf8.allSatisfy({
                $0 < 128 && !(65...90).contains($0)
            }) ? host : host.lowercased()
        }

        init(maximo: Int, anfitriones: [String]?,
             anfitrionDelJugador: String? = nil,
             puertoDelJugador: Int? = nil,
             soloRedSinCosteNiReducida: Bool = false) {
            self.maximo = maximo
            self.anfitriones = anfitriones
            self.anfitrionDelJugador = anfitrionDelJugador
                .map(Self.hostEnMinusculas)
            self.puertoDelJugador = puertoDelJugador
            self.soloRedSinCosteNiReducida =
                soloRedSinCosteNiReducida
        }

        private var tarea: URLSessionDataTask?
        private var sesionActual: URLSession?

        /// HTTPS a un anfitrión público, sin credenciales
        /// en la URL y, si hay lista, dentro de ella. La
        /// petición inicial no se miraba (solo las
        /// redirecciones y solo el esquema sin lista): una
        /// URL de un feed/catálogo ajeno a
        /// https://192.168.…/… hacía GET a un aparato de
        /// la red local, con reintentos, y una redirección
        /// a la LAN también entraba sin lista. Un nombre
        /// público que resuelva a la LAN (rebinding) no se
        /// puede fijar con URLSession: eso queda declarado.
        // Sufijos que no son TLD públicos, por
        // etiqueta final (r147-08.2): la lista se
        // construía y se recorría con hasSuffix
        // (172 sufijos) en cada urlValida —por
        // entrada del feed y tecla en el buscador
        // y dos veces por fila visible—. Con
        // etiquetas no vacías y ≥2 (guarda de
        // arriba), host.hasSuffix(".lan") es
        // exactamente última etiqueta == "lan";
        // ".home.arpa" ya lo cubría ".arpa".
        static let sufijosNoPublicos: Set<String> = [
            "localhost", "local", "internal", "arpa", "lan",
            "home", "corp", "intranet", "private", "localdomain",
            "alt", "example", "invalid", "test", "onion", "exit",
            "i2p", "bit", "gnu", "zkey", "bazar", "coin", "emc",
            "lib", "nmc", "eth", "crypto", "nft", "x", "wallet",
            "dao", "zil", "bitcoin", "888", "blockchain", "sol",
            "ipfs", "ipns", "tor", "mesh", "dn42", "uucp",
            "bitnet", "fidonet", "chaos", "root", "localnet",
            "bbs", "chan", "cyb", "dyn", "free", "fur", "geek",
            "glue", "gopher", "indy", "libre", "micro", "neo",
            "null", "oss", "oz", "parody", "pirate", "polygon",
            "unstoppable", "sats", "btc", "kred", "hns", "p2p",
            "ku", "te", "ti", "uu", "anime", "manga", "anon",
            "ygg", "cjdns", "hyper", "dweb", "bzz", "pudgy",
            "austin", "benji", "kresus", "metropolis", "mumu",
            "pog", "propy", "raiin", "smobler", "stepn", "tball",
            "ubu", "witg", "wrkx", "yam", "farms", "clay", "dream",
            "emir", "kingdom", "kryptic", "lif3", "secret",
            "prime", "go", "hi", "web3", "metaverse", "vr", "limo",
            "arweave", "dcl", "sandbox", "ape", "shib", "base",
            "linea", "xrp", "bnb", "arb", "avax", "near", "dot",
            "atom", "zksync", "scroll", "mantle", "blast",
            "ordinals", "lens", "ton", "sui", "aptos", "sei",
            "inj", "klay", "canto", "trx", "eos", "algo", "hbar",
            "fil", "icp", "zora", "degen", "farcaster", "taiko",
            "berachain", "monad", "starknet", "celestia", "tezos",
            "cardano", "polkadot", "kusama", "cosmos", "terra",
            "fantom", "harmony", "celo", "kava", "oasis",
            "algorand", "ronin", "soneium", "unichain"]

        static func urlValida(_ url: URL?,
                              anfitriones: [String]?,
                              anfitrionDelJugador: String? = nil,
                              puertoDelJugador: Int? = nil)
            -> Bool {
            guard let url, url.scheme == "https",
                  url.user == nil, url.password == nil,
                  let hostCrudo = url.host, !hostCrudo.isEmpty,
                  // Host con % («%31%32%37.0.0.1»,
                  // «127%2e0%2e0%2e1»): las etiquetas no
                  // son numéricas y pasaba por nombre
                  // público, pero un resolvedor que
                  // decodifica el % en el host lo lee
                  // como el literal privado (r86). Un
                  // host real nunca lleva %.
                  // % por byte (r194-08.2):
                  // contains por grafemas sobre
                  // el host (hasta ~2 000) por
                  // entrada del feed y tecla.
                  !hostCrudo.utf8.contains(37)
            else { return false }
            var host = Self.hostEnMinusculas(hostCrudo)
            // Todos los puntos finales (r110-08.12),
            // como el anfitrión del jugador de abajo:
            // «nas.local..» se rechazaba aquí y el
            // resto del código lo leía como el mismo.
            // Puntos finales por corte
            // (r194-08.2), como en Ajustes.
            var finHost = host.endIndex
            while finHost > host.startIndex {
                let anterior = host.index(
                    before: finHost)
                guard host.utf8[anterior] == 46
                else { break }
                finHost = anterior
            }
            if finHost != host.endIndex {
                host = String(host[..<finHost])
            }
            // El puerto no se miraba (r87): la puerta
            // juzgaba el anfitrión y una URL de feed o
            // catálogo a https://público:2375/ (o a
            // github.com:8443 con lista, o al NAS del
            // jugador en otro puerto que el de su base)
            // hacía GET a otro servicio del mismo
            // aparato. HTTPS de verdad es el 443; la
            // base del jugador, su puerto y solo ese.
            let puerto = url.port ?? 443
            if let anfitriones {
                return puerto == 443
                    && anfitriones.contains(host)
            }
            // Normalizado aquí (r109-07.6): la puerta
            // UI pasaba «NAS.local» tal cual y comparaba
            // contra el host en minúsculas, mientras la
            // descarga lo bajaba en el init; el botón
            // moría para el servidor del propio jugador.
            if let anfitrionDelJugador {
                var jugador = Self.hostEnMinusculas(
                    anfitrionDelJugador)
                var finJugador = jugador.endIndex
                while finJugador > jugador.startIndex {
                    let anterior = jugador.index(
                        before: finJugador)
                    guard jugador.utf8[anterior] == 46
                    else { break }
                    finJugador = anterior
                }
                if finJugador != jugador.endIndex {
                    jugador = String(
                        jugador[..<finJugador])
                }
                if host == jugador {
                    return puerto == (puertoDelJugador ?? 443)
                }
            }
            return puerto == 443 && esAnfitrionPublico(host)
        }

        private static func esAnfitrionPublico(
            _ host: String) -> Bool {
            if host.utf8.contains(58) {
                // Tope antes de partir (r149-08.5):
                // un IPv6 textual válido mide como
                // mucho 45 caracteres (seis grupos
                // hex, seis «:» y la IPv4 final de
                // 15); más largo ya era inválido en
                // esta rama, pero components/split
                // materializaban todas sus partes.
                guard host.utf8.prefix(46).count <= 45 else {
                    return false
                }
                // Literal IPv6 parseado a sus 8 grupos y
                // clasificado por rangos: juzgar el texto
                // dejaba pasar las formas expandidas
                // (0:0:0:0:0:0:0:1 es loopback y
                // 0:0:0:0:0:ffff:7f00:1 es 127.0.0.1
                // mapeada) y cualquier rango no global que
                // no empezara por los prefijos mirados.
                guard !host.utf8.contains(37)
                else { return false }
                // Por trozos (r180-08.4): split
                // con map(String.init) copiaba
                // cada grupo y cada octeto, y
                // components(separatedBy:) los
                // dos lados, por host juzgado
                // (20.000 filas site/source).
                // Mismos grupos y veredicto.
                func grupos(_ texto: Substring,
                            ipv4Final: Bool) -> [Int]? {
                    if texto.isEmpty { return [] }
                    let partes = texto.split(
                        separator: ":",
                        omittingEmptySubsequences: false)
                    var salida: [Int] = []
                    for (i, parte) in partes.enumerated() {
                        // Juicios por bytes
                        // (r194-08.7): contains y
                        // allSatisfy por grafemas y
                        // utf8.count dos veces por
                        // grupo, por host juzgado
                        // (20 000 filas). Lo válido
                        // es ASCII.
                        if parte.utf8.contains(46) {
                            guard ipv4Final,
                                  i == partes.count - 1 else {
                                return nil
                            }
                            let octetos = parte.split(
                                separator: ".",
                                omittingEmptySubsequences: false)
                            guard octetos.count == 4 else {
                                return nil
                            }
                            var valores: [Int] = []
                            for octeto in octetos {
                                guard octeto.utf8
                                        .prefix(4).count <= 3,
                                      octeto == "0"
                                        || octeto.utf8.first
                                            != 48,
                                      octeto.utf8.allSatisfy({
                                          (48...57)
                                              .contains($0)
                                      }),
                                      let n = Int(octeto), n <= 255
                                else { return nil }
                                valores.append(n)
                            }
                            salida.append(valores[0] << 8 | valores[1])
                            salida.append(valores[2] << 8 | valores[3])
                        } else {
                            guard (1...4).contains(
                                      parte.utf8.count),
                                  parte.utf8.allSatisfy({
                                      (48...57).contains($0)
                                          || (65...70)
                                              .contains($0)
                                          || (97...102)
                                              .contains($0)
                                  }),
                                  let n = Int(parte, radix: 16)
                            else { return nil }
                            salida.append(n)
                        }
                    }
                    return salida
                }
                let g: [Int]
                if let corte = host.range(of: "::") {
                    let ladoDerecho =
                        host[corte.upperBound...]
                    guard ladoDerecho.range(of: "::")
                            == nil,
                          let izquierda = grupos(
                            host[..<corte.lowerBound],
                            ipv4Final: false),
                          let derecha = grupos(
                            ladoDerecho, ipv4Final: true),
                          izquierda.count + derecha.count < 8
                    else { return false }
                    g = izquierda
                        + Array(repeating: 0,
                                count: 8 - izquierda.count
                                    - derecha.count)
                        + derecha
                } else {
                    guard let todos = grupos(
                            host[...], ipv4Final: true),
                          todos.count == 8
                    else { return false }
                    g = todos
                }
                // Solo unicast global 2000::/3, sin los
                // rangos especiales que viven dentro:
                // Teredo y 6to4 (llevan una IPv4 dentro),
                // benchmarking, AMT, AS112, ORCHIDv2 y
                // documentación. Loopback, sin especificar,
                // mapeadas/compatibles, enlace local, único
                // local, multidifusión y descarte quedan
                // fuera por no ser 2000::/3.
                guard (0x2000...0x3FFF).contains(g[0]) else {
                    return false
                }
                // Todo 2001::/23 es de
                // asignaciones de protocolo
                // (r120-08.18), gemelo del
                // 192.0.0.0/24 de
                // r119-08.18: fuera de las
                // excepciones de abajo,
                // 2001:6::1 o 2001:100::1
                // pasaban por unicast
                // global sin serlo.
                if g[0] == 0x2001, g[1] <= 0x01FF {
                    return false
                }
                if g[0] == 0x2001,
                   g[1] == 0 || g[1] == 2 || g[1] == 3
                    || g[1] == 0xDB8
                    // ORCHIDv1 2001:10::/28 (r83): el
                    // gemelo de ORCHIDv2 de abajo entraba
                    // como unicast global.
                    || (0x10...0x1F).contains(g[1])
                    || (0x20...0x2F).contains(g[1])
                    // Drone Remote ID 2001:30::/28
                    // (r108-08.15), gemelo de ORCHIDv2.
                    || (0x30...0x3F).contains(g[1])
                    || (g[1] == 4 && g[2] == 0x112) {
                    return false
                }
                // Anycast especiales 2001:1::1, ::2 y ::3
                // (PCP/TURN/DNS-SD, r108-08.15): no son un
                // anfitrión público al que bajar un feed.
                if g[0] == 0x2001, g[1] == 1,
                   g[2] == 0, g[3] == 0, g[4] == 0,
                   g[5] == 0, g[6] == 0,
                   (1...3).contains(g[7]) {
                    return false
                }
                // EID LISP 2001:5::/32 y delegación
                // directa AS112 2620:4f:8000::/48
                // (r109-08.13), gemelos de los de arriba.
                if g[0] == 0x2001, g[1] == 5 {
                    return false
                }
                if g[0] == 0x2620, g[1] == 0x4F,
                   g[2] == 0x8000 {
                    return false
                }
                if g[0] == 0x2002 { return false }
                if g[0] == 0x3FFF, g[1] <= 0x0FFF {
                    return false
                }
                return true
            }
            // Tope antes de partir (r148-08.1): un
            // host artesanal de ~2 000 caracteres
            // con ~1 000 etiquetas materializaba
            // mil cadenas antes de que el guard de
            // abajo lo rechazara por pasar de 253.
            guard host.utf8.prefix(254).count <= 253 else {
                return false
            }
            // Una pasada sin copiar etiquetas
            // (r152-08.5): map(String.init)
            // copiaba cada etiqueta y seis
            // allSatisfy la recorrían entera
            // (vacía, longitud, alfabeto,
            // numérica dos veces, xn-- con
            // lowercased por etiqueta y 0x),
            // por entrada del feed en la
            // primera tecla. Mismos veredictos:
            // nombre público con punto y
            // etiquetas no vacías de ≤63
            // (r115-08.19), letras/números/guion
            // sin guion en los extremos
            // (r112-08.20), TLD de ≥2 letras o
            // xn-- decodificable (r113-08.18,
            // r115-08.19, r116-08.15) salvo
            // anfitrión todo numérico, que juzga
            // la rama IPv4, ni localhost ni
            // sufijo no público (r85, r147-08.2),
            // xn-- fuera del TLD decodificable
            // (r116-08.15) y sin etiqueta 0x.
            // El host ya viene en minúsculas de
            // urlValida, así que el lowercased
            // por etiqueta no cambiaba nada.
            let partes = host.split(separator: ".",
                                    omittingEmptySubsequences: false)
            guard partes.count >= 2,
                  host != "localhost"
            else { return false }
            var todoNumerico = true
            // Última etiqueta juzgada en la
            // pasada (r191-08.7): su largo
            // en grafemas y su allSatisfy de
            // letras reescaneaban la
            // etiqueta tras el bucle, y el
            // punycode se pedía (copiando la
            // etiqueta) aunque no llevara
            // xn--. Mismo veredicto.
            var ultimaEsLetras = false
            var ultimaLargo = 0
            for (indice, parte) in partes.enumerated() {
                guard !parte.isEmpty,
                      parte.utf8.prefix(64).count <= 63,
                      !parte.hasPrefix("-"),
                      !parte.hasSuffix("-")
                else { return false }
                var numerica = true
                var esLetras = true
                var largo = 0
                for caracter in parte {
                    guard caracter.isLetter
                        || caracter.isNumber
                        || caracter == "-"
                    else { return false }
                    if !caracter.isNumber {
                        numerica = false
                    }
                    if !caracter.isLetter {
                        esLetras = false
                    }
                    largo += 1
                }
                if indice == partes.count - 1 {
                    ultimaEsLetras = esLetras
                    ultimaLargo = largo
                }
                if !numerica { todoNumerico = false }
                if indice < partes.count - 1,
                   parte.hasPrefix("xn--"),
                   !tldPunycodeValido(
                       String(parte), esTLD: false) {
                    return false
                }
                if parte.hasPrefix("0x"),
                   parte.dropFirst(2).allSatisfy({
                       $0.isHexDigit
                   }) {
                    return false
                }
            }
            let ultima = partes[partes.count - 1]
            guard todoNumerico
                    || (ultimaLargo >= 2
                        && ultimaEsLetras)
                    || (ultima.hasPrefix("xn--")
                        && tldPunycodeValido(
                            String(ultima))),
                  !Self.sufijosNoPublicos.contains(
                      String(ultima))
            else { return false }
            let numerico = todoNumerico
            if numerico {
                // Literal IPv4 de verdad o nada: las formas
                // cortas/hexadecimales que algunos
                // resolvedores aceptan como 127.0.0.1 fuera.
                guard partes.count == 4 else { return false }
                var octetos: [Int] = []
                for parte in partes {
                    guard parte.count <= 3,
                          parte == "0" || !parte.hasPrefix("0"),
                          let n = Int(String(parte)), n <= 255
                    else { return false }
                    octetos.append(n)
                }
                let a = octetos[0], b = octetos[1]
                if a == 0 || a == 10 || a == 127 || a >= 224
                    || (a == 169 && b == 254)
                    || (a == 172 && (16...31).contains(b))
                    || (a == 192 && b == 168)
                    || (a == 100 && (64...127).contains(b))
                    || (a == 198 && (b == 18 || b == 19))
                    // Todo 192.0.0.0/24 es de
                    // asignaciones de protocolo
                    // (r119-08.18): solo .8/
                    // .9/.10/.170/.171 tienen
                    // uso y el resto pasaba por
                    // público sin serlo.
                    || (a == 192 && b == 0
                        && octetos[2] == 0)
                    || (a == 192 && b == 0 && octetos[2] <= 2)
                    // 192.88.99.0/24, relay 6to4 retirado
                    // (r83): llevaba otra IPv4 dentro.
                    || (a == 192 && b == 88 && octetos[2] == 99)
                    || (a == 198 && b == 51 && octetos[2] == 100)
                    || (a == 203 && b == 0 && octetos[2] == 113)
                    // Anycast especiales AS112/AMT (r85).
                    || (a == 192 && b == 31
                        && octetos[2] == 196)
                    || (a == 192 && b == 52
                        && octetos[2] == 193)
                    || (a == 192 && b == 12
                        && octetos[2] == 109)
                    || (a == 192 && b == 175
                        && octetos[2] == 48)
                    // PCP anycast 192.0.0.9/.10 y NAT64
                    // 192.0.0.170/.171 (r109-08.13): el
                    // corte 192.0.x solo cubría c ≤ 2.
                    // Y la dummy 192.0.0.8 (r110-08.11).
                    || (a == 192 && b == 0 && octetos[2] == 0
                        && [8, 9, 10, 170, 171].contains(
                            octetos[3])) {
                    return false
                }
            }
            return true
        }

        /// ¿Un TLD xn-- decodifica a letras de
        /// verdad (r115-08.19)? Punycode (RFC 3492)
        /// como el decodificador de Ajustes, pero
        /// solo el juicio: lo decodificado tiene que
        /// traer algún carácter no ASCII y ser todo
        /// letras/guion, sin guion en los extremos;
        /// «xn--a» da U+0080 y fuera.
        // Sin private (r147-08.7): httpsValida, en
        // ModKits fuera de esta clase, lo llamaba
        // sin cualificar y no compilaba: los
        // miembros de un tipo anidado no están en
        // el ámbito del tipo exterior.
        static func tldPunycodeValido(
            _ etiqueta: String,
            esTLD: Bool = true) -> Bool {
            guard etiqueta.hasPrefix("xn--")
            else { return false }
            // Tope antes de copiar/bajar
            // (r178-08.5): el cuerpo se copiaba
            // y bajaba entero para rechazarlo
            // por pasar de 59; bajar no borra
            // escalares, así que un cuerpo
            // válido trae ≤59 escalares y
            // ≤236 bytes, 240 con el prefijo.
            guard etiqueta.utf8.prefix(241).count <= 240
            else { return false }
            let cuerpo = String(etiqueta.dropFirst(4))
                .lowercased()
            guard !cuerpo.isEmpty, cuerpo.utf8.count <= 59,
                  cuerpo.allSatisfy({
                      $0.isASCII
                          && ($0.isLetter || $0.isNumber
                              || $0 == "-")
                  })
            else { return false }
            let base: String
            let resto: String
            if let guion = cuerpo.lastIndex(of: "-") {
                base = String(cuerpo[..<guion])
                resto = String(
                    cuerpo[cuerpo.index(after: guion)...])
            } else {
                base = ""
                resto = cuerpo
            }
            guard !resto.isEmpty else { return false }
            var salida = Array(base.unicodeScalars)
            var n = 128
            var i = 0
            var sesgo = 72
            let digitos = Array(resto)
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
                    guard indice < digitos.count
                    else { return false }
                    let caracter = digitos[indice]
                    indice += 1
                    let digito: Int
                    if caracter.isLetter {
                        digito = Int(
                            caracter.asciiValue! - 97)
                    } else if caracter.isNumber {
                        digito = Int(
                            caracter.asciiValue! - 48) + 26
                    } else {
                        return false
                    }
                    guard digito <= (Int.max - i) / peso
                    else { return false }
                    i += digito * peso
                    let umbral = k <= sesgo ? 1
                        : k >= sesgo + 26 ? 26 : k - sesgo
                    if digito < umbral { break }
                    guard peso <= Int.max / (36 - umbral)
                    else { return false }
                    peso *= 36 - umbral
                    k += 36
                }
                let puntos = salida.count + 1
                sesgo = adaptar(i - iAnterior, puntos,
                                iAnterior == 0)
                // Gemelo de r141 en AjustesGlobales
                // (r143-08.11): i puede acercarse a
                // Int.max con una etiqueta artesanal
                // («xn--nx767205604493046e») y sumar
                // i/puntos a n desbordaba Int antes de
                // la guarda de rango escalar, cerrando
                // la app al juzgar la URL. Un incremento
                // mayor que el mayor escalar ya no
                // puede decodificar a una letra.
                let incremento = i / puntos
                guard incremento <= 0x10FFFF
                else { return false }
                n += incremento
                i %= puntos
                guard n >= 128, n <= 0x10FFFF,
                      let escalar = Unicode.Scalar(
                          UInt32(n))
                else { return false }
                salida.insert(escalar, at: i)
                i += 1
            }
            let decodificado = String(
                String.UnicodeScalarView(salida))
            // En el TLD, al menos dos letras
            // decodificadas (r117-08.16), gemelo
            // de r116-08.15: «example.xn--9ca»
            // decodifica a «é» y no hay TLD de
            // una letra, como «example.x».
            return (!esTLD
                    || decodificado.count >= 2)
                && decodificado.unicodeScalars
                    .contains(where: { !$0.isASCII })
                && !decodificado.hasPrefix("-")
                && !decodificado.hasSuffix("-")
                && decodificado.allSatisfy({
                    // Fuera del TLD una etiqueta
                    // puede traer dígitos
                    // (r116-08.15); en el TLD, no.
                    $0.isLetter || $0 == "-"
                        || (!esTLD && $0.isNumber)
                })
        }

        func bajar(_ peticion: URLRequest)
            async throws -> (Data, URLResponse) {
            guard Self.urlValida(
                    peticion.url, anfitriones: anfitriones,
                    anfitrionDelJugador: anfitrionDelJugador,
                    puertoDelJugador: puertoDelJugador)
            else {
                throw ErrorKits.mensaje(
                    "La dirección de descarga no es HTTPS "
                    + "pública: rechazada.")
            }
            let cola = OperationQueue()
            cola.maxConcurrentOperationCount = 1
            // Plazo total, no solo de inactividad: el
            // timeout de la petición se reinicia con
            // cada byte y un goteo de 1 B/29 s mantenía
            // la descarga y su bandera para siempre
            // (r71). Media mínima de 64 KiB/s, suelo 5 min.
            let configuracion = URLSessionConfiguration.ephemeral
            // Sin cookies (r114-08.13): la sesión
            // efímera las aceptaba y las devolvía en
            // la cadena de redirecciones, así que el
            // servidor del feed/kit podía seguir la
            // descarga con una cookie que nadie le
            // pidió; el original no las usa.
            configuracion.httpShouldSetCookies = false
            configuracion.httpCookieAcceptPolicy = .never
            // Sin caché ni credenciales
            // guardadas (r119-08.19),
            // gemelo de las cookies: la
            // efímera cacheaba en memoria
            // y un feed/lista cacheado
            // podía servirse viejo en el
            // mismo proceso.
            // Y sin almacén de cookies
            // (r120-08.19), gemelo de
            // r119-08.19: la efímera lo
            // traía aunque no aceptara
            // ni pusiera cookies.
            configuracion.httpCookieStorage = nil
            // TLS 1.2 como suelo
            // (r121-08.18), gemelo de
            // r120-08.19: la efímera
            // aceptaba TLS 1.0/1.1 de un
            // servidor que lo pidiera.
            configuracion
                .tlsMinimumSupportedProtocolVersion
                = .TLSv12
            configuracion.urlCache = nil
            configuracion.requestCachePolicy =
                .reloadIgnoringLocalCacheData
            configuracion.urlCredentialStorage = nil
            // Sin red cara/reducida si lo automático
            // no la permite (r115-08.17): juzgarlo
            // solo antes de empezar dejaba pasar a
            // datos/hotspot si el Wi-Fi caía a mitad.
            // Sin datos móviles tampoco
            // (r122-08.18), gemelo de
            // r121-08.18 en la sesión: lo
            // automático sin coste no
            // debe salir por celular
            // aunque iOS no lo marque
            // caro en ese momento.
            configuracion.allowsCellularAccess =
                !soloRedSinCosteNiReducida
            configuracion.allowsExpensiveNetworkAccess =
                !soloRedSinCosteNiReducida
            configuracion.allowsConstrainedNetworkAccess =
                !soloRedSinCosteNiReducida
            configuracion.timeoutIntervalForResource =
                max(300, Double(maximo) / 65536)
            let sesion = URLSession(configuration: configuracion,
                                    delegate: self, delegateQueue: cola)
            sesionActual = sesion
            // Cancelar la tarea Swift cancela la descarga:
            // sin esto, salir de la pantalla (o apagar el
            // permiso) dejaba bajando hasta el timeout y la
            // continuación sin reanudar.
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    continuacion in
                    self.continuacion = continuacion
                    let tarea = sesion.dataTask(with: peticion)
                    self.tarea = tarea
                    tarea.resume()
                    if Task.isCancelled { tarea.cancel() }
                }
            } onCancel: {
                tarea?.cancel()
            }
        }

        private func terminar(_ sesion: URLSession,
                              con resultado: Result<
                                  (Data, URLResponse), Error>) {
            guard !terminada else { return }
            terminada = true
            sesion.invalidateAndCancel()
            // Soltar el buffer al terminar
            // (r243-08.4): en fallo/cancelación
            // lo bajado (hasta el tope) quedaba
            // retenido por el delegado hasta que
            // la sesión invalidada lo soltara,
            // justo bajo presión de memoria. En
            // éxito el resultado ya trae su
            // referencia (COW) y no se toca.
            datos = Data()
            respuesta = nil
            continuacion?.resume(with: resultado)
            continuacion = nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard !terminada else {
                completionHandler(nil)
                return
            }
            // Sin lista de anfitriones también HTTPS
            // pública: una redirección a http o a la red
            // local bajaba la foto/catálogo desde otro
            // sitio o tocaba un aparato de la LAN.
            guard Self.urlValida(
                    request.url, anfitriones: anfitriones,
                    anfitrionDelJugador: anfitrionDelJugador,
                    puertoDelJugador: puertoDelJugador)
            else {
                completionHandler(nil)
                return
            }
            var siguiente = request
            // Al cambiar de anfitrión no viajan las
            // cabeceras sensibles de la petición original.
            // Ni al cambiar de puerto en el mismo
            // anfitrión (r123-08.20): es otro
            // servicio y Authorization/Cookie
            // viajaban a él tal cual.
            if request.url?.host.map(Self.hostEnMinusculas)
                != response.url?.host
                    .map(Self.hostEnMinusculas)
                || (request.url?.port ?? 443)
                    != (response.url?.port ?? 443) {
                siguiente.setValue(nil,
                                   forHTTPHeaderField: "Authorization")
                siguiente.setValue(nil,
                                   forHTTPHeaderField: "Cookie")
                siguiente.setValue(
                    nil, forHTTPHeaderField: "Proxy-Authorization")
                // Referer/Origin tampoco
                // (r119-08.19): la URL del
                // feed/kit de origen viajaba
                // al anfitrión nuevo.
                siguiente.setValue(nil,
                                   forHTTPHeaderField: "Referer")
                siguiente.setValue(nil,
                                   forHTTPHeaderField: "Origin")
                // Validadores tampoco
                // (r120-08.19), gemelo de
                // Referer/Origin: el ETag/
                // fecha del anfitrión de
                // origen viajaba al nuevo
                // y un 304 suyo dejaba la
                // descarga sin cuerpo.
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "If-None-Match")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "If-Modified-Since")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "If-Match")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "If-Unmodified-Since")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "If-Range")
                // Rango y claves de API
                // tampoco (r121-08.19),
                // gemelo de r120-08.19: el
                // Range del origen pedía un
                // trozo al anfitrión nuevo
                // y una clave viajaba con
                // la redirección.
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "Range")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "X-Api-Key")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "Api-Key")
                siguiente.setValue(
                    nil, forHTTPHeaderField:
                        "X-Auth-Token")
                // Tokens de sesión/CSRF y
                // reenviados tampoco
                // (r122-08.19), gemelo de
                // r121-08.19: viajaban al
                // anfitrión nuevo.
                for cabecera in [
                    "X-CSRF-Token",
                    "X-CSRFToken",
                    "X-XSRF-TOKEN",
                    "X-Session-Id",
                    "X-Session-Token",
                    "X-Access-Token",
                    "X-Refresh-Token",
                    "X-Client-Secret",
                    "X-Forwarded-For",
                    "X-Forwarded-Host",
                    "X-Forwarded-Proto",
                    "Forwarded", "X-Real-IP",
                    // Firmas y cliente de origen
                    // tampoco (r123-08.13), gemelo
                    // de r122-08.19: tokens de
                    // nube, firma y la IP/host
                    // originales viajaban al
                    // anfitrión nuevo.
                    "X-Amz-Security-Token",
                    "X-Goog-Api-Key",
                    "Signature", "X-Signature",
                    "X-HMAC-Signature", "Cookie2",
                    "X-Client-IP", "True-Client-IP",
                    "CF-Connecting-IP", "Via",
                    "X-Original-Host",
                    "X-Original-URL",
                    "X-Rewrite-URL",
                    // Reenviados/trazado que
                    // faltaban (r124-08.12),
                    // gemelo de r123-08.13.
                    "X-Forwarded-Port",
                    "X-Forwarded-Server",
                    "X-Forwarded-SSL",
                    "X-Cluster-Client-IP",
                    "Fastly-Client-IP",
                    "traceparent", "tracestate",
                    "baggage", "Sentry-Trace",
                    "X-B3-TraceId", "X-B3-SpanId",
                    "X-B3-ParentSpanId",
                    "X-B3-Sampled", "X-B3-Flags",
                    "X-Request-ID",
                    "X-Correlation-ID",
                    "Cache-Control", "Pragma",
                    "Digest", "X-Amz-Date",
                    "X-Amz-Content-Sha256",
                    // Reenviados/trazado que
                    // faltaban (r125-08.11),
                    // gemelo de r124-08.12.
                    "X-Forwarded-Prefix",
                    "X-Forwarded-Path",
                    "X-Original-Forwarded-For",
                    "X-Amzn-Trace-Id",
                    "X-Cloud-Trace-Context",
                    "X-Envoy-External-Address",
                    "X-Azure-ClientIP",
                    "CF-Ray", "CF-IPCountry",
                    "X-Goog-Authenticated-User-Email",
                    "X-Goog-Authenticated-User-ID",
                    "X-Auth-Request-User",
                    "X-Auth-Request-Email",
                    "X-Remote-User",
                    "X-Remote-Addr",
                    // Identidad/aparato que faltaban
                    // (r126-08.11), gemelo de
                    // r125-08.11.
                    "X-Forwarded-User",
                    "X-Forwarded-Email",
                    "X-Authenticated-User",
                    "X-User-Email", "X-ID-Token",
                    "X-JWT-Assertion",
                    "X-Amz-Credential",
                    "X-Device-Id",
                    "X-Installation-Id",
                    "X-ATT-DeviceId", "X-UIDH",
                    "X-MSISDN", "X-WAP-Profile",
                    "X-Sucuri-ClientIP",
                    "X-ProxyUser-Ip",
                    // Reenviadas/de cliente que
                    // faltaban (r127-08.11), gemelo
                    // de r126-08.11: esquema, método,
                    // URI y certificado/identidad de
                    // origen viajaban al anfitrión
                    // nuevo.
                    "X-Forwarded-Protocol",
                    "X-Forwarded-Scheme",
                    "X-Forwarded-Method",
                    "X-Forwarded-Uri",
                    "X-Forwarded-Client-Cert",
                    "X-Client-Cert",
                    "X-SSL-Client-Verify",
                    "X-SSL-Client-DN",
                    "X-Goog-IAP-JWT-Assertion",
                    "X-AppEngine-User-IP",
                    // Autenticación delegada que
                    // faltaba (r128-08.11), gemelo
                    // de r127-08.11: token, grupos,
                    // identidad y certificado de
                    // origen viajaban al anfitrión
                    // nuevo.
                    "X-Forwarded-Access-Token",
                    "X-Forwarded-Groups",
                    "X-Auth-Request-Access-Token",
                    "X-Auth-Request-Groups",
                    "X-Remote-Email", "X-Remote-Name",
                    "X-Remote-Groups",
                    "X-SSL-Client-S-DN",
                    "X-SSL-Client-I-DN",
                    "X-SSL-Client-Serial",
                    "X-Amzn-Oidc-Identity",
                    "X-Amzn-Oidc-Data",
                    // Delegada/de cliente que
                    // faltaba (r129-08.20),
                    // gemelo de r128-08.11:
                    // usuario preferido, token
                    // OIDC, certificado y la IP
                    // de origen viajaban al
                    // anfitrión nuevo.
                    "X-Auth-Request-Preferred-Username",
                    "X-Amzn-Oidc-Accesstoken",
                    "X-SSL-Client-Cert",
                    "X-SSL-Client-Fingerprint",
                    "X-Forwarded-Client-IP",
                    "X-Original-Remote-Addr",
                    "X-Proxy-Client-IP",
                    "X-Real-Client-IP",
                    "X-Client-Forwarded-For",
                    "X-Forwarded-Original-Host",
                    "X-Envoy-Original-Path",
                    "X-Forwarded-Authorization"] {
                    siguiente.setValue(
                        nil,
                        forHTTPHeaderField:
                            cabecera)
                }
            }
            completionHandler(siguiente)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (
                            URLSession.ResponseDisposition) -> Void) {
            // Ya terminada (cancelación u otro fallo):
            // una respuesta encolada no reanuda la tarea
            // ni pisa la guardada (r53).
            guard !terminada else {
                completionHandler(.cancel)
                return
            }
            // La respuesta final también dentro de la
            // puerta (una redirección que el delegado no
            // vio no cuela otro anfitrión).
            guard Self.urlValida(
                    response.url, anfitriones: anfitriones,
                    anfitrionDelJugador: anfitrionDelJugador,
                    puertoDelJugador: puertoDelJugador)
            else {
                completionHandler(.cancel)
                terminar(session, con: .failure(ErrorKits.mensaje(
                    "La descarga salió a un anfitrión no "
                    + "permitido: rechazada.")))
                return
            }
            // Estado que no es 200: se corta
            // sin bajar el cuerpo
            // (r107-08.12, y el resto de
            // 2xx en r118-08.15: un 204/206
            // con cuerpo enorme moría como
            // «demasiado grande» en vez de
            // juzgarse por su código, y
            // todos los llamantes exigen
            // 200) y se devuelve la
            // respuesta con datos vacíos para que el
            // llamante juzgue el código (todos lo miran:
            // feed, kits de mods, amiibo, companion).
            // Antes un 404 con cuerpo mayor que el tope
            // moría como «demasiado grande» en vez de
            // «no hay», y un 500 enorme se bajaba entero
            // en cada reintento.
            if let http = response as? HTTPURLResponse,
               http.statusCode != 200 {
                completionHandler(.cancel)
                terminar(session,
                         con: .success((Data(), response)))
                return
            }
            self.respuesta = response
            // Primero el rechazo, después la reserva
            // (r96): reservar antes hacía que un
            // servidor que anuncia más del tope —un
            // companion de 256 MiB, un kit de 64—
            // asignara el tope entero en memoria solo
            // para rechazar la respuesta acto
            // seguido, justo el pico que la descarga
            // acotada evita en LiveContainer.
            if response.expectedContentLength > Int64(maximo) {
                completionHandler(.cancel)
                terminar(session, con: .failure(ErrorKits.mensaje(
                    "La respuesta es demasiado grande: rechazada.")))
                return
            }
            // Reservar lo anunciado (acotado): sin esto el
            // buffer crecía duplicando y copiando, y bajar
            // un companion de 256 MiB movía el doble en
            // memoria en el pico, en LiveContainer.
            if response.expectedContentLength > 0 {
                datos.reserveCapacity(
                    min(Int(response.expectedContentLength),
                        maximo))
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            // Tras terminar no se añade nada: chunks ya
            // encolados seguían llenando el buffer de una
            // descarga cancelada/rechazada. Y el tope se
            // juzga antes de añadir: un chunk grande
            // pasaba el máximo entero en memoria antes
            // de cortarse, justo lo que esta clase evita
            // en LiveContainer (r53).
            guard !terminada else { return }
            if data.count > maximo - datos.count {
                terminar(session, con: .failure(ErrorKits.mensaje(
                    "La respuesta es demasiado grande: rechazada.")))
                return
            }
            datos.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if let error {
                terminar(session, con: .failure(error))
            } else if let respuesta {
                terminar(session, con: .success((datos, respuesta)))
            } else {
                terminar(session, con: .failure(ErrorKits.mensaje(
                    "La descarga no llegó entera.")))
            }
        }
    }

    static func descargarAcotado(_ peticion: URLRequest, maximo: Int,
                                 anfitriones: [String]? = nil,
                                 anfitrionDelJugador: String? = nil,
                                 puertoDelJugador: Int? = nil,
                                 soloRedSinCosteNiReducida: Bool = false)
        async throws -> (Data, URLResponse) {
        try await DescargaAcotada(
            maximo: maximo, anfitriones: anfitriones,
            anfitrionDelJugador: anfitrionDelJugador,
            puertoDelJugador: puertoDelJugador,
            soloRedSinCosteNiReducida:
                soloRedSinCosteNiReducida)
            .bajar(peticion)
    }

    private static func bajar(_ nombre: String, maximo: Int) async throws -> Data {
        guard let url = URL(string: base + nombre) else {
            throw ErrorKits.mensaje("Dirección de kits no válida.")
        }
        var peticion = URLRequest(url: url)
        peticion.timeoutInterval = 30
        let (datos, respuesta) = try await descargarAcotado(
            peticion, maximo: maximo, anfitriones: anfitriones)
        if let http = respuesta as? HTTPURLResponse {
            // Solo 200 es la lista/el kit
            // (r117-08.15), como en el feed: un
            // 204/206 se leía como documento y
            // moría por firma/huella.
            guard http.statusCode == 200 else {
                throw ErrorKits.mensaje(
                    FeedKits.ErrorFeed.textoHTTP(http.statusCode))
            }
            // Mismo host normalizado que la puerta de
            // redirecciones (r59): «GITHUB.COM.» pasaba
            // allí y esta comprobación final lo rechazaba.
            var hostFinal = Self.hostEnMinusculas(
                http.url?.host ?? "")
            while hostFinal.hasSuffix(".") {
                hostFinal.removeLast()
            }
            // Causa nombrada (r206-08.6): salir de
            // HTTPS en el propio GitHub salía como
            // «salió de GitHub».
            guard http.url?.scheme == "https" else {
                throw ErrorKits.mensaje(
                    "La descarga salió de HTTPS: rechazada.")
            }
            guard anfitriones.contains(hostFinal) else {
                throw ErrorKits.mensaje(
                    "La descarga salió de GitHub: rechazada.")
            }
        }
        return datos
    }

    /// Datos y su firma: la firma se guarda con la lista
    /// para reverificarla al leerla de disco.
    private static func bajarFirmado(_ nombre: String,
                                     maximo: Int) async throws
        -> (datos: Data, firma: Data) {
        let datos = try await bajar(nombre, maximo: maximo)
        let firma = try await bajar(nombre + ".sig", maximo: 4096)
        guard firmado(datos, firma: firma) else {
            throw ErrorKits.mensaje(
                "\(nombre) no está firmado con la clave de las releases.")
        }
        return (datos, firma)
    }

    // MARK: La receta (ModPort)

    struct Receta {
        let port: String
        var nombre = ""
        var coincide: [String] = []
        var filas: [[String]] = []   // filas tal cual, sin comentarios
        var nivelNecesario = 1
    }

    private static let filasNivel1: Set<String> = [
        "name", "match", "drop", "move", "text", "texture", "gamefile"]
    private static let filasNivel2: Set<String> = [
        "newtexture", "frame", "cup", "track", "pane", "textpane",
        "member", "menutext", "song"]

    /// La receta dentro de un kit, comprobada otra vez: solo
    /// `kit.tsv` y la receta de ese puerto, y kit.tsv dice lo que
    /// la lista dice.
    static func receta(de zip: Data, kit: Kit) throws -> Receta {
        guard totalDescomprimidoEnZip(zip, maximo: maxKit * 2),
              let entradas = try? ZipPnc.leer(
                  zip, maximoTotal: maxKit * 2) else {
            throw ErrorKits.mensaje("El kit no es un zip que esta app lea.")
        }
        let esperada = "dm/games/\(kit.titleID)/mod_ports/\(kit.port).tsv"
        var archivos: [String: Data] = [:]
        // Por índices (r202-08.3): el for
        // copiaba cada entrada (nombre y
        // Data retenidos) para juzgarla;
        // los datos salen del sitio.
        for indice in entradas.indices {
            guard entradas[indice].nombre == "kit.tsv"
                    || entradas[indice].nombre == esperada
            else {
                throw ErrorKits.mensaje(
                    "El kit trae más que su receta (\(entradas[indice].nombre)).")
            }
            guard entradas[indice].datos.count <= maxKit,
                  archivos[entradas[indice].nombre] == nil
            else {
                throw ErrorKits.mensaje("El kit está dañado.")
            }
            archivos[entradas[indice].nombre] =
                entradas[indice].datos
        }
        guard let kitTsv = archivos["kit.tsv"],
              let recetaDatos = archivos[esperada]
        else { throw ErrorKits.mensaje("Eso no es un mod kit.") }
        let textoKit = textoJavaUTF8(kitTsv)
        let textoReceta = textoJavaUTF8(recetaDatos)
        let quiere = "format\t1\nkind\tmod\ntitle_id\t\(kit.titleID)\n"
            + "port\t\(kit.port)\nversion\t\(kit.version)\n"
            + "needs\t\(kit.necesita)\n"
            + "file\t\(esperada)\t\(sha256Hex(recetaDatos))\n"
        guard textoKit == quiere else {
            throw ErrorKits.mensaje("El kit.tsv no es el de este kit.")
        }
        return try analizarReceta(textoReceta, port: kit.port)
    }

    /// ModPort.data del original, con el plegado
    /// APFS de r55 (ver plegadoAPFS): «romfs/x.nſo» y
    /// «romfs/ſkyline/…» son código en este sistema
    /// de archivos aunque el toLowerCase del original
    /// no los vea así en Android.
    static func esDatosPort(_ ruta: String) -> Bool {
        // ModPort.data: archivo del RomFS del juego,
        // nunca código (los plugins Skyline van en romfs/).
        guard ruta.hasPrefix("romfs/"),
              !ruta.utf8.contains(92) else { return false }
        // Trozo por byte 47 (r202-08.4):
        // hasSuffix buscaba la barra por
        // grafemas y dropLast copiaba la
        // ruta entera (casi 1 MiB por fila
        // move/gamefile); el byte 47 final
        // solo es «/» y el resto se juzga
        // en el sitio, como antes.
        let sinBarra: Substring =
            ruta.utf8.last == 47
            ? ruta[..<ruta.utf8.index(
                before: ruta.utf8.endIndex)]
            : ruta[...]
        // Componentes por índices, sin partir
        // (r149-08.5): una ruta de receta llena
        // de barras materializaba cientos de
        // miles de componentes para exigir que
        // ninguno fuera vacío, «.» o «..». Misma
        // semántica que el split sin omitir
        // vacíos sobre sinBarra.
        var inicioComponente = sinBarra.startIndex
        while true {
            let barra = sinBarra[inicioComponente...]
                .firstIndex(of: "/")
            let componente = sinBarra[
                inicioComponente..<(barra
                    ?? sinBarra.endIndex)]
            guard !componente.isEmpty,
                  componente != ".",
                  componente != ".."
            else { return false }
            guard let barra else { break }
            inicioComponente =
                sinBarra.index(after: barra)
        }
        // Sin barra final también al juzgar el sufijo
        // (r93): «romfs/evil.nro/» pasaba por datos
        // porque hasSuffix miraba la barra, y el plan
        // lo incluía como movimiento; al materializar
        // la ruta (URL/File normalizan la barra final)
        // el destino es el plugin .nro en romfs/.
        // Los componentes ya se juzgaban sin barra.
        // Sin plegar la ruta entera (r150-08.4):
        // un destino de casi 1 MiB se plegaba
        // con ICU por fila move/gamefile para
        // mirar prefijo, sufijo y terminadores.
        // Prefijo/sufijo plegan solo la cabeza/
        // cola que puede formarlos (r94/r95) y
        // la igualdad con «romfs/skyline» solo
        // puede darse si la ruta cabe en
        // 4 bytes por carácter plegado.
        // El «.*» de ModPort.data no cruza terminadores
        // de línea (U+0085/U+2028/U+2029 en una fila
        // de receta; \n no llega y \r se quita): un
        // destino «romfs/a\u{2028}b.nro» es datos
        // allí y aquí se rechazaba la receta entera
        // por hasSuffix (r52). El plegado no crea
        // ni quita esos terminadores.
        // Terminador perezoso y tope por
        // prefijo (r176-08.7): se escaneaba
        // el destino de casi 1 MiB entero
        // buscando terminadores y se contaba
        // entero para el tope de 52, también
        // en filas que el prefijo skyline ya
        // rechazaba o sin sufijo de código.
        let esSkyline = sinBarra.utf8.prefix(53).count <= 52
            && plegadoAPFS(String(sinBarra))
                == "romfs/skyline"
        return !esSkyline
            && !prefijoPlegadoAPFS(
                sinBarra, "romfs/skyline/")
            && (!algunSufijoPlegadoAPFS(
                    sinBarra,
                    [".nro", ".nso", ".npdm", ".nsp",
                     ".so", ".py", ".ips", ".elf",
                     ".dll"])
                || sinBarra.unicodeScalars.contains {
                    $0.value == 0x85 || $0.value == 0x2028
                        || $0.value == 0x2029
                })
    }

    /// Como `ModPort.parse` del original, entero: comentario
    /// desde el primer «#», campos recortados y sin «\r»
    /// (una receta CRLF dejaba el destino con «\r» y el
    /// plan no casaba ningún archivo), campos exactos por
    /// clase y sus formas, destino de datos de RomFS nunca
    /// código, y name/match obligatorios. Antes se aceptaba
    /// cualquier fila conocida con cualquier número de
    /// campos: un kit que el original rechaza al guardarlo
    /// aquí entraba y se anunciaba como kit en el iPhone.
    static func analizarReceta(_ texto: String, port: String) throws -> Receta {
        var receta = Receta(port: port)
        var filas = 0
        var menutext = 0
        func esDatos(_ ruta: String) -> Bool {
            esDatosPort(ruta)
        }
        // Sin regex por fila (r93): casa compilaba el
        // patrón en cada campo de cada fila (20.000)
        // y track/textpane concatenaban campos para
        // juzgarlos; clases ASCII por bytes, abajo.
        // Líneas físicas, no split(separator: "\n"):
        // no corta en CRLF (un solo Character) y una
        // receta CRLF entera era una sola «línea» con
        // saltos dentro de los campos, que se rechazaba
        // aunque el comentario de arriba dijera que el
        // \r se quitaba. Y no .newlines: un U+2028 en
        // un texto de la receta la partía (r45).
        // Trozos sin copiar (r93): lineasFisicas
        // copiaba cada línea de la receta (20.000) y
        // el replacingOccurrences de «\r» la
        // re-escaneaba ya normalizada; el recorte de
        // vacío copiaba la línea entera otra vez.
        for lineaCruda in trozosFisicos(texto) {
            var linea = lineaCruda
            if let corte = linea.firstIndex(of: "#") {
                linea = linea[..<corte]
            }
            // trim() de Java, como ModPort.parse: una
            // línea de solo NBSP no es blanco allí (es una
            // fila desconocida) y una de solo U+0001 sí.
            if recorteJavaVacio(linea) {
                continue
            }
            // Topes como en la lista firmada: 1 MiB de filas
            // mínimas se guardaban enteras en la receta, y
            // el error enseñaba la línea entera en el aviso.
            filas += 1
            guard filas <= 20_000 else {
                throw ErrorKits.mensaje("La receta trae demasiadas filas.")
            }
            // Sin tope por campo, como ModPort.parse: el kit
            // entero ya viene acotado a 1 MiB y un texto de
            // receta de más de 512 caracteres hacía que el
            // kit no se guardara nunca.
            // Campos recortados con trim() de Java: con
            // U+0001 delante de la clase el original la
            // lee y aquí era fila desconocida; con NBSP
            // delante, al revés.
            // Clase antes de partir (r150-08.3):
            // una fila desconocida de casi 1 MiB
            // se partía y copiaba campo a campo
            // para rechazarla por su clase. La
            // clase conocida más larga tiene 10
            // caracteres («newtexture»); el primer
            // campo recortado en trozo dice lo
            // mismo sin copiar el resto.
            let primeraClase = recortarJavaTrozo(linea[
                ..<(linea.firstIndex(of: "\t")
                    ?? linea.endIndex)])
            // Tope por prefijo antes de copiar
            // (r176-08.5): la clase de una fila
            // de casi 1 MiB se copiaba a String
            // y se contaba entera para
            // rechazarla por pasar de 10.
            guard primeraClase.utf8.prefix(11).count <= 10
            else {
                throw ErrorKits.mensaje(
                    "Fila de receta que esta app no conoce: "
                    + textoSeguroAcotado(
                        // Prefijo suficiente
                        // (r182-08.4, como el
                        // nombre de mod de
                        // r181): la fila de casi
                        // 1 MiB se copiaba entera
                        // para enseñar 128.
                        String(decoding:
                            recortarJavaTrozo(linea)
                                .utf8.prefix(256),
                               as: UTF8.self),
                        maximo: 128))
            }
            // Clase copiada una vez
            // (r162-08.4): se copiaba a String
            // para cada conjunto por fila de
            // receta (hasta 20 000).
            let claseTexto = String(primeraClase)
            // Nivel una vez (r196-08.10):
            // filasNivel2 se hasheaba al
            // juzgar la clase y otra vez al
            // cerrar la fila (20 000).
            let esNivel2 =
                filasNivel2.contains(claseTexto)
            guard esNivel2
                    || filasNivel1.contains(claseTexto)
            else {
                throw ErrorKits.mensaje(
                    "Fila de receta que esta app no conoce: "
                    + textoSeguroAcotado(
                        // Prefijo suficiente
                        // (r182-08.4, como el
                        // nombre de mod de
                        // r181): la fila de casi
                        // 1 MiB se copiaba entera
                        // para enseñar 128.
                        String(decoding:
                            recortarJavaTrozo(linea)
                                .utf8.prefix(256),
                               as: UTF8.self),
                        maximo: 128))
            }
            // maxSplits (r66): la fila más ancha es
            // textpane con 11; con más, c.count da 12 y
            // se rechaza igual sin materializarlos.
            // Cuenta antes de copiar (r178-08.3):
            // los campos se copiaban recortados a
            // String (hasta 1 MiB de fila) también
            // en la fila que luego se rechazaba
            // por traer campos de más o de menos.
            let trozos = linea.split(
                separator: "\t", maxSplits: 11,
                omittingEmptySubsequences: false)
            let clase = claseTexto
            let quiere: Int
            switch clase {
            case "move", "gamefile", "member", "menutext":
                quiere = 3
            case "pane":
                quiere = 4
            case "text", "texture", "track":
                quiere = 5
            case "newtexture", "frame", "song":
                quiere = 6
            case "cup":
                quiere = 7
            case "textpane":
                quiere = trozos.count == 11
                    && recortarJavaTrozo(trozos[10])
                        == "left" ? 11 : 10
            default:
                quiere = 2
            }
            guard trozos.count == quiere else {
                throw ErrorKits.mensaje(
                    "Fila de receta imposible: "
                    + textoSeguroAcotado(
                        // Prefijo suficiente
                        // (r182-08.4, como el
                        // nombre de mod de
                        // r181): la fila de casi
                        // 1 MiB se copiaba entera
                        // para enseñar 128.
                        String(decoding:
                            recortarJavaTrozo(linea)
                                .utf8.prefix(256),
                               as: UTF8.self),
                        maximo: 128))
            }
            let c = trozos.map {
                String(recortarJavaTrozo($0))
            }
            guard c.count == quiere, !c[1].isEmpty,
                  !c[1].contains(".."),
                  clase == "text" || !c[quiere - 1].isEmpty,
                  clase != "song"
                    || (esPalabraASCII(c[1], minimo: 1, maximo: 31)
                        && (c[2] == "A" || c[2] == "B")
                        && (c[3] == "N" || c[3] == "F")
                        && !c[4].isEmpty),
                  clase != "frame"
                    || esDigitosASCII(c[4], minimo: 1,
                                      maximo: 4),
                  clase != "track"
                    || (esPalabraASCII(c[1], minimo: 1,
                                       maximo: 31)
                        && esPalabraASCII(c[4], minimo: 1,
                                          maximo: 31)),
                  clase != "menutext"
                    || (esPalabraASCII(c[1], minimo: 1,
                                       maximo: 23)
                        && esDigitosASCII(c[2], minimo: 1,
                                          maximo: 9)),
                  clase != "textpane"
                    || (esDecimalReceta(c[6], conSigno: true)
                        && esDecimalReceta(c[7],
                                           conSigno: true)
                        && esDecimalReceta(c[8],
                                           conSigno: false))
            else {
                throw ErrorKits.mensaje(
                    "Fila de receta imposible: "
                    + textoSeguroAcotado(
                        // Prefijo suficiente
                        // (r182-08.4, como el
                        // nombre de mod de
                        // r181): la fila de casi
                        // 1 MiB se copiaba entera
                        // para enseñar 128.
                        String(decoding:
                            recortarJavaTrozo(linea)
                                .utf8.prefix(256),
                               as: UTF8.self),
                        maximo: 128))
            }
            let destino: String? =
                clase == "move" || clase == "gamefile"
                ? c[2]
                : clase == "text" || clase == "texture"
                    ? c[1] : nil
            if let destino, !esDatos(destino) {
                throw ErrorKits.mensaje(
                    "La receta escribe fuera del RomFS del juego: "
                    + textoSeguroAcotado(destino,
                                         maximo: 128))
            }
            if esNivel2 { receta.nivelNecesario = 2 }
            if clase == "name" { receta.nombre = c[1] }
            if clase == "match" { receta.coincide.append(c[1]) }
            if clase == "menutext" {
                menutext += 1
                guard menutext <= 1 else {
                    throw ErrorKits.mensaje(
                        "La receta trae dos filas menutext.")
                }
            }
            receta.filas.append(c)
        }
        guard !receta.nombre.isEmpty else {
            throw ErrorKits.mensaje("La receta no trae fila name.")
        }
        guard !receta.coincide.isEmpty else {
            throw ErrorKits.mensaje("La receta no trae fila match.")
        }
        // Cup/track se nombran entre sí, como el original:
        // una copa sin su track (o un track en ninguna
        // copa) es una receta que no se puede aplicar.
        var carpetas = Set<String>()
        // Nombres e índices en una pasada
        // (r162-08.3): filter copiaba cada
        // fila track (hasta 20 000 filas) y
        // map volvía a recorrerlas para el
        // conjunto. Con conjunto: buscar
        // cada hueco de copa en todas las
        // filas track era cuadrático en una
        // receta de miles de filas (el tope
        // es 20.000).
        var nombresTrack = Set<String>()
        var indicesTrack: [Int] = []
        // Por índices (r196-08.5):
        // enumerated/for copiaban cada
        // fila (array de campos) de la
        // receta, hasta 20 000, para
        // leer su clase y un campo.
        for indice in receta.filas.indices
        where receta.filas[indice].first == "track" {
            nombresTrack.insert(
                receta.filas[indice][1])
            indicesTrack.append(indice)
        }
        for indiceCopa in receta.filas.indices
        where receta.filas[indiceCopa].first == "cup" {
            for i in 3..<7 {
                guard carpetas.insert(
                        receta.filas[indiceCopa][i])
                        .inserted,
                      nombresTrack.contains(
                        receta.filas[indiceCopa][i])
                else {
                    throw ErrorKits.mensaje(
                        "La copa "
                        + textoSeguroAcotado(
                            receta.filas[indiceCopa][1],
                            maximo: 64)
                        + " no tiene "
                        + "su fila track o la repite.")
                }
            }
        }
        var tracksVistos = Set<String>()
        for indiceTrack in indicesTrack {
            guard carpetas.contains(
                    receta.filas[indiceTrack][1]),
                  tracksVistos.insert(
                    receta.filas[indiceTrack][1])
                    .inserted
            else {
                throw ErrorKits.mensaje(
                    "El track "
                    + textoSeguroAcotado(
                        receta.filas[indiceTrack][1],
                        maximo: 64)
                    + " no está en "
                    + "ninguna copa o tiene dos filas.")
            }
        }
        return receta
    }

    /// El plan de archivos de la receta sobre los nombres del mod:
    /// qué va a dónde y qué queda fuera. Las filas que editan
    /// archivos del juego (text/texture/pane/…) se cuentan y se
    /// declaran: aplicarlas necesita la RomFS del juego.
    struct Plan {
        var movimientos: [(de: String, a: String)] = []
        var quedanFuera: [String] = []
        var edicionesDelJuego = 0
    }

    static func plan(receta: Receta, archivosDelMod: [String]) -> Plan {
        var plan = Plan()
        var movidos: Set<String> = []
        // Patrones compilados una vez (r93): cada
        // patronCoincide re-tokenizaba el patrón y
        // re-copiaba la ruta a escalares por pareja
        // patrón×archivo (20.000 filas drop ×
        // 200.000 nombres), con dos arrays DP nuevos
        // por pieza y pareja.
        var patronesFuera: [PatronGlob] = []
        // Clave por escalares, no String: la
        // igualdad canónica fundiría «é» compuesta
        // y descompuesta, que el glob distingue.
        var patronesVistos: Set<[UInt32]> = []
        var literalesFuera: Set<String> = []
        // Por índices (r203-08.1): el for
        // copiaba cada fila de la receta
        // (hasta 20 000) para juzgarla.
        for indiceFila in receta.filas.indices
        where receta.filas[indiceFila].first == "drop"
            && receta.filas[indiceFila].count >= 2 {
            // Literal solo ASCII al conjunto: la
            // igualdad de String es canónica y un
            // patrón «é» casaría en el conjunto con
            // la ruta descompuesta, que el glob por
            // escalares no casa.
            if receta.filas[indiceFila][1].contains("*")
                || !receta.filas[indiceFila][1].utf8.allSatisfy({ $0 < 0x80 }) {
                // Sin duplicados (r147-08.6): el
                // mismo patrón repetido en miles de
                // filas drop se probaba contra cada
                // archivo; contains(algún patrón)
                // dice lo mismo con uno.
                if patronesVistos.insert(
                    receta.filas[indiceFila][1].unicodeScalars
                        .map { $0.value }).inserted {
                    patronesFuera.append(
                        compilarGlob(receta.filas[indiceFila][1]))
                }
            } else {
                literalesFuera.insert(receta.filas[indiceFila][1])
            }
        }
        // Índice por ancestro para move de carpeta
        // (r93): cada fila move recorría todos los
        // nombres (20.000 × 200.000 hasPrefix). Con
        // pocas filas el escaneo es más barato que
        // indexar; con muchas, candidatos por su
        // prefijo ancestro exacto, en orden original
        // y con el mismo hasPrefix de veredicto. Si
        // los ancestros explotan (rutas hondísimas)
        // se vuelve al escaneo, sin retener millones
        // de referencias.
        var movesCarpeta = 0
        var hayMoveLiteral = false
        // Por índices (r203-08.2): el for
        // copiaba cada fila de la receta
        // (hasta 20 000) para contarla.
        for indiceFila in receta.filas.indices
        where receta.filas[indiceFila].first == "move"
            && receta.filas[indiceFila].count >= 3 {
            if receta.filas[indiceFila][1]
                .hasSuffix("/") {
                movesCarpeta += 1
            } else {
                hayMoveLiteral = true
            }
        }
        // Conjunto solo si hay move
        // literal (r182-08.3): se
        // hasheaban hasta 200 000
        // nombres aunque ningún move lo
        // usara. Mismo plan.
        let archivosSet: Set<String> = hayMoveLiteral
            ? Set(archivosDelMod) : []
        var porAncestro: [Substring: [Int]]? = nil
        if movesCarpeta >= 16 {
            var indice: [Substring: [Int]] = [:]
            var entradas = 0
            var explotado = false
            // Por índices (r203-08.4):
            // enumerated copiaba cada nombre
            // (hasta 200 000) para indexarlo.
            for i in archivosDelMod.indices {
                var desde = archivosDelMod[i].startIndex
                while let barra = archivosDelMod[i][desde...]
                    .firstIndex(of: "/") {
                    let ancestro = archivosDelMod[i][
                        ..<archivosDelMod[i].index(after: barra)]
                    indice[ancestro, default: []].append(i)
                    entradas += 1
                    if entradas > 2_000_000 {
                        explotado = true
                        break
                    }
                    desde = archivosDelMod[i].index(after: barra)
                }
                if explotado { break }
            }
            if !explotado { porAncestro = indice }
        }
        // Por índices (r203-08.3): el for
        // copiaba cada fila de la receta
        // (hasta 20 000) para despacharla;
        // de/a solo se copian si es move.
        for indiceFila in receta.filas.indices {
            switch receta.filas[indiceFila].first {
            case "move"
            where receta.filas[indiceFila].count >= 3:
                let de = receta.filas[indiceFila][1]
                let a = receta.filas[indiceFila][2]
                // El destino FINAL también es datos, como
                // el data(to) de ModPort.plan: mover una
                // carpeta a «romfs/» colocaba su
                // skyline/plugins/*.nro (o un .nſo) como
                // datos, porque al analizar solo se juzga
                // «a» a secas (r55).
                if de.hasSuffix("/") {
                    // Candidatos sin
                    // materializar
                    // (r182-08.3): con menos
                    // de 16 moves de carpeta
                    // cada uno construía el
                    // array de índices entero
                    // (200 000). Se recorre
                    // por posición sobre la
                    // lista del ancestro o
                    // sobre los índices.
                    // Con índice, ausente es
                    // lista vacía, no escaneo.
                    let lista: [Int]? = porAncestro
                        .map {
                            $0[de[de.startIndex
                                ..<de.endIndex]] ?? []
                        }
                    let cantidad = lista?.count
                        ?? archivosDelMod.count
                    // Largo de «de» una vez
                    // (r183-08.4): de.count
                    // recontaba sus grafemas por
                    // candidato (hasta 200 000).
                    // Mismo destino.
                    let largoDe = de.count
                    for posicion in 0..<cantidad {
                        let i = lista?[posicion]
                            ?? posicion
                        guard archivosDelMod[i]
                                .hasPrefix(de)
                        else { continue }
                        let destino = a + String(
                            archivosDelMod[i]
                                .dropFirst(largoDe))
                        if esDatosPort(destino) {
                            plan.movimientos.append(
                                (archivosDelMod[i],
                                 destino))
                        }
                        movidos.insert(archivosDelMod[i])
                    }
                } else if archivosSet.contains(de) {
                    if esDatosPort(a) {
                        plan.movimientos.append((de, a))
                    }
                    movidos.insert(de)
                }
            case "text", "texture", "newtexture", "frame", "pane",
                 "textpane", "member", "menutext", "song", "cup",
                 "track", "gamefile":
                plan.edicionesDelJuego += 1
            default:
                break
            }
        }
        // Sin hashear si nada se movió
        // (r183-08.4): movidos vacío
        // hasheaba cada nombre (hasta
        // 200 000) para decir que no
        // está. Mismo quedanFuera.
        // Por índices (r203-08.4): el for
        // copiaba cada nombre (hasta
        // 200 000) para juzgarlo; la copia
        // solo entra si queda fuera.
        for indiceArchivo in archivosDelMod.indices
        where movidos.isEmpty
            || !movidos.contains(
                archivosDelMod[indiceArchivo]) {
            // Sin hashear si no hay
            // literales (r184-08.5), como
            // movidos vacío de r183-08.4:
            // cada nombre (hasta 200 000)
            // se hasheaba contra el
            // conjunto vacío. Mismo plan.
            if !literalesFuera.isEmpty,
               literalesFuera.contains(
                   archivosDelMod[indiceArchivo]) {
                plan.quedanFuera.append(
                    archivosDelMod[indiceArchivo])
                continue
            }
            if patronesFuera.isEmpty { continue }
            let escalares = Array(
                archivosDelMod[indiceArchivo]
                    .unicodeScalars)
            if patronesFuera.contains(where: {
                coincideGlob($0, con: escalares)
            }) {
                plan.quedanFuera.append(
                    archivosDelMod[indiceArchivo])
            }
        }
        return plan
    }

    /// Glob como `ModPort.glob` del original: «**» en
    /// cualquier posición es «.*» (cruza partes, también
    /// en «**.txt» o «a**b», y «**/x» exige la barra: no
    /// casa «x» ni «a/**/b» casa «a/b») y «*» es «[^/]*».
    /// Antes «**» solo valía como parte entera y casaba
    /// cero partes: un drop «romfs/**.bin» no dejaba
    /// fuera lo que el original deja fuera. El «.» de
    /// Java no casa saltos de línea.
    struct PatronGlob {
        enum Pieza { case literal(UnicodeScalar), estrella, doble }
        var piezas: [Pieza] = []
        var literales = 0
        // Prefijo/sufijo literales obligatorios
        // (r147-08.6): prefiltro exacto antes de
        // la DP, que se pagaba por pareja
        // patrón×archivo aunque el primer literal
        // ya no casara.
        var prefijo: [UnicodeScalar] = []
        var sufijo: [UnicodeScalar] = []
    }

    static func compilarGlob(_ patron: String) -> PatronGlob {
        // Piezas con las rachas de estrellas colapsadas
        // como las tokeniza el original por parejas:
        // «**» es «.*» y la estrella que sobra en una
        // racha impar ≥3 es «[^/]*» detrás («***» =
        // «.*[^/]*»): ese «[^/]*» sí cruza saltos de
        // línea y el «.» de «.*» no, así que colapsar
        // «***» a solo «.*» dejaba fuera rutas con
        // salto que el original casa. «.*.*» es «.*» y
        // «[^/]*[^/]*» es «[^/]*». Sin colapsar, un
        // patrón de miles de estrellas era DP cuadrática
        // contra cada ruta del mod.
        var salida = PatronGlob()
        let escalares = Array(patron.unicodeScalars)
        var i = 0
        while i < escalares.count {
            if escalares[i] == "*" {
                var racha = 0
                while i < escalares.count, escalares[i] == "*" {
                    racha += 1
                    i += 1
                }
                if racha == 1 {
                    salida.piezas.append(.estrella)
                } else {
                    salida.piezas.append(.doble)
                    if racha % 2 == 1 {
                        salida.piezas.append(.estrella)
                    }
                }
            } else {
                salida.piezas.append(.literal(escalares[i]))
                salida.literales += 1
                i += 1
            }
        }
        // Prefijo hasta la primera estrella y
        // sufijo desde la última (r147-08.6).
        for pieza in salida.piezas {
            guard case .literal(let escalar) = pieza
            else { break }
            salida.prefijo.append(escalar)
        }
        for pieza in salida.piezas.reversed() {
            guard case .literal(let escalar) = pieza
            else { break }
            salida.sufijo.append(escalar)
        }
        salida.sufijo.reverse()
        return salida
    }

    static func coincideGlob(_ patron: PatronGlob,
                             con r: [UnicodeScalar]) -> Bool {
        // Cada literal casa un escalar de la ruta: más
        // literales que ruta no casa nunca, y acota la DP
        // de un patrón enorme contra rutas reales.
        guard patron.literales <= r.count else { return false }
        // Prefijo/sufijo obligatorios (r147-08.6):
        // el glob casa la ruta entera, así que sin
        // ellos no casa; probarlos es lineal en su
        // longitud y ahorra la DP entera en la
        // mayoría de parejas patrón×archivo.
        if !patron.prefijo.isEmpty,
           !r.starts(with: patron.prefijo) {
            return false
        }
        // Sufijo sin array (r183-08.5):
        // Array(r.suffix) asignaba por
        // pareja patrón×archivo.
        // Comparación elemento a
        // elemento; mismo veredicto.
        if !patron.sufijo.isEmpty {
            guard r.count >= patron.sufijo.count
            else { return false }
            let desde = r.count - patron.sufijo.count
            for (desplazamiento, escalar)
            in patron.sufijo.enumerated()
            where r[desde + desplazamiento]
                != escalar {
                return false
            }
        }
        // DP iterativa por piezas y escalares: la
        // recursión con varios «**» era exponencial.
        // Dos filas reutilizadas (r93), no dos arrays
        // nuevos por pieza.
        var previa = [Bool](repeating: false, count: r.count + 1)
        var actual = [Bool](repeating: false, count: r.count + 1)
        previa[0] = true
        for pieza in patron.piezas {
            for j in actual.indices { actual[j] = false }
            switch pieza {
            case .literal(let escalar):
                if r.count >= 1 {
                    for j in 1...r.count {
                        actual[j] = previa[j - 1]
                            && r[j - 1] == escalar
                    }
                }
            case .estrella:
                actual[0] = previa[0]
                if r.count >= 1 {
                    for j in 1...r.count {
                        actual[j] = previa[j]
                            || (actual[j - 1] && r[j - 1] != "/")
                    }
                }
            case .doble:
                actual[0] = previa[0]
                if r.count >= 1 {
                    for j in 1...r.count {
                        let c = r[j - 1]
                        actual[j] = previa[j]
                            || (actual[j - 1]
                                && c != "\n" && c != "\r"
                                && c.value != 0x85
                                && c.value != 0x2028
                                && c.value != 0x2029)
                    }
                }
            }
            swap(&previa, &actual)
        }
        return previa[r.count]
    }

    static func patronCoincide(_ patron: String, con ruta: String) -> Bool {
        coincideGlob(compilarGlob(patron),
                     con: Array(ruta.unicodeScalars))
    }

    // MARK: Catálogo «Get mods» (ModCatalog)

    struct EstadoCatalogo: Equatable {
        let mod: String
        let juego: String
        let estado: String   // works / broken / port / build / untested
        let fecha: String
        let dispositivo: String
        let dice: String
        let por: String?
    }

    struct EntradaCatalogo: Identifiable, Equatable {
        let titleID: String
        let id: String
        var nombre = ""
        var por = ""
        // ModCatalog guarda name/by como String nullable
        // y exige que la fila exista, no que valga algo:
        // una fila «name» con valor vacío entra en el
        // original y aquí la guarda de no-vacío la
        // dejaba fuera entera.
        var tieneNombre = false
        var tienePor = false
        var sitio: String?
        var licencia: String?
        var kit: String?
        var paginaDescarga: String?
        var estados: [EstadoCatalogo] = []
        var clave: String { "\(titleID)/\(id)" }

        func estado(en versionJuego: String?) -> EstadoCatalogo? {
            guard let versionJuego else { return nil }
            // KitNotes.compare, como ModCatalog: un
            // «01.0.0» es lo más viejo, no un empate.
            // Una pasada (r164-08.7): filter
            // copiaba los estados de la versión
            // antes del max; reemplazar solo si
            // el candidato es mayor da el mismo
            // máximo, empates incluidos.
            var mejor: EstadoCatalogo?
            for estado in estados
            where estado.juego == versionJuego {
                if let actual = mejor,
                   ModKits.compararVersionesKit(
                       actual.mod, estado.mod) >= 0 {
                    continue
                }
                mejor = estado
            }
            return mejor
        }
    }

    static func httpsValida(_ texto: String) -> Bool {
        // Sin tope, un campo de catálogo de hasta 1 MiB
        // (la lista no capa campos) pasaba por la regex y
        // quedaba guardado como página en cada refresco
        // del catálogo; una URL de descarga real no pasa
        // de esto.
        // El \s de Java es solo [ \t\n\x0B\f\r]: el de
        // ICU también excluye NBSP y los Zs (queda, lado
        // seguro) pero además U+0085/U+2028/U+2029, que el
        // original acepta en la ruta y aquí tumbaban la
        // entrada entera del catálogo.
        // Sin regex (r93): se compilaba por fila
        // site/source del catálogo (20.000 filas) y
        // las etiquetas del host se copiaban a
        // [String] para juzgarlas. Mismo patrón:
        // https://[a-z0-9.-]+\.[a-z]{2,}(/ruta)? con
        // la ruta sin espacios/Zs/@ de arriba.
        guard texto.utf8.prefix(8193).count <= 8192,
              texto.hasPrefix("https://") else { return false }
        let resto = texto.dropFirst(8)
        var host: Substring
        if let barra = resto.firstIndex(of: "/") {
            host = resto[..<barra]
            for escalar in resto[barra...].unicodeScalars {
                switch escalar.value {
                case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D,
                     0xA0, 0x1680, 0x2000...0x200A,
                     0x202F, 0x205F, 0x3000, 0x40,
                     // Controles/bidi/barra invertida
                     // en la ruta tampoco
                     // (r124-08.18): el navegador
                     // los reinterpreta o disfrazan
                     // la página que se abre.
                     0x00...0x1F, 0x7F...0x9F, 0x5C,
                     0x202A...0x202E, 0x2066...0x2069,
                     0x200E, 0x200F, 0x061C,
                     // < > " ^ ` { | } tampoco
                     // (r126-08.13), gemelo de
                     // r124-08.18: no son válidos en
                     // una URL y el navegador los
                     // codifica o reinterpreta al
                     // abrir «Obtener».
                     0x3C, 0x3E, 0x22, 0x5E, 0x60,
                     0x7B, 0x7C, 0x7D,
                     // [ y ] tampoco (r127-08.13),
                     // gemelo de r126-08.13: fuera de
                     // un literal IP en el anfitrión
                     // no son válidos en la ruta.
                     0x5B, 0x5D,
                     // Invisibles tampoco
                     // (r128-08.13), gemelo de
                     // r127-08.13: disfrazan la
                     // página que «Obtener» abre.
                     0x200B...0x200D, 0x2060, 0xFEFF,
                     0x00AD, 0xFE00...0xFE0F,
                     // Los invisibles que faltaban
                     // (r129-08.17), gemelo de
                     // r128-08.13: unidor de
                     // grafemas, rellenos hangul,
                     // selectores mongoles y de
                     // variación suplementarios,
                     // caracteres de etiqueta y
                     // formato obsoleto disfrazan
                     // igual la página.
                     0x034F, 0x115F, 0x1160,
                     0x17B4, 0x17B5,
                     0x180B...0x180F,
                     0x206A...0x206F, 0x3164,
                     0xFFA0, 0xE0001,
                     0xE0020...0xE007F,
                     0xE0100...0xE01EF:
                    return false
                default:
                    break
                }
            }
            // Porcentaje inválido en la ruta
            // (r125-08.14): «%zz»/«%2» al final
            // casaba y el navegador lo reinterpretaba
            // como otra página al abrir «Obtener».
            // Sin copiar la ruta a [UInt8]
            // (r149-08.4): máquina de estados
            // sobre utf8, tras «%» dos hex.
            var faltanHex = 0
            for byte in resto[barra...].utf8 {
                if faltanHex > 0 {
                    guard (48...57).contains(byte)
                        || (65...70).contains(byte)
                        || (97...102).contains(byte)
                    else { return false }
                    faltanHex -= 1
                } else if byte == 0x25 {  // %
                    faltanHex = 2
                }
            }
            guard faltanHex == 0 else { return false }
        } else {
            host = resto
        }
        // Puerto válido (r127-08.20):
        // «https://example.com:8443/mod» es una
        // página HTTPS pública y el «:» caía fuera
        // de la clase del anfitrión, tumbando la
        // entrada. Un solo «:», dígitos y
        // 1...65535; el resto se juzga como host.
        if let dosPuntos = host.firstIndex(of: ":") {
            // Sin partir por cada «:» (r149-08.4):
            // miles de dos puntos materializaban
            // miles de partes antes de exigir dos.
            // Un segundo «:» en el resto invalida,
            // como el conteo de partes.
            let puertoTexto = host[
                host.index(after: dosPuntos)...]
            guard !puertoTexto.contains(":"),
                  !puertoTexto.isEmpty,
                  puertoTexto.utf8.prefix(6).count <= 5,
                  puertoTexto.utf8.allSatisfy({
                      (48...57).contains($0)
                  }),
                  let puerto = Int(puertoTexto),
                  (1...65535).contains(puerto)
            else { return false }
            host = host[..<dosPuntos]
        }
        // Puntos finales del host (r126-08.16),
        // como la puerta pública (r110-08.12):
        // «example.com./mod» es el mismo anfitrión
        // y aquí la etiqueta vacía final tumbaba
        // la entrada del catálogo.
        var hostSinPunto = host
        while hostSinPunto.hasSuffix(".") {
            hostSinPunto.removeLast()
        }
        host = hostSinPunto
        // Tope tras quitar los puntos finales y
        // antes de bajar a minúsculas
        // (r149-08.4): un host de ~8 000 se
        // copiaba entero en el map de abajo
        // antes del guard de 253 de r148-08.1.
        // Con muchos puntos finales sigue
        // valiendo si lo que queda cabe.
        guard host.utf8.prefix(254).count <= 253 else {
            return false
        }
        // Anfitrión en mayúsculas también
        // (r128-08.16), gemelo del puerto de
        // r127-08.20: «EXAMPLE.COM» no distingue
        // caso y la puerta de descargas lo
        // acepta. Solo ASCII a minúscula, para
        // no mapear letras Unicode a ASCII.
        // Sin map si ya va en minúsculas
        // (r164-08.8): el map y el String
        // copiaban el host (hasta 253) por
        // fila site/source del catálogo
        // (20 000) también sin ninguna
        // mayúscula ASCII, que es lo normal.
        if host.utf8.contains(where: {
            (65...90).contains($0)
        }) {
            host = Substring(String(
                decoding: host.utf8.map {
                    (65...90).contains($0) ? $0 + 32 : $0
                }, as: UTF8.self))
        }
        // [a-z0-9.-]+\.[a-z]{2,}: todo el host en la
        // clase, un punto que no sea el primero y la
        // última etiqueta solo letras, de 2 en adelante.
        // Clase y último punto en una pasada
        // (r179-08.9): allSatisfy y lastIndex
        // recorrían el host dos veces, el TLD
        // se contaba entero para exigir 2 y
        // las etiquetas se rejuzgaban en
        // cuatro allSatisfy/contains, por fila
        // site/source del catálogo (20 000).
        // Mismos veredictos abajo.
        var ultimoPunto: String.Index? = nil
        for indice in host.indices {
            let caracter = host[indice]
            guard caracter.isASCII,
                  let b = caracter.asciiValue,
                  (97...122).contains(b)
                      || (48...57).contains(b)
                      || b == 46 || b == 45
            else { return false }
            if b == 46 { ultimoPunto = indice }
        }
        guard let ultimoPunto,
              ultimoPunto > host.startIndex
        else { return false }
        let tld = host[host.index(after: ultimoPunto)...]
        // TLD punycode válido sí, etiqueta xn--
        // imposible no (r125-08.13), gemelo de la
        // puerta pública: «example.xn--p1ai»
        // caía aquí y «xn--a.example.com»
        // (decodifica a U+0080) pasaba.
        guard tld.utf8.prefix(2).count >= 2,
              tld.utf8.allSatisfy({ (97...122).contains($0) })
                  || DescargaAcotada
                      .tldPunycodeValido(String(tld))
        else { return false }
        // La página se abre en el navegador al tocar
        // «Obtener»: «https://router.lan/» o
        // «https://nas.home/» casaban la regex y
        // mandaban al aparato de la LAN que el DNS
        // local resuelva, el gemelo en el catálogo
        // de la puerta de anfitrión público de
        // DescargaAcotada (r85/r86). Sufijos que no
        // son TLD públicos y host todo numérico o
        // hexadecimal (literal IP disfrazado), fuera.
        // Sin repetir el tope de 253
        // (r176-08.3): ya se juzgó arriba y
        // bajar a minúsculas ASCII no cambia
        // el largo; se recontaba el host dos
        // veces más por fila del catálogo.
        let etiquetas = host.split(
            separator: ".", omittingEmptySubsequences: false)
        // Raíces alternativas y etiquetas
        // imposibles como en la puerta pública
        // (r124-08.16): .eth/.crypto y una etiqueta
        // de más de 63 o con guion al borde casaban
        // aquí y no en descargas.
        guard etiquetas.count >= 2 else { return false }
        // El mismo conjunto que la puerta
        // pública (r147-08.2), no otra copia
        // de 172 sufijos con hasSuffix por
        // fila del catálogo: última etiqueta
        // en el conjunto.
        guard !DescargaAcotada.sufijosNoPublicos
            .contains(String(tld))
        else { return false }
        var todasNumericas = true
        for (posicion, etiqueta)
            in etiquetas.enumerated() {
            guard !etiqueta.isEmpty,
                  etiqueta.utf8.prefix(64).count <= 63,
                  !etiqueta.hasPrefix("-"),
                  !etiqueta.hasSuffix("-")
            else { return false }
            if !etiqueta.utf8.allSatisfy({
                (48...57).contains($0)
            }) {
                todasNumericas = false
            }
            // r125-08.13
            if posicion < etiquetas.count - 1,
               etiqueta.hasPrefix("xn--"),
               !DescargaAcotada.tldPunycodeValido(
                   String(etiqueta), esTLD: false) {
                return false
            }
            if etiqueta.hasPrefix("0x"),
               etiqueta.dropFirst(2).utf8.allSatisfy({
                   (48...57).contains($0)
                       || (97...102).contains($0)
               }) {
                return false
            }
        }
        return !todasNumericas
    }

    /// «[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}» por bytes.
    private static func esVersionTres(_ texto: String) -> Bool {
        // Tope antes de partir (r151-08.6):
        // lo válido más largo son 11 bytes
        // («999.999.999») y un campo de casi
        // 1 MiB sin puntos se escaneaba entero
        // en el split por fila status.
        guard texto.utf8.prefix(12).count <= 11 else {
            return false
        }
        // maxSplits (r149-08.5): un campo de la
        // lista de 1 MiB lleno de puntos
        // materializaba cientos de miles de
        // trozos antes de exigir tres. Con
        // maxSplits 3 hay tres trozos solo si
        // hay exactamente dos puntos, y cuatro
        // si hay más: mismo veredicto.
        let trozos = texto.split(
            separator: ".", maxSplits: 3,
            omittingEmptySubsequences: false)
        return trozos.count == 3 && trozos.allSatisfy {
            esDigitosASCII($0, minimo: 1, maximo: 3)
        }
    }

    /// Las entradas del catálogo de las filas de la lista; una mal
    /// formada deja fuera esa entrada y ninguna otra.
    /// Con `titulo`, solo se construyen las
    /// entradas de ese juego (r95): refrescar
    /// el catálogo de un juego construía las
    /// 5.000 entradas de todos —estados,
    /// textos, validación HTTPS— y filtraba
    /// después. El tope global de 5.000
    /// claves distintas se respeta igual:
    /// las claves de otros títulos se cuentan
    /// en `vistas` sin construir su entrada.
    /// Texto de catálogo saneado y sin blanco
    /// en los bordes (r259-08.2): un name/by/
    /// license de solo espacios no sanea a
    /// vacío, consumía el campo y la fila
    /// salía en blanco sin que la segunda
    /// válida la rescatara, contra r128/r129.
    /// En blanco visible (r266 05-1): blancos
    /// y U+2800/U+FFFC, que se pintan en
    /// blanco sin ser blanco (KitsPnk r120,
    /// r265 05-3); nombreVisibleSeguro ya
    /// volvio espacio los invisibles.
    static func enBlancoVisible(
        _ texto: String) -> Bool {
        texto.unicodeScalars.allSatisfy({
            CharacterSet.whitespacesAndNewlines
                .contains($0)
                || $0.value == 0x2800
                || $0.value == 0xFFFC
        })
    }

    private static func textoCatalogo(
        _ texto: String) -> String {
        let limpio = textoSeguroAcotado(
            texto, maximo: 128)
            .trimmingCharacters(
                in: .whitespacesAndNewlines)
        // r266 (05-1): solo U+2800/U+FFFC
        // consumia name/by/license y la
        // segunda valida no rescataba.
        return enBlancoVisible(limpio)
            ? "" : limpio
    }

    static func catalogo(de libro: Libro,
                         titulo: String? = nil)
        -> [EntradaCatalogo] {
        // Array + índice (r161-08.3): la
        // clave se hasheaba unas diez veces
        // por fila entry (hasta 20 000) entre
        // todas y malasPorCampo; ahora un
        // hash da el índice y el resto lee el
        // array. Mismo orden y veredictos.
        var lista: [EntradaCatalogo] = []
        var indicePorClave: [String: Int] = [:]
        // Malas por campo (r127-08.14, r127-08.15,
        // r127-08.16): una primera fila site/kit/
        // source inválida tumbaba la entrada aunque
        // después viniera la válida; con el motivo
        // por campo, la válida limpia solo el suyo
        // y otro campo malo sigue tumbándola.
        var malasPorCampo: [Set<String>] = []
        var vistas: Set<String> = []
        // Sin regex por fila (r93): hasta cinco se
        // compilaban por fila entry (20.000 en la
        // lista de 1 MiB) en cada refresco del
        // catálogo, y Array(c.dropFirst(4)) copiaba
        // los campos de cada fila.
        // Por índices (r201-08.9): el for
        // copiaba cada fila del libro
        // (array de campos, hasta 20 000
        // filas en 1 MiB) para leer sus
        // campos en el sitio.
        for indiceFila in libro.entradas.indices {
            guard libro.entradas[indiceFila].count >= 5, libro.entradas[indiceFila][0] == "entry",
                  esHexASCII(libro.entradas[indiceFila][1], minimo: 16, maximo: 16,
                             soloMayusculas: true),
                  esClaveLista(libro.entradas[indiceFila][2], maximo: 32,
                               conDigitosGuion: true)
            else { continue }
            let clave = "\(libro.entradas[indiceFila][1])/\(libro.entradas[indiceFila][2])"
            var indice = indicePorClave[clave]
            if indice == nil {
                if let titulo, libro.entradas[indiceFila][1] != titulo {
                    vistas.insert(clave)
                    continue
                }
                // Topes como en el feed: la lista admite
                // 1 MiB y miles de entradas (o un nombre de
                // MiB) colgaban «Obtener mods» al pintarla.
                // Con título manda el orden global de
                // claves distintas, como sin filtrar.
                let previas = titulo == nil
                    ? lista.count : vistas.count
                guard previas < 5000 else {
                    if titulo != nil { vistas.insert(clave) }
                    continue
                }
                indice = lista.count
                indicePorClave[clave] = indice
                lista.append(EntradaCatalogo(
                    titleID: libro.entradas[indiceFila][1], id: libro.entradas[indiceFila][2]))
                malasPorCampo.append([])
                if titulo != nil { vistas.insert(clave) }
            }
            guard let indice else { continue }
            // Primera fila manda (r124-08.20),
            // gemelo de source/page: una segunda
            // name/by/license pisaba la primera.
            // site/kit (r127-08.14, r127-08.15): la
            // primera válida manda y las siguientes
            // se ignoran, pero una inválida no
            // consume el campo: la válida de después
            // rescata la entrada.
            // name/by en blanco no consumen el
            // campo (r128-08.15): la segunda
            // válida rescata nombre/autor, como
            // site/kit/source en r127-08.14/15/16;
            // abajo solo pisa si lo guardado
            // sanea a vacío. license en blanco
            // tampoco consume el campo
            // (r129-08.16), gemelo de
            // r128-08.15: la primera no vacía
            // manda (r124-08.20) y la segunda
            // válida rescata la licencia.
            if libro.entradas[indiceFila][3] == "site",
               lista[indice].sitio != nil {
                continue
            }
            if libro.entradas[indiceFila][3] == "kit",
               lista[indice].kit != nil {
                continue
            }
            switch libro.entradas[indiceFila][3] {
            case "name":
                // Primera no vacía manda
                // (r128-08.15); una en blanco
                // marca tieneNombre (la fila
                // existe, como el original)
                // pero no bloquea la válida.
                if !(lista[indice].tieneNombre
                        && !lista[indice].nombre.isEmpty) {
                    lista[indice].nombre =
                        textoCatalogo(libro.entradas[indiceFila][4])
                }
                lista[indice].tieneNombre = true
            case "by":
                if !(lista[indice].tienePor
                        && !lista[indice].por.isEmpty) {
                    lista[indice].por =
                        textoCatalogo(libro.entradas[indiceFila][4])
                }
                lista[indice].tienePor = true
            case "site":
                if httpsValida(libro.entradas[indiceFila][4]) {
                    lista[indice].sitio = libro.entradas[indiceFila][4]
                    malasPorCampo[indice].remove("site")
                } else {
                    malasPorCampo[indice]
                        .insert("site")
                }
            case "license":
                // Primera no vacía manda
                // (r129-08.16), como name/by
                // en r128-08.15.
                if lista[indice].licencia?.isEmpty
                    ?? true {
                    lista[indice].licencia =
                        textoCatalogo(libro.entradas[indiceFila][4])
                }
            case "kit":
                if esClaveLista(libro.entradas[indiceFila][4], maximo: 32,
                                conDigitosGuion: true) {
                    lista[indice].kit = libro.entradas[indiceFila][4]
                    malasPorCampo[indice].remove("kit")
                } else {
                    malasPorCampo[indice]
                        .insert("kit")
                }
            case "source":
                // Solo se conoce «page»: la página de descarga del
                // mod, que abre el navegador. Otro tipo se salta.
                // Con página ya puesta, las siguientes
                // se ignoran (r125-08.15), gemelo de
                // r124-08.20: una segunda inválida
                // tumbaba la entrada entera.
                if libro.entradas[indiceFila][4] == "page",
                   lista[indice].paginaDescarga == nil {
                    if libro.entradas[indiceFila].count >= 6, httpsValida(libro.entradas[indiceFila][5]) {
                        // ModCatalog.source() es la primera
                        // fuente conocida; una segunda fila
                        // page pisaba la página que el
                        // original abre.
                        if lista[indice]
                            .paginaDescarga == nil {
                            lista[indice].paginaDescarga = libro.entradas[indiceFila][5]
                            // La página válida limpia
                            // el motivo de la primera
                            // inválida (r127-08.16).
                            malasPorCampo[indice]
                                .remove("source")
                        }
                    } else {
                        malasPorCampo[indice]
                            .insert("source")
                    }
                }
            case "status":
                if libro.entradas[indiceFila].count >= 10,
                   esVersionTres(libro.entradas[indiceFila][4]),
                   esVersionTres(libro.entradas[indiceFila][5]),
                   esFechaLista(libro.entradas[indiceFila][7]) {
                    // El estado válido limpia el
                    // motivo de un primer status
                    // inválido (r128-08.14),
                    // inverso de r126-08.15 y
                    // gemelo de r127-08.16; otro
                    // campo malo sigue tumbando
                    // la entrada.
                    malasPorCampo[indice].remove("status")
                    // Con los 64 estados llenos no
                    // se sanea ni se busca repetido
                    // (r150-08.6): el estado nuevo no
                    // entra igual y los campos de la
                    // fila podían pesar casi 1 MiB.
                    if lista[indice].estados.count < 64 {
                    // Estado repetido tal cual no
                    // cuenta dos veces (r125-08.16):
                    // 64 copias del mismo llenaban el
                    // tope y echaban los demás.
                    // Saneados una vez por fila
                    // (r148-08.4): la comparación de
                    // repetido los recalculaba por cada
                    // estado guardado (hasta 64) y otra
                    // vez al construir el estado.
                    // Sin blanco en los bordes
                    // (r260-08.3), como name/by/
                    // license en r259-08.2: un
                    // estado/dice/dispositivo de
                    // solo espacios salía en
                    // blanco («—    (   , fecha)»)
                    // y « works » no casaba con
                    // su texto en español.
                    let estadoSaneado = textoSeguroAcotado(
                        libro.entradas[indiceFila][6], maximo: 32)
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    let dispositivoSaneado =
                        textoSeguroAcotado(libro.entradas[indiceFila][8], maximo: 64)
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    let diceSaneado = textoSeguroAcotado(
                        libro.entradas[indiceFila][9], maximo: 512)
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    // r266 (05-1): estado/dispositivo/
                    // dice/por de solo U+2800/U+FFFC
                    // salian en blanco como los de
                    // solo espacios de r260-08.3.
                    let estadoVisible = enBlancoVisible(
                        estadoSaneado) ? "" : estadoSaneado
                    let dispositivoVisible =
                        enBlancoVisible(dispositivoSaneado)
                        ? "" : dispositivoSaneado
                    let diceVisible = enBlancoVisible(
                        diceSaneado) ? "" : diceSaneado
                    let porCrudo = libro.entradas[indiceFila].count > 10
                        ? textoSeguroAcotado(
                            libro.entradas[indiceFila][10], maximo: 128)
                            .trimmingCharacters(
                                in: .whitespacesAndNewlines)
                        : nil
                    let porSaneado = porCrudo.flatMap {
                        enBlancoVisible($0) ? nil : $0
                    }
                    let repetido = lista[indice].estados
                        .contains(where: {
                            $0.mod == libro.entradas[indiceFila][4]
                                && $0.juego == libro.entradas[indiceFila][5]
                                && $0.estado == estadoVisible
                                && $0.fecha == libro.entradas[indiceFila][7]
                                // La clave completa
                                // (r126-08.14): mismo
                                // estado/fecha en otro
                                // aparato o con otro
                                // texto/por no es el
                                // mismo estado y se
                                // perdía al deduplicar.
                                && $0.dispositivo
                                    == dispositivoVisible
                                && $0.dice == diceVisible
                                && $0.por == porSaneado
                        })
                    if !repetido {
                        lista[indice].estados.append(EstadoCatalogo(
                            mod: libro.entradas[indiceFila][4], juego: libro.entradas[indiceFila][5],
                            estado: estadoVisible,
                            fecha: libro.entradas[indiceFila][7],
                            dispositivo: dispositivoVisible,
                            dice: diceVisible,
                            por: porSaneado))
                    }
                    }
                } else if lista[indice].estados.isEmpty {
                    // Un estado inválido tras uno
                    // válido se ignora (r126-08.15),
                    // gemelo de la segunda página
                    // source de r125-08.15: tumbaba
                    // la entrada entera ya buena.
                    malasPorCampo[indice]
                        .insert("status")
                }
            default:
                break   // un campo de una versión posterior
            }
        }
        // Por índices (r201-08.10):
        // compactMap copiaba cada entrada
        // del catálogo (hasta 5 000, con
        // sus estados) para juzgarla y la
        // que volvía se copiaba otra vez;
        // la copia solo entra si vale.
        var salida: [EntradaCatalogo] = []
        salida.reserveCapacity(lista.count)
        for indice in lista.indices
        where malasPorCampo[indice].isEmpty
            && lista[indice].tieneNombre
            && lista[indice].tienePor
            && lista[indice].paginaDescarga != nil
            && !lista[indice].estados.isEmpty {
            salida.append(lista[indice])
        }
        return salida
    }

    static func catalogo(titleID: String) -> [EntradaCatalogo] {
        // Como masNuevo (r91): la entrada es hex16.
        guard titleID.utf8.prefix(17).count == 16,
              let libro = libroGuardado() else { return [] }
        let titulo = mayusculasASCII(titleID)
        return catalogo(de: libro, titulo: titulo)
    }

    // Mods con kit de un juego y componentes buscados,
    // cacheados por el sello de la lista: registrar 500
    // mods en lote los reconstruía 500 veces (miles de
    // mods de la lista × sus filas match, partiendo cada
    // una) aunque la lista no hubiera cambiado.
    private static let cerrojoModConKit = NSLock()
    private static var cacheModConKit:
        [String: (mods: [ModConKit],
                  buscados: Set<String>,
                  largos: Set<Int>)] = [:]

    /// El mod con kit que un conjunto de nombres de archivo es, si
    /// lo es (ModKits.of): cada fila match tiene que estar.
    static func modConKit(titleID: String, nombres: [String]) -> ModConKit? {
        // Como masNuevo (r91): sin hex16 no hay mod
        // con kit, y la clave de caché retenía el
        // titleID de megas entero.
        guard titleID.utf8.prefix(17).count == 16 else { return nil }
        let (libro, sello) = libroGuardadoConSello()
        guard let libro else { return nil }
        // Índice por componente: cada «coincide» de cada
        // mod recorría todos los nombres del mod elegido
        // (miles de mods × 200.000 nombres al registrar).
        // El último componente de lo buscado tiene que ser
        // un componente del nombre; solo esos candidatos
        // se comprueban enteros. Y solo se indexan los
        // componentes que algún mod de este juego busca:
        // indexar todos metía una copia del nombre por
        // cada componente suyo (200.000 nombres de decenas
        // de componentes eran millones de cadenas).
        // ASCII también en la clave: con uppercased() el
        // juego de la ligadura compartía caché (y mods con
        // kit) con el juego «…FF» (r54).
        let claveCache = sello + "\u{1}"
            + mayusculasASCII(titleID)
        cerrojoModConKit.lock()
        let enCache = cacheModConKit[claveCache]
        cerrojoModConKit.unlock()
        let modsDelJuego: [ModConKit]
        let buscados: Set<String>
        let largosBuscados: Set<Int>
        if let enCache {
            modsDelJuego = enCache.mods
            buscados = enCache.buscados
            largosBuscados = enCache.largos
        } else {
            let titulo = mayusculasASCII(titleID)
            // Por índices (r198-08.4): el
            // filter copiaba cada
            // ModConKit del libro (hasta
            // 5 000) para leer su titleID;
            // la copia solo al casar.
            var modsJuego: [ModConKit] = []
            for indiceMod in libro.mods.indices
            where libro.mods[indiceMod].titleID
                    == titulo {
                modsJuego.append(libro.mods[indiceMod])
            }
            modsDelJuego = modsJuego
            // Componente buscado de longitud real (r87):
            // una fila match de la lista firmada puede
            // traer un último componente de casi 1 MiB
            // y se copiaba al Set (y a la caché) aunque
            // ningún nombre candidato pasa de 1 KiB.
            // Directo al conjunto
            // (r198-08.3): flatMap y
            // compactMap asignaban dos
            // arrays con cada fila match
            // de cada mod (hasta 128 por
            // mod) y lastIndex buscaba la
            // barra por grafemas en filas
            // de casi 1 MiB. Último
            // componente por byte 47, que
            // solo es «/», e inserción en
            // el sitio. Mismo conjunto.
            var buscadosJuego: Set<String> = []
            for indiceMod in modsDelJuego.indices {
                for indiceFila in modsDelJuego[indiceMod]
                    .coincide.indices {
                    // Sin ligadura (r204-08.7):
                    // fila copiaba cada fila
                    // match (hasta 128 por mod,
                    // casi 1 MiB) para quedarse
                    // con su último componente;
                    // el trozo sale en el sitio.
                    // Mismo componente.
                    let ultimo = modsDelJuego[indiceMod]
                        .coincide[indiceFila][
                        (modsDelJuego[indiceMod]
                            .coincide[indiceFila].utf8
                            .lastIndex(of: 47).map {
                            modsDelJuego[indiceMod]
                                .coincide[indiceFila]
                                .utf8.index(after: $0)
                        } ?? modsDelJuego[indiceMod]
                            .coincide[indiceFila]
                            .startIndex)...]
                    guard ultimo.utf8.prefix(1025)
                            .count <= 1024
                    else { continue }
                    buscadosJuego.insert(String(ultimo))
                }
            }
            buscados = buscadosJuego
            // Largos cacheados (r199-08.7):
            // map+Set recorría cada buscado
            // (hasta 128 por mod) en cada
            // llamada aunque la lista no
            // hubiera cambiado.
            largosBuscados = Set(
                buscadosJuego.map { $0.utf8.count })
            cerrojoModConKit.lock()
            if cacheModConKit.count > 8 {
                cacheModConKit.removeAll()
            }
            cacheModConKit[claveCache] =
                (modsDelJuego, buscados, largosBuscados)
            cerrojoModConKit.unlock()
        }
        guard !buscados.isEmpty else { return nil }
        var porComponente: [String: [String]] = [:]
        // Topes de candidatos (r68): vistos acota el
        // componente repetido, pero no los buscados
        // distintos de una misma ruta. Un zip artesanal
        // dentro de los topes de nombres (32 MiB en
        // total, 1 KiB por nombre) con decenas de
        // componentes buscados por ruta metía millones
        // de referencias al nombre entero en el índice
        // (y luego millones de contains al comprobar
        // cada mod) en el hilo principal al registrar.
        // Pasados los topes no se detecta kit: el mod
        // se juzga como normal, sin fingir conversión.
        var indexados = 0
        // Longitudes buscadas (r161-08.2):
        // cada componente de cada nombre
        // (200 000) se copiaba a String y se
        // hasheaba contra buscados, y vistos
        // nacía aunque nada casara.
        // Por índices (r202-08.6): el for
        // copiaba cada nombre (hasta
        // 200 000) para juzgar su largo y
        // su barra invertida al registrar.
        for indice in nombres.indices
        where nombres[indice].utf8.prefix(1025)
                .count <= 1024 {
            // Como trozo (r204-08.8): sin
            // barra invertida, limpio
            // copiaba el nombre entero
            // (hasta 200 000) para juzgar
            // sus componentes; el trozo
            // comparte el nombre y la copia
            // a String solo entra si un
            // componente casa. Mismos
            // componentes y candidatos.
            let limpio: Substring =
                nombres[indice].utf8.contains(92)
                ? nombres[indice]
                    .replacingOccurrences(
                        of: "\\", with: "/")[...]
                : nombres[indice][...]
            // Solo los componentes buscados ya vistos en
            // esta ruta, no un Set con todos sus
            // componentes: un componente buscado repetido
            // («a/a/a/…» de 1 KiB × 200.000 nombres)
            // metía el nombre entero una vez por
            // repetición y la lista de candidatos
            // explotaba en memoria al registrar.
            var vistos: Set<String>?
            // Componentes por bytes
            // (r198-08.2): el barrido por
            // grafemas y utf8.count por
            // componente se pagaban en
            // cada nombre (hasta 200 000)
            // al registrar; el byte 47
            // solo es «/» y el largo del
            // componente es fin-inicio en
            // bytes. Mismos componentes
            // que split(separator: "/").
            var inicio = limpio.utf8.startIndex
            while inicio < limpio.utf8.endIndex {
                if limpio.utf8[inicio] == 47 {
                    inicio = limpio.utf8
                        .index(after: inicio)
                    continue
                }
                var fin = inicio
                var largoComponente = 0
                while fin < limpio.utf8.endIndex,
                      limpio.utf8[fin] != 47 {
                    fin = limpio.utf8.index(after: fin)
                    largoComponente += 1
                }
                let componente = limpio[inicio..<fin]
                inicio = fin
                guard largosBuscados.contains(
                    largoComponente)
                else { continue }
                let clave = String(componente)
                guard buscados.contains(clave)
                else { continue }
                // Inserción en el sitio
                // (r199-08.1): copiar el
                // opcional a otra variable y
                // reasignarlo copiaba el
                // conjunto entero (COW) en
                // cada componente buscado de
                // la ruta, cuadrático en
                // rutas con muchos buscados.
                if vistos == nil { vistos = [] }
                guard vistos!.insert(clave).inserted
                else { continue }
                indexados += 1
                guard indexados <= 2_000_000 else { return nil }
                porComponente[clave, default: []]
                    .append(String(limpio))
            }
        }
        var examinados = 0
        // Por índices (r203-08.5): los for
        // copiaban cada ModConKit (hasta
        // 5 000) y cada fila match (hasta
        // 128 por mod, casi 1 MiB) para
        // juzgarlas; la copia solo entra
        // si el mod casa.
        for indiceMod in modsDelJuego.indices
        where !modsDelJuego[indiceMod]
                .coincide.isEmpty {
            var casa = true
            for indiceBuscado
                in modsDelJuego[indiceMod]
                    .coincide.indices {
                // Una fila match de carpeta
                // («romfs/skyline/») nunca casaba: los
                // nombres son de archivo, sin barra
                // final, y el kit no se detectaba (la
                // puerta juzgaba build/32 bits y el
                // mod se rechazaba sin su receta).
                // Barras finales por índice
                // (r150-08.5): removeLast en bucle
                // sobre una fila match de casi
                // 1 MiB de barras, por mod y llamada,
                // antes del tope de longitud.
                // Barras por bytes (r199-08.2):
                // lastIndex por grafemas
                // recorría la fila match (casi
                // 1 MiB) por mod y llamada; el
                // byte 47 solo es «/» y el fin
                // es tras el último byte que
                // no lo es, como el grafema.
                var finSinBarras =
                    modsDelJuego[indiceMod]
                        .coincide[indiceBuscado].utf8.endIndex
                while finSinBarras
                        > modsDelJuego[indiceMod]
                        .coincide[indiceBuscado].utf8.startIndex {
                    let previo = modsDelJuego[indiceMod]
                        .coincide[indiceBuscado].utf8
                        .index(before: finSinBarras)
                    if modsDelJuego[indiceMod]
                        .coincide[indiceBuscado].utf8[previo] != 47 {
                        break
                    }
                    finSinBarras = previo
                }
                let sinBarras = modsDelJuego[indiceMod]
                        .coincide[indiceBuscado][
                    ..<finSinBarras]
                // Patrón de longitud real y patrones
                // hechos una vez (r87): una fila match
                // de casi 1 MiB con último componente
                // corto casaba con miles de candidatos
                // y «/»+buscado se copiaba entero por
                // candidato —el tope de examinados
                // cuenta candidatos, no bytes— aunque
                // ningún nombre pasa de 1 KiB y ese
                // patrón no puede casar nunca.
                guard !sinBarras.isEmpty,
                      sinBarras.utf8.prefix(1025).count <= 1024,
                      let candidatos = porComponente[
                          String(sinBarras[
                              (sinBarras.utf8
                                  .lastIndex(of: 47).map {
                                  sinBarras.utf8.index(
                                      after: $0)
                              } ?? sinBarras
                                  .startIndex)...])]
                else { casa = false; break }
                let buscado = String(sinBarras)
                let sufijo = "/" + buscado
                let prefijo = buscado + "/"
                let infijo = sufijo + "/"
                // Candidatos ASCII en una
                // pasada (r199-08.3): igualdad,
                // hasSuffix, hasPrefix y
                // contains buscaban por
                // grafemas, tres recorridos
                // por candidato (hasta
                // 4 000 000 examinados). Con
                // buscado y nombre ASCII, dos
                // KMP de bytes (infijo y
                // sufijo) y el prefijo en la
                // misma pasada dicen lo mismo;
                // fuera de ASCII manda lo de
                // siempre.
                let buscadoBytes = Array(buscado.utf8)
                let buscadoASCII = buscadoBytes
                    .allSatisfy({ $0 < 128 })
                func falloKMP(_ patron: [UInt8])
                    -> [Int] {
                    var fallo = [Int](
                        repeating: 0,
                        count: patron.count)
                    var largo = 0
                    var i = 1
                    while i < patron.count {
                        if patron[i] == patron[largo] {
                            largo += 1
                            fallo[i] = largo
                            i += 1
                        } else if largo > 0 {
                            largo = fallo[largo - 1]
                        } else {
                            i += 1
                        }
                    }
                    return fallo
                }
                let patronInfijo = [47] + buscadoBytes
                    + [47]
                let patronSufijo = [47] + buscadoBytes
                let falloInfijo = falloKMP(patronInfijo)
                let falloSufijo = falloKMP(patronSufijo)
                var hallado = false
                for indiceCandidato
                    in candidatos.indices {
                    examinados += 1
                    guard examinados <= 4_000_000
                    else { return nil }
                    let nombre =
                        candidatos[indiceCandidato]
                    if buscadoASCII {
                        var estadoInfijo = 0
                        var estadoSufijo = 0
                        var prefijoCasa = true
                        var cuenta = 0
                        var esASCII = true
                        var casaInfijo = false
                        for byte in nombre.utf8 {
                            if byte >= 128 {
                                esASCII = false
                                break
                            }
                            if cuenta
                                < buscadoBytes.count + 1 {
                                let esperado =
                                    cuenta
                                        < buscadoBytes
                                            .count
                                        ? buscadoBytes[
                                            cuenta]
                                        : 47
                                if byte != esperado {
                                    prefijoCasa = false
                                }
                            }
                            cuenta += 1
                            while estadoInfijo > 0,
                                  estadoInfijo == patronInfijo.count
                                      || byte != patronInfijo[
                                          estadoInfijo] {
                                estadoInfijo =
                                    falloInfijo[
                                        estadoInfijo - 1]
                            }
                            if byte == patronInfijo[
                                estadoInfijo] {
                                estadoInfijo += 1
                                if estadoInfijo
                                    == patronInfijo
                                        .count {
                                    casaInfijo = true
                                }
                            }
                            while estadoSufijo > 0,
                                  estadoSufijo == patronSufijo.count
                                      || byte != patronSufijo[
                                          estadoSufijo] {
                                estadoSufijo =
                                    falloSufijo[
                                        estadoSufijo - 1]
                            }
                            if byte == patronSufijo[
                                estadoSufijo] {
                                estadoSufijo += 1
                            }
                        }
                        if esASCII {
                            if casaInfijo
                                || (prefijoCasa
                                    && cuenta
                                        > buscadoBytes
                                            .count)
                                || estadoSufijo
                                    == patronSufijo
                                        .count
                                || (cuenta
                                        == buscadoBytes
                                            .count
                                    && prefijoCasa) {
                                hallado = true
                                break
                            }
                            continue
                        }
                    }
                    if nombre == buscado
                        || nombre.hasSuffix(sufijo)
                        || nombre.hasPrefix(prefijo)
                        || nombre.contains(infijo) {
                        hallado = true
                        break
                    }
                }
                if !hallado { casa = false; break }
            }
            if casa {
                return modsDelJuego[indiceMod]
            }
        }
        return nil
    }

    // MARK: Disposiciones de mod (ModImporter)

    struct Disposicion {
        var nombre: String            // para la fila del mod
        var raiz: String              // prefijo dentro del zip/carpeta
        var tieneRomfs = false
        var tieneExefs = false
        var tieneTrucos = false
        var parchesExefs = false
        var archivosSD: [String] = []
        // Prefijo a quitar al escenificar la SD (la carpeta
        // envoltorio de una descarga desempaquetada dos
        // veces: dentro va atmosphere/ y engage/, y la SD
        // es engage/, no <envoltorio>/engage/).
        var prefijoSD = ""
        // Dónde van los parches exefs de esta disposición
        // (atmosphere/exefs_patches/, o bajo el envoltorio).
        var prefijoParches: String?
        var dlc: [String] = []        // title IDs de DLC con archivos
        var soloDLC = false           // sin carpeta del juego base
        var otroJuego: String?        // title ID que no es este juego
        // La carpeta que nombra el juego (contents/<title
        // ID>/, mods/contents/<title ID>/<mod>/ o el
        // envoltorio Yuzu con el title ID): su main.npdm
        // no nombra otro juego aunque diga otra cosa,
        // como byTitleId de ModImporter (Atmosphère
        // escribe el del programa encima y los mods
        // traen el de la herramienta). Sin ella, el npdm
        // sí se juzga al registrar.
        var porTitleID = false
        // Solo romfs de DLC (contents/<DLC>/, Ryujinx o
        // envoltorio DLC): el exefs y los parches de esa
        // carpeta no son del mod en el original
        // (layout.exefs es null; solo atmosphere/
        // exefs_patches/ junto a contents/ cuenta). La
        // carpeta elegida con nombre de DLC a secas no
        // es esto: su exefs/parches sí son del mod.
        var dlcSinExefs = false
        // Rechazo con motivo propio (varios mods Ryujinx
        // de este juego: el original deja elegir uno y
        // no aplica ninguno en silencio). Sin esto la
        // disposición salía nil, el envoltorio único
        // «mods/» se desenvolvía y contents/<title ID>/
        // se releía como Atmosphère: todos los mods
        // entraban como archivos de tarjeta SD.
        var rechazo: String?
        // Plugin de Skyline en el romfs
        // (romfs/skyline/plugins/*.nro, los que nombra
        // ModStore.Mod.nros del original): es código, no
        // datos. Sin esto se anunciaba «archivos» y se
        // escenificaba en el overlay como un archivo más,
        // sin el aviso de código que sí llevan exefs y la
        // SD (y en la SD un «.NRO» en mayúsculas tampoco
        // contaba). Un .nro fuera de skyline/plugins es
        // un archivo del juego que el original sirve por
        // el overlay tal cual, y el resto de
        // romfs/skyline/ son datos del cargador: tratarlos
        // como código los quitaba del overlay de un mod
        // de datos que en el original funciona.
        var codigoEnRomfs = false
        var tocaCodigo: Bool {
            // Por índices (r199-08.8):
            // contains copiaba cada nombre
            // SD (hasta 200 000) y
            // dropFirst(prefijoSD.count)
            // recontaba los grafemas del
            // prefijo por nombre; el resto
            // va por bytes del prefijo.
            tieneExefs || parchesExefs || codigoEnRomfs
                || archivosSD.indices.contains {
                    indiceSD in
                    // Sin ligadura (r204-08.9):
                    // nombre copiaba cada
                    // archivo SD (hasta
                    // 200 000) para juzgar su
                    // sufijo; se lee en el
                    // sitio. Mismo veredicto.
                    let nombre = archivosSD[indiceSD][...]
                    // En la SD, switch/ en la raíz son
                    // aplicaciones homebrew que el mod trae
                    // de paso, no plugins del juego:
                    // Mod.nros las salta y van como datos.
                    // Sin plegar la ruta entera ni
                    // copiar el relativo (r94): solo
                    // el sufijo .nro y el prefijo
                    // switch/ deciden, por cada
                    // archivo SD del mod.
                    let relativo = !prefijoSD.isEmpty
                            && nombre.hasPrefix(prefijoSD)
                        ? nombre[nombre.utf8.index(
                            nombre.utf8.startIndex,
                            offsetBy: prefijoSD
                                .utf8.count)...]
                        : nombre[...]
                    return sufijoPlegadoAPFS(relativo, ".nro")
                        && !prefijoPlegadoAPFS(
                            relativo, "switch/")
                }
        }
        var resumen: String {
            var partes = [nombre]
            if tieneRomfs { partes.append("archivos") }
            if tieneTrucos { partes.append("trucos") }
            if tocaCodigo { partes.append("código: necesita construcción con mods") }
            if !dlc.isEmpty { partes.append("archivos de DLC") }
            if !archivosSD.isEmpty { partes.append("archivos de tarjeta SD") }
            return partes.joined(separator: " · ")
        }
    }

    /// Carpetas estructurales de una disposición en
    /// minúsculas: un mod desempaquetado en Windows o
    /// renombrado en Archivos trae «RomFS/», «Atmosphere/
    /// Contents/…» o «EXefs_Patches/» y en APFS es la misma
    /// carpeta, pero la detección por prefijo exacto lo
    /// tomaba por archivos de tarjeta SD y el romfs nunca
    /// llegaba al overlay.
    /// También se canonicaliza la caja de lo que nombra la
    /// disposición antes del contenido: el title ID tras
    /// contents/ (o suelto ante romfs/exefs/…) a
    /// mayúsculas y todo envoltorio previo al contenido
    /// (Yuzu/Eden, el nombre del mod Ryujinx y la carpeta
    /// de una descarga desempaquetada, a la profundidad
    /// que sea) a minúsculas.
    /// Sin eso, un zip con «contents/<title en
    /// mayúsculas>/romfs/…» y «contents/<title en
    /// minúsculas>/exefs/…» elegía una caja como raíz y
    /// lo de la otra se perdía en silencio al
    /// escenificar, y «Mod/romfs/…» + «mod/exefs/…»
    /// contaban como dos envoltorios (o dos mods
    /// Ryujinx) y el mod se rechazaba, aunque en APFS y
    /// en Windows es la misma carpeta.
    /// Solo en la superficie no bastaba: la disposición
    /// desenvuelve «Descarga/» y vuelve a canonicalizar
    /// lo de dentro como si estuviera en la raíz, así
    /// que «Descarga/Mod/romfs/…» devolvía raíz
    /// «Descarga/mod/» que el nombre completo
    /// canonicalizado («Descarga/Mod/romfs/…») no lleva
    /// como prefijo, y el romfs se saltaba en silencio
    /// al escenificar; igual con
    /// «Descarga/contents/<title en minúsculas>/…» y
    /// «Descarga/<title o DLC en minúsculas>/romfs/…».
    /// La regla tiene que ser la misma a cualquier
    /// profundidad previa al contenido para que quitar
    /// un envoltorio y recanonicalizar dé lo mismo.
    /// El resto (archivos y datos) se conserva tal cual.
    static func nombreCanonicoMod(_ nombre: String) -> String {
        // Sin conjuntos por llamada ni copias por
        // componente (r94): los dos Set se construían
        // por nombre —200.000 por mod, y el nombre se
        // canonicaliza varias veces al registrar y
        // escenificar—, bajoDe se recalculaba unas
        // cuatro veces por componente (inicio de
        // contenido, propio, siguiente y anterior,
        // cada una con su plegado ICU) y partes
        // copiaba cada componente a String aunque
        // nada cambiara y se devolviera el original.
        // Ahora: bajos una vez, canónico solo donde
        // cambia y salida solo si hay cambio.
        func esEstructural(_ bajo: String) -> Bool {
            switch bajo {
            case "atmosphere", "contents", "mods",
                 "romfs", "exefs", "cheats",
                 "exefs_patches":
                return true
            default:
                return false
            }
        }
        func esContenido(_ bajo: String) -> Bool {
            switch bajo {
            case "romfs", "exefs", "cheats",
                 "exefs_patches":
                return true
            default:
                return false
            }
        }
        // Solo en posición estructural, hasta que empieza
        // el contenido (romfs/exefs/cheats/exefs_patches):
        // bajar también los datos (romfs/Data/Mods/…,
        // romfs/Contents/…) escenificaba el archivo con
        // otra caja que la del mod y la huella Local ya
        // no casaba con la del mismo mod en el original.
        // Componentes «.» y vacíos fuera, como al extraer
        // el zip a una carpeta en el original: «romfs/./a»
        // y «exefs//main.npdm» son romfs/a y el npdm del
        // exefs. Sin esto el primero tumbaba el
        // escenificado entero («una ruta sale del mod») y
        // el segundo no casaba con la puerta de contenido
        // —un mod de otro juego con «exefs/./main.npdm»
        // aplicaba su romfs sin juzgar— ni con la
        // disposición («MiMod//romfs/…» no era envoltorio).
        // La barra inicial/final se conserva: «/romfs/…»
        // no se vuelve relativo ni «romfs/» un archivo.
        // Una pasada por bytes, no dos contains.
        var hayPuntoOVacio = nombre == "."
        var anterior: UInt8 = 0
        var anteanterior: UInt8 = 0
        for byte in nombre.utf8 {
            if byte == 47, anterior == 47
                || (anterior == 46
                    && anteanterior == 47) {
                hayPuntoOVacio = true
                break
            }
            anteanterior = anterior
            anterior = byte
        }
        if !hayPuntoOVacio {
            hayPuntoOVacio = nombre.hasPrefix("./")
                || nombre.hasSuffix("/.")
        }
        let partidas = nombre.split(
            separator: "/", omittingEmptySubsequences: false)
        let crudas = hayPuntoOVacio
            ? partidas.filter { !$0.isEmpty && $0 != "." }
            : partidas
        func bajoDe(_ parte: Substring) -> String {
            // Solo un componente corto puede ser estructural
            // («exefs_patches» es el más largo): el resto ni
            // se pasa a minúsculas.
            // Plegado APFS: «romfſ»/«exefſ_patcheſ»/
            // «contentſ» son la carpeta estructural en
            // este sistema de archivos (r55). El tope
            // de bytes sigue valiendo: ſ son 2 bytes y
            // «exefſ_patcheſ» 15, así que el tope sube
            // a 15 o la más larga con ſ no cabía.
            // Tope por prefijo (r177-08.2): count
            // recorría entero un componente de
            // megas por nombre (hasta 200 000)
            // para rechazarlo por pasar de 15.
            guard parte.utf8.prefix(16).count <= 15
            else { return "" }
            // ASCII sin mayúsculas ya es su plegado:
            // sin pasar por ICU por componente.
            if parte.utf8.allSatisfy({
                $0 < 128 && !($0 >= 65 && $0 <= 90)
            }) {
                return String(parte)
            }
            return plegadoAPFS(String(parte))
        }
        func esHex16(_ parte: Substring) -> Bool {
            // Por prefijo (r177-08.2), como bajoDe.
            parte.utf8.prefix(17).count == 16
                && parte.utf8.allSatisfy {
                    ($0 >= 48 && $0 <= 57)
                        || ($0 >= 65 && $0 <= 70)
                        || ($0 >= 97 && $0 <= 102)
                }
        }
        // Bajos solo hasta el contenido y
        // uno más (r155-08.1): map plegaba
        // cada componente del nombre (hasta
        // 200 000 nombres por mod) aunque
        // tras romfs/exefs/cheats todo son
        // datos que el bucle ni mira; solo
        // se lee el siguiente al contenido.
        // Sin contenido, todos, como antes.
        var bajos: [String] = []
        bajos.reserveCapacity(min(crudas.count, 8))
        for (i, parte) in crudas.enumerated() {
            let bajo = bajoDe(parte)
            bajos.append(bajo)
            if esContenido(bajo) {
                if i + 1 < crudas.count {
                    bajos.append(bajoDe(crudas[i + 1]))
                }
                break
            }
        }
        // Dónde empieza el contenido: todo lo anterior
        // nombra la disposición (envoltorios, title ID,
        // carpetas estructurales) y se canonicaliza; lo
        // de dentro son datos y se conserva.
        let inicioContenido = bajos.firstIndex(
            where: esContenido)
        var canonicos: [Int: String] = [:]
        var cambio = hayPuntoOVacio
        for (i, parte) in crudas.enumerated() {
            if let inicioContenido, i > inicioContenido {
                break
            }
            let bajo = bajos[i]
            if esEstructural(bajo) {
                if bajo[...] != parte {
                    canonicos[i] = bajo
                    cambio = true
                }
                continue
            }
            let siguienteBajo = i + 1 < bajos.count
                ? bajos[i + 1] : ""
            let anteriorBajo = i > 0 ? bajos[i - 1] : ""
            // Title ID tras contents/ o suelto ante el
            // contenido, a la profundidad que sea: bajo
            // un envoltorio de descarga la recursión de
            // la disposición lo ve en la superficie y lo
            // subía a mayúsculas solo en la raíz
            // devuelta, que ya no casaba con el nombre
            // completo.
            let esTitleID = esHex16(parte)
                && (anteriorBajo == "contents"
                    || esContenido(siguienteBajo))
            // Envoltorio previo al contenido, a la
            // profundidad que sea (Descarga/Mod/romfs,
            // Descarga/Otra/Mod/romfs, el mod Ryujinx tras
            // contents/<title ID>/): por la misma razón.
            // Sin contenido detrás, solo se baja el que
            // precede a una carpeta estructural o a una
            // raíz SD conocida (engage/switch): es lo que
            // une «Descarga/atmosphere/…» con
            // «descarga/engage/…» en un solo envoltorio
            // de descarga, que con dos cajas no se
            // desenvolvía y entraba como tarjeta SD. Una
            // carpeta de datos sin contenido detrás
            // (engage/mods/<nombre>/…, notas/…) se
            // conserva tal cual.
            let esEnvoltorio = inicioContenido != nil
                || esEstructural(siguienteBajo)
                || siguienteBajo == "engage"
                || siguienteBajo == "switch"
            if esTitleID {
                // Hex16 ASCII: mayúsculas por bytes,
                // no el uppercased Unicode.
                let canonico = mayusculasASCII(String(parte))
                if canonico[...] != parte {
                    canonicos[i] = canonico
                    cambio = true
                }
            } else if esEnvoltorio {
                // Precompuesto también: «Café» compuesto
                // y descompuesto son la misma carpeta en
                // APFS, pero solo bajando la caja contaban
                // como dos envoltorios y el mod se
                // rechazaba (o su SD entraba dos veces).
                let canonico = claveAPFS(String(parte))
                if canonico[...] != parte {
                    canonicos[i] = canonico
                    cambio = true
                }
            }
        }
        guard cambio else { return nombre }
        var salida = ""
        salida.reserveCapacity(nombre.utf8.count)
        for (i, parte) in crudas.enumerated() {
            if i > 0 { salida += "/" }
            salida += canonicos[i] ?? String(parte)
        }
        if nombre.hasPrefix("/"), !salida.hasPrefix("/") {
            salida = "/" + salida
        }
        if (nombre.hasSuffix("/") || nombre.hasSuffix("/.")),
           !salida.isEmpty, !salida.hasSuffix("/") {
            salida += "/"
        }
        return salida
    }

    /// Detecta la disposición por los nombres (de un zip o de una
    /// carpeta enumerada): Atmosphère, Ryujinx, Yuzu/Eden (una
    /// carpeta envoltorio), la carpeta propia con romfs/exefs, DLC
    /// por title ID y carpetas de tarjeta SD. Nil si no hay mod.
    /// Canónicos de una lista de nombres, una vez
    /// (r94): escenificar canonicalizaba cada
    /// nombre hasta cuatro veces —disposición,
    /// mapa de entradas, puerta de contenido y
    /// bucle principal— y registrar, otras tantas
    /// entre disposición, puerta y cada leer.
    static func canonicosMod(
        _ nombres: [String]) -> [String] {
        // Barra invertida por byte
        // (r193-08.3): contains("\\")
        // buscaba por grafemas en cada
        // nombre (hasta 200 000 al
        // registrar/escenificar, y en
        // disposición y detección de
        // kit con kit abajo); el byte
        // 92 solo es la barra invertida.
        // Por índices con reserva
        // (r202-08.5): map copiaba cada
        // nombre (hasta 200 000) para
        // canonicalizarlo. Mismos canónicos.
        var salida: [String] = []
        salida.reserveCapacity(nombres.count)
        for indice in nombres.indices {
            salida.append(nombreCanonicoMod(
                nombres[indice].utf8.contains(92)
                ? nombres[indice]
                    .replacingOccurrences(
                        of: "\\", with: "/")
                : nombres[indice]))
        }
        return salida
    }

    static func disposicion(nombres: [String],
                            titleID: String,
                            nombreElegido: String? = nil,
                            profundidad: Int = 0,
                            canonicos: [String]? = nil)
        -> Disposicion? {
        // ASCII, como el equalsIgnoreCase de ModImporter
        // (carpeta contents/<title ID> y npdm): con
        // uppercased() un juegoID «0100…\u{FB00}» nombraba el
        // juego «…FF» y su mod entraba como de este, con
        // su DLC calculado sobre el título fabricado
        // (r54).
        // Acotado (r91): se compara con componentes
        // de ruta (≤1.024 bytes en un zip, ≤255 en
        // disco) y con hex16; un titleID guardado
        // de megas se copiaba entero al registrar
        // cada mod para no casar con ninguno.
        // Tope por prefijo (r177-08.1): el count
        // recorría entero el titleID de megas que
        // el tope quería evitar copiar.
        let titulo: String? =
            titleID.utf8.prefix(1025).count <= 1024
            ? mayusculasASCII(titleID) : nil
        // Una pasada (r94): map+filter copiaba el
        // array de hasta 200.000 nombres dos veces.
        var limpios: [String] = []
        limpios.reserveCapacity(nombres.count)
        // Bajo memoizado por componente
        // (r160-08.1): cada componente corto de
        // cada nombre (200 000 rutas, decenas de
        // componentes) se copiaba a String y se
        // plegaba, aunque el mismo «romfs»/«a»
        // se repite en todo el mod. Memoria
        // acotada; sin ella, el mismo veredicto.
        var bajosVistos: [Substring: String] = [:]
        // Por índices (r201-08.1): enumerated
        // copiaba cada nombre crudo (hasta
        // 200 000) para juzgarlo; se lee en
        // el sitio y solo viaja el canónico.
        for indice in nombres.indices {
            let nombre = canonicos?[indice]
                ?? nombreCanonicoMod(
                    nombres[indice].utf8.contains(92)
                        ? nombres[indice]
                            .replacingOccurrences(
                                of: "\\", with: "/")
                        : nombres[indice])
            let pasa: Bool = {
            // Basura de zip/Mac fuera, pero un oculto bajo
            // romfs/exefs/cheats es contenido del mod: el
            // original lo recorre (walk) y aquí un mod solo
            // con romfs/.hidden/… ni se reconocía (r44).
            // Un .git/ junto al envoltorio sigue fuera, y
            // una carpeta oculta en la raíz tampoco es SD
            // (sdcardFolders del original la salta).
            var bajoContenido = false
            // Componentes sin split
            // (r157-08.2): split asignaba
            // un substring por tramo de
            // cada nombre (hasta 200 000
            // rutas) solo para juzgarlos
            // en orden. Mismos tramos no
            // vacíos, mismo orden.
            var inicioParte = nombre.startIndex
            while inicioParte < nombre.endIndex {
                let corteParte = nombre[inicioParte...]
                    .firstIndex(of: "/")
                    ?? nombre.endIndex
                let parte =
                    nombre[inicioParte..<corteParte]
                inicioParte = corteParte
                    < nombre.endIndex
                    ? nombre.index(after: corteParte)
                    : nombre.endIndex
                if parte.isEmpty { continue }
                // Solo un componente corto puede ser
                // basura o contenido (r94): plegar
                // cada componente de cada nombre
                // —200.000 rutas— con ICU y crear el
                // array literal por componente era
                // el coste del filtro. «exefſ_patcheſ»
                // son 15 bytes, el más largo.
                // Ya en minúsculas ASCII es su
                // propio plegado (r178-08.2): se
                // copiaba a String, se hasheaba en
                // la caché y se plegaba por
                // componente de cada nombre (hasta
                // 200 000), también «romfs» tal
                // cual, lo normal. Como bajoDe.
                let bajo: Substring
                // Tope por prefijo (r177-08.3): count
                // recorría entero un componente de
                // megas por nombre (hasta 200 000).
                if parte.utf8.prefix(16).count > 15 {
                    bajo = ""
                } else if parte.utf8.allSatisfy({
                    $0 < 128 && !(65...90).contains($0)
                }) {
                    bajo = parte
                } else if let visto = bajosVistos[parte] {
                    bajo = visto[...]
                } else {
                    let plegado = plegadoAPFS(String(parte))
                    if bajosVistos.count < 16384 {
                        bajosVistos[parte] = plegado
                    }
                    bajo = plegado[...]
                }
                if bajo == "__macosx" || bajo == ".ds_store"
                    || parte.hasPrefix("._") {
                    return false
                }
                if parte.hasPrefix("."), parte != ".",
                   !bajoContenido {
                    return false
                }
                if bajo == "romfs" || bajo == "exefs"
                    || bajo == "exefs_patches"
                    || bajo == "cheats" {
                    bajoContenido = true
                }
            }
            return true
            }()
            if pasa { limpios.append(nombre) }
        }
        func detectar(_ limpios: [String]) -> Disposicion? {
        // Sin copiar los relativos de toda la raíz (hasta
        // 200.000 cadenas) para poner cuatro booleanos, y
        // parando cuando ya están los cuatro.
        // Un parche de conjunto vive exactamente en
        // exefs_patches/<conjunto>/<archivo>, como
        // hasIps/buildIdProblem y los patchSets de
        // ModBuild: suelto en exefs_patches/ o más
        // hondo no lo lee ningún constructor, y
        // contarlo anunciaba código que nunca se
        // aplica (y la puerta de build lo juzgaba).
        func esParcheEnConjunto(_ nombre: Substring,
                                prefijo: String) -> Bool {
            guard nombre.hasPrefix(prefijo) else { return false }
            // Resto por bytes (r185-08.10):
            // dropFirst(prefijo.count)
            // contaba grafemas y una marca
            // combinante tras la barra del
            // prefijo se fundía con ella y
            // se comía el primer grafema
            // del conjunto. Mismo resto.
            let resto = nombre[nombre.utf8.index(
                nombre.utf8.startIndex,
                offsetBy: prefijo.utf8.count)...]
            // Sufijo por la cola, sin plegar el resto
            // entero por nombre (r94), y los tramos
            // solo si el sufijo ya casa.
            guard algunSufijoPlegadoAPFS(
                    resto, [".ips", ".ips32", ".pchtxt"])
            else { return false }
            // Dos tramos sin split (r147-08.3):
            // split(separator:) asignaba un
            // substring por tramo —cientos en una
            // ruta de 1 KiB llena de barras— por
            // nombre que casaba el sufijo, hasta
            // 200.000 en la disposición. Contar
            // tramos no vacíos por bytes dice lo
            // mismo que split(...).count == 2 y
            // para al tercer tramo.
            var tramos = 0
            var enTramo = false
            for byte in resto.utf8 {
                if byte == 47 {  // /
                    enTramo = false
                } else if !enTramo {
                    enTramo = true
                    tramos += 1
                    if tramos > 2 { return false }
                }
            }
            return tramos == 2
        }
        // juzgarParches false donde el
        // llamador sobrescribe
        // parchesExefs al salir
        // (r184-08.2): se juzgaba el
        // conjunto por nombre bajo la
        // raíz (hasta 200 000) y el
        // veredicto se tiraba, y el
        // corte temprano esperaba a un
        // parche que nadie iba a leer.
        // Mismos romfs/exefs/trucos.
        func rellena(_ d: inout Disposicion,
                     raiz: String,
                     juzgarParches: Bool = true) {
            // «Algo tras exefs/» por bytes
            // (r185-08.3, abajo).
            // Relativo por bytes y despacho por
            // primer byte (r159-08.6): dropFirst
            // contaba los grafemas de la raíz por
            // nombre (hasta 200 000) y los tres
            // hasPrefix y el de parches se
            // probaban todos en cada uno; romfs/
            // exefs/cheats/exefs_patches empiezan
            // por r/e/c/e y el resto tras la raíz
            // ya es el tramo de parches.
            let raizBytes = raiz.utf8.count
            // Por índices (r200-08.1): el for copiaba
            // cada nombre (hasta 200 000) para juzgar
            // su raíz; el resto sale del sitio.
            for indiceNombre in limpios.indices
            where limpios[indiceNombre].hasPrefix(raiz) {
                let r = limpios[indiceNombre][
                    limpios[indiceNombre].utf8.index(
                        limpios[indiceNombre]
                            .utf8.startIndex,
                        offsetBy: raizBytes)...]
                switch r.utf8.first {
                case 114:  // r
                    if r.hasPrefix("romfs/") {
                        d.tieneRomfs = true
                    }
                case 101:  // e
                    // exefs/cheats vacíos no cuentan: el
                    // original exige hasFiles para copiarlos
                    // y para que nombren la disposición; la
                    // carpeta a secas («exefs/») anunciaba
                    // código que nunca se copia. romfs sí
                    // cuenta vacío (isDirectory a secas).
                    // Algo tras por bytes
                    // (r185-08.3), como
                    // raizConMod: dropFirst(6)
                    // contaba grafemas y un
                    // único archivo de marca
                    // combinante tras la barra
                    // («exefs/\u{301}») salía
                    // vacío aquí y con mod en
                    // raizConMod. Mismo resto.
                    if r.hasPrefix("exefs/"),
                       r.utf8.prefix(7).count > 6 {
                        d.tieneExefs = true
                    }
                    // Ya puesto no se rejuzga
                    // (r157-08.10).
                    if juzgarParches,
                       !d.parchesExefs,
                       esParcheEnConjunto(
                        r, prefijo: "exefs_patches/") {
                        d.parchesExefs = true
                    }
                case 99:  // c
                    if r.hasPrefix("cheats/"),
                       r.utf8.prefix(8).count > 7 {
                        d.tieneTrucos = true
                    }
                default:
                    break
                }
                if d.tieneRomfs, d.tieneExefs, d.tieneTrucos,
                   d.parchesExefs || !juzgarParches {
                    break
                }
            }
        }
        // Atmosphère: atmosphere/contents/<title ID>/…,
        // o contents/<title ID>/… a secas si se eligió la
        // carpeta atmosphere misma (ModImporter: eso es
        // Atmosphère, no archivos de SD).
        // Con base y DLC en el mismo paquete manda la base
        // (antes la primera carpeta decidía: un DLC primero
        // tapaba el mod del juego y otro juego primero lo
        // rechazaba aunque trajera también este).
        // Title ID sin regex ni copias: se mira por cada
        // nombre bajo contents/ (hasta 200.000) y la regex
        // con el resto copiado entero era el coste de
        // registrar un mod grande.
        func esHex16(_ texto: Substring) -> Bool {
            // Por prefijo (r177-08.4): count recorría
            // entera una primera carpeta de megas
            // por nombre bajo contents/ (200 000).
            texto.utf8.prefix(17).count == 16
                && texto.utf8.allSatisfy {
                    ($0 >= 48 && $0 <= 57)
                        || ($0 >= 65 && $0 <= 70)
                        || ($0 >= 97 && $0 <= 102)
                }
        }
        // Una pasada para los dos prefijos
        // (r158-08.6): atmosphere/contents/
        // y, si salía vacío, contents/
        // escaneaban los 200 000 nombres
        // dos veces. Y vistos por
        // Substring (r158-08.1): se copiaba
        // el título a String por nombre
        // bajo contents/ antes de saber si
        // era nuevo; solo se copia el que
        // entra, en el mismo orden.
        func titulosBajoAmbos()
            -> (atmosphere: [String],
                sueltos: [String]) {
            var titulosAtmosphere: [String] = []
            var titulosSueltos: [String] = []
            var vistosAtmosphere: Set<Substring> = []
            var vistosSueltos: Set<Substring> = []
            // Por índices (r199-08.6): el
            // for copiaba cada nombre
            // (hasta 200 000) para juzgar
            // su prefijo.
            for indiceNombre in limpios.indices {
                // Como trozo (r204-08.9):
                // nombre copiaba cada
                // nombre limpio (hasta
                // 200 000) para juzgarlo;
                // el trozo lo comparte y la
                // copia solo entra si va a
                // la SD. Mismo juicio.
                let nombre = limpios[indiceNombre][...]
                // Despacho por primer byte y resto
                // por bytes (r160-08.2): los dos
                // hasPrefix se probaban en cada
                // nombre (200 000) y dropFirst
                // contaba los grafemas del prefijo
                // en cada nombre bajo contents/.
                let bytesPrefijo: Int
                let esAtmosphere: Bool
                switch nombre.utf8.first {
                case 97:  // a
                    guard nombre.hasPrefix(
                        "atmosphere/contents/")
                    else { continue }
                    bytesPrefijo = 21
                    esAtmosphere = true
                case 99:  // c
                    guard nombre.hasPrefix("contents/")
                    else { continue }
                    bytesPrefijo = 9
                    esAtmosphere = false
                default:
                    continue
                }
                let resto = nombre[nombre.utf8.index(
                    nombre.utf8.startIndex,
                    offsetBy: bytesPrefijo)...]
                // Primer tramo sin split
                // (r157-08.3): split asignaba
                // el array de tramos por
                // nombre bajo contents/
                // (hasta 200 000). Como split,
                // los tramos vacíos se saltan.
                var inicioTramo = resto.startIndex
                var primero = resto[inicioTramo..<inicioTramo]
                while inicioTramo < resto.endIndex {
                    // Corte por byte
                    // (r199-08.6): firstIndex
                    // buscaba la barra por
                    // grafemas por nombre bajo
                    // contents/ (hasta 200 000).
                    let corteTramo = resto.utf8[
                        inicioTramo...]
                        .firstIndex(of: 47)
                        ?? resto.endIndex
                    primero =
                        resto[inicioTramo..<corteTramo]
                    if !primero.isEmpty { break }
                    inicioTramo = corteTramo
                        < resto.endIndex
                        ? resto.index(after: corteTramo)
                        : resto.endIndex
                }
                guard esHex16(primero)
                else { continue }
                if esAtmosphere {
                    if vistosAtmosphere
                        .insert(primero).inserted {
                        titulosAtmosphere
                            .append(String(primero))
                    }
                } else if vistosSueltos
                    .insert(primero).inserted {
                    titulosSueltos
                        .append(String(primero))
                }
            }
            return (titulosAtmosphere, titulosSueltos)
        }
        // DLC de este juego, como ModStore.addOnIndex:
        // base + 0x1000 + índice (1…0xFFF en los 12 bits
        // bajos). Se comparaba el prefijo de 13 dígitos,
        // que nunca casa con un DLC real (el dígito 13 es
        // el que sube: base …11E000, DLC …11F001): un mod
        // solo-DLC se rechazaba como de otro juego y el
        // DLC junto a la base se perdía sin la nota.
        // Título parseado una vez
        // (r156-08.2): esDLC revalidaba y
        // reparseaba el título del juego
        // por nombre candidato (hasta
        // 200 000) aunque nunca cambia en
        // la detección. Nil si no es hex16,
        // como la guarda de antes.
        let baseDLC: UInt64? = titulo.flatMap {
            esHex16(Substring($0))
                ? UInt64($0, radix: 16) : nil
        }
        func esDLC(_ id: some StringProtocol) -> Bool {
            // Hex16 en los dos lados, como addOnIndex del
            // original (matches "[0-9A-Fa-f]{16}" de nombre
            // y título): sin él, una carpeta/nombre con
            // ceros a la izquierda, signo «+» o 15 dígitos
            // valía como DLC y su romfs salía de la SD o
            // dejaba de aplicarse al juego base (r54).
            guard let base = baseDLC,
                  esHex16(Substring(id))
            else { return false }
            // Parseo por bytes (r159-08.3):
            // String(id) copiaba el hex16 por
            // nombre candidato (hasta 200 000
            // con romfs) solo para parsearlo;
            // ya validado hex16, el nibble es
            // directo y da el mismo valor.
            var v: UInt64 = 0
            for byte in id.utf8 {
                v = v << 4 | UInt64(
                    byte <= 57 ? byte - 48
                        : byte <= 70 ? byte - 55
                        : byte - 87)
            }
            return (v & ~UInt64(0xFFF))
                == (base & ~UInt64(0xFFF)) &+ 0x1000
                && (v & 0xFFF) != 0
        }
        // Carpeta de DLC suelta junto a la disposición
        // (<DLC>/romfs/…, addOnFolders del original): es
        // del add-on en cualquier disposición, no SD. La
        // carpeta propia y el envoltorio Yuzu ya la
        // apartaban, pero junto a atmosphere/ o a un
        // exefs_patches/ de raíz entraba entera como
        // tarjeta SD y su romfs se servía desde la SD,
        // sin la nota de DLC.
        var carpetasDLCSueltas: Set<String> = []
        // Primera carpeta ya juzgada
        // (r158-08.3): se copiaba a
        // String, se parseaba como DLC y
        // se subía a mayúsculas por
        // nombre (200 000 con la misma
        // carpeta DLC) para insertarla en
        // un conjunto que ya la tenía.
        var primerasVistas: Set<Substring> = []
        // Sin título hex16 esDLC es siempre
        // falso (r159-08.5): la pasada entera
        // (200 000 nombres, corte y prefijo
        // romfs/ por nombre) no podía dar
        // ninguna carpeta suelta.
        // Por índices y barra por byte 47
        // (r201-08.2): el for copiaba cada
        // nombre (hasta 200 000) y
        // firstIndex buscaba la barra por
        // grafemas; el resto sale del sitio.
        for indiceNombre in limpios.indices
        where baseDLC != nil {
            guard let corte = limpios[indiceNombre]
                    .utf8.firstIndex(of: 47),
                  limpios[indiceNombre][
                    limpios[indiceNombre].utf8
                        .index(after: corte)...]
                      .hasPrefix("romfs/")
            else { continue }
            // Solo un hex16 puede ser DLC: copiar y
            // parsear la primera carpeta de cada
            // nombre sobraba (r94).
            // Por prefijo (r177-08.4), como esHex16.
            guard limpios[indiceNombre][..<corte]
                    .utf8.prefix(17).count == 16,
                  primerasVistas.insert(
                    limpios[indiceNombre][..<corte])
                    .inserted
            else { continue }
            let primera = String(
                limpios[indiceNombre][..<corte])
            if esDLC(primera) {
                // En mayúsculas y sin duplicados: la misma
                // carpeta DLC en las dos cajas entraba dos
                // veces en la lista de DLC, y un archivo
                // suyo bajo la otra caja («<dlc>/engage/…»)
                // no se reconocía como de la carpeta DLC y
                // entraba como tarjeta SD.
                carpetasDLCSueltas.insert(
                    mayusculasASCII(primera))
            }
        }
        // Ordenado solo si se usa
        // (r158-08.7): otro juego/rechazo
        // volvían sin mirarlo.
        var dlcSueltos: [String] {
            carpetasDLCSueltas.sorted()
        }
        // Unión sin concatenar (r156-08.7):
        // Array(Set(a + b)) copiaba las dos
        // listas antes del conjunto en cada
        // disposición con DLC.
        func unionDLC(_ a: [String]) -> [String] {
            // Sin a, dlcSueltos ya va
            // ordenado y sin duplicados
            // (r158-08.7).
            if a.isEmpty { return dlcSueltos }
            var conjunto = Set(a)
            conjunto.formUnion(dlcSueltos)
            return conjunto.sorted()
        }
        // Primera carpeta juzgada una vez
        // (r159-08.1/08.2): envoltorios y los
        // filtros SD copiaban la primera
        // carpeta a String, la subían a
        // mayúsculas y la hasheaban por
        // nombre (200 000 con la misma
        // carpeta), también sin ninguna
        // carpeta DLC suelta, que es lo
        // normal. El conjunto no cambia
        // durante la detección; la memoria
        // va acotada y sin ella el veredicto
        // es el de siempre. Solo ASCII antes
        // de subir (r52): uppercased()
        // expande «\u{FB00}» a «FF» y una
        // carpeta con ligadura contaba como
        // la carpeta DLC suelta donde el
        // original la ve otra carpeta.
        var juicioCarpetaDLC: [Substring: Bool] = [:]
        func esCarpetaDLCJuzgada(
            _ primera: Substring) -> Bool {
            if carpetasDLCSueltas.isEmpty
                || primera.utf8.prefix(17).count != 16 {
                return false
            }
            if let juzgado = juicioCarpetaDLC[primera] {
                return juzgado
            }
            let veredicto = primera.utf8
                .allSatisfy { $0 < 0x80 }
                && carpetasDLCSueltas.contains(
                    mayusculasASCII(String(primera)))
            if juicioCarpetaDLC.count < 16384 {
                juicioCarpetaDLC[primera] = veredicto
            }
            return veredicto
        }
        func esDeCarpetaDLCSuelta(_ nombre: String) -> Bool {
            // Sin carpetas DLC no hay corte que
            // buscar (r160-08.6): firstIndex
            // escaneaba cada nombre de cada
            // filtro SD (200 000, varios por
            // disposición) también sin ninguna
            // carpeta suelta, que es lo normal.
            // Corte por byte (r199-08.4):
            // firstIndex buscaba la barra
            // por grafemas en cada nombre
            // de los filtros SD (200 000);
            // el byte 47 solo es «/».
            guard !carpetasDLCSueltas.isEmpty,
                  let corte = nombre.utf8
                      .firstIndex(of: 47)
            else { return false }
            return esCarpetaDLCJuzgada(nombre[..<corte])
        }
        // Las carpetas de la raíz de la SD junto a
        // atmosphere/ (engage/mods/… de Cobalt) son la SD
        // del mod, como sdcardFolders del original: no se
        // registraban y al escenificar se perdían en
        // silencio, con el romfs aplicado y su código sin
        // los archivos que lee de la tarjeta. Se recogen
        // en la pasada de solo-parches de abajo
        // (r185-08.4).
        var prefijoContents = "atmosphere/contents/"
        let titulosAmbos = titulosBajoAmbos()
        var titulosAtmosphere = titulosAmbos.atmosphere
        if titulosAtmosphere.isEmpty,
           !titulosAmbos.sueltos.isEmpty {
            prefijoContents = "contents/"
            titulosAtmosphere = titulosAmbos.sueltos
        }
        let dentroAtmosphere = prefijoContents.hasPrefix("atmosphere/")
        let prefijoParches = dentroAtmosphere
            ? "atmosphere/exefs_patches/" : "exefs_patches/"
        // Parches y SD en una pasada
        // (r184-08.3): la rama Atmosphère
        // buscaba parches con un contains
        // y la SD con un filter, dos
        // recorridos de los hasta
        // 200 000 nombres tras rellena.
        // Mismo veredicto y misma SD en
        // orden; sin atmosphere/ no hay
        // SD que recoger, como antes.
        func parchesYSD() -> (Bool, [String]) {
            if !dentroAtmosphere {
                // Por índices (r199-08.4):
                // contains copiaba cada
                // nombre (hasta 200 000).
                return (limpios.indices.contains {
                    esParcheEnConjunto(
                        limpios[$0][...],
                        prefijo: prefijoParches)
                }, [])
            }
            var parches = false
            var sd: [String] = []
            // Por índices y despacho por
            // byte (r199-08.4): el for
            // copiaba cada nombre y
            // hasSuffix/hasPrefix buscaban
            // por grafemas en los 200 000;
            // barra/punto son bytes y
            // atmosphere/ solo puede casar
            // empezando por «a».
            for indiceNombre in limpios.indices {
                // Como trozo (r204-08.9):
                // nombre copiaba cada
                // nombre limpio (hasta
                // 200 000) para juzgarlo;
                // el trozo lo comparte y la
                // copia solo entra si va a
                // la SD. Mismo juicio.
                let nombre = limpios[indiceNombre][...]
                if !parches,
                   esParcheEnConjunto(
                    nombre[...],
                    prefijo: prefijoParches) {
                    parches = true
                }
                if nombre.utf8.contains(47)
                    && nombre.utf8.last != 47
                    && !(nombre.utf8.first == 97
                         && nombre.hasPrefix(
                             "atmosphere/"))
                    && nombre.utf8.first != 46
                    && !esDeCarpetaDLCSuelta(
                        limpios[indiceNombre]) {
                    sd.append(String(nombre))
                }
            }
            return (parches, sd)
        }
        if !titulosAtmosphere.isEmpty {
            // Solo DLC con romfs, como addOnFolders del
            // original: una carpeta DLC de solo trucos no
            // es un mod de DLC que aplicar ni que anunciar.
            // En una pasada: buscar el romfs de cada título
            // recorriendo todos los nombres era cuadrático
            // con miles de carpetas contents/<title ID>/ en
            // un mod de 200.000 archivos.
            var dlcConRomfs: Set<String> = []
            // Título ya juzgado por Substring
            // (r159-08.3): el id se copiaba a
            // String, se parseaba y se subía a
            // mayúsculas por nombre con romfs
            // (200 000 del mismo DLC) para un
            // conjunto que ya lo tenía.
            var vistosDLCConRomfs: Set<Substring> = []
            // Resto por bytes (r160-08.3):
            // dropFirst contaba los grafemas del
            // prefijo por nombre bajo contents/
            // (hasta 200 000).
            let bytesPrefijoContents =
                prefijoContents.utf8.count
            // Por índices y barra por byte 47
            // (r201-08.3): el for copiaba cada
            // nombre (hasta 200 000) para
            // juzgar su prefijo y firstIndex
            // buscaba la barra por grafemas.
            for indiceNombre in limpios.indices
            where limpios[indiceNombre]
                .hasPrefix(prefijoContents) {
                let resto = limpios[indiceNombre][
                    limpios[indiceNombre].utf8.index(
                        limpios[indiceNombre]
                            .utf8.startIndex,
                        offsetBy: bytesPrefijoContents)...]
                guard let corte = resto.utf8
                        .firstIndex(of: 47),
                      resto[..<corte].utf8.prefix(17).count
                          == 16,
                      resto[resto.utf8
                          .index(after: corte)...]
                          .hasPrefix("romfs/"),
                      vistosDLCConRomfs.insert(
                          resto[..<corte]).inserted
                else { continue }
                // Copia solo si es DLC
                // (r160-08.3): el id se copiaba a
                // String por título nuevo aunque
                // no fuera DLC de este juego.
                if esDLC(resto[..<corte]) {
                    dlcConRomfs.insert(mayusculasASCII(
                        String(resto[..<corte])))
                }
            }
            // Mayúsculas una vez por título (r94):
            // filter+map+first las recalculaban con
            // el uppercased Unicode, y puede haber
            // 195.905 títulos bajo contents/.
            // Son hex16 ASCII: mayusculasASCII da
            // lo mismo.
            // Una pasada (r157-08.4): map
            // de mayúsculas, filter de DLC
            // y dos firstIndex recorrían
            // los títulos (hasta 195 905)
            // cuatro veces y retenían el
            // array de mayúsculas entero.
            // Mismos dlcs en orden, mismo
            // base/DLC primero y mismo
            // primer título de otro juego.
            var dlcs: [String] = []
            var iBase: Int?
            var iDlc: Int?
            var primerMayus = ""
            // Por índices (r201-08.4):
            // enumerated copiaba cada título
            // (hasta 195 905) para subirlo a
            // mayúsculas; se lee en el sitio.
            for indice in titulosAtmosphere.indices {
                let mayus = mayusculasASCII(
                    titulosAtmosphere[indice])
                if indice == 0 {
                    primerMayus = mayus
                }
                if dlcConRomfs.contains(mayus) {
                    dlcs.append(mayus)
                    if iDlc == nil { iDlc = indice }
                }
                if iBase == nil, mayus == titulo {
                    iBase = indice
                }
            }
            if let iBase {
                let base = titulosAtmosphere[iBase]
                var d = Disposicion(
                    nombre: "Atmosphère",
                    raiz: "\(prefijoContents)\(base)/")
                d.dlc = unionDLC(dlcs)
                d.porTitleID = true
                rellena(&d, raiz: d.raiz,
                        juzgarParches: false)
                d.prefijoParches = prefijoParches
                let parchesSD = parchesYSD()
                d.parchesExefs = parchesSD.0
                if dentroAtmosphere {
                    d.archivosSD = parchesSD.1
                }
                return d
            }
            // Con el conjunto dlcConRomfs, no la lista
            // dlcs: contains por título ajeno era
            // cuadrático (802 M de comparaciones con
            // 195.905 títulos antes de 4.095 DLC, r71).
            if let iDlc {
                let dlc = titulosAtmosphere[iDlc]
                var d = Disposicion(
                    nombre: "Atmosphère",
                    raiz: "\(prefijoContents)\(dlc)/")
                d.dlc = unionDLC(dlcs)
                d.soloDLC = true
                d.dlcSinExefs = true
                rellena(&d, raiz: d.raiz,
                        juzgarParches: false)
                // Su exefs/cheats no son del mod; los
                // parches que cuentan son los de
                // atmosphere/exefs_patches/, abajo.
                d.tieneExefs = false
                d.tieneTrucos = false
                d.prefijoParches = prefijoParches
                let parchesSD = parchesYSD()
                d.parchesExefs = parchesSD.0
                if dentroAtmosphere {
                    d.archivosSD = parchesSD.1
                }
                return d
            }
            var d = Disposicion(nombre: "Atmosphère", raiz: "")
            d.otroJuego = primerMayus
            return d
        }
        // Solo parches de Atmosphère (sin contents/): la
        // forma habitual de un parche de fps/resolución.
        // Caía en «Tarjeta SD» y el resumen no decía que
        // trae código, aunque al escenificar sí iban a la
        // zona de parches.
        // Parches y SD en una pasada
        // (r185-08.4), como la rama con
        // contents/ (r184-08.3): contains
        // buscaba parches y sdJuntoAtmosphere
        // filtraba la SD en dos recorridos
        // de los hasta 200 000 nombres.
        // Mismo veredicto y misma SD; sin
        // parches la SD recogida se tira,
        // como antes no se recogía.
        var hayParchesAtmosphere = false
        var sdAtmosphere: [String] = []
        // Por índices y despacho por byte
        // (r199-08.5), como parchesYSD:
        // copia y grafemas por nombre
        // (hasta 200 000) en esta pasada.
        for indiceNombre in limpios.indices {
            // Como trozo (r204-08.9), como arriba.
            let nombre = limpios[indiceNombre][...]
            if !hayParchesAtmosphere,
               esParcheEnConjunto(
                   nombre[...],
                   prefijo: "atmosphere/exefs_patches/") {
                hayParchesAtmosphere = true
            }
            if nombre.utf8.contains(47)
                && nombre.utf8.last != 47
                && !(nombre.utf8.first == 97
                     && nombre.hasPrefix(
                         "atmosphere/"))
                && nombre.utf8.first != 46
                && !esDeCarpetaDLCSuelta(
                    limpios[indiceNombre]) {
                sdAtmosphere.append(String(nombre))
            }
        }
        if hayParchesAtmosphere {
            var d = Disposicion(nombre: "Atmosphère",
                                raiz: "atmosphere/")
            d.parchesExefs = true
            d.prefijoParches = "atmosphere/exefs_patches/"
            d.dlc = dlcSueltos
            d.archivosSD = sdAtmosphere
            return d
        }
        var variosRyujinx = false
        let rechazoVariosRyujinx = "trae varios mods Ryujinx "
            + "de este juego y hay que elegir uno: añade la "
            + "carpeta de un solo mod (mods/contents/"
            + "<title ID>/<mod>/), no el paquete entero"
        // Ryujinx: mods/contents/<title ID>/<mod>/… Un solo
        // mod, como el original: con varios, elegir el
        // primero en silencio aplicaba otro mod.
        var ryujinx: [(titulo: String, mod: String)] = []
        // Clave par (r157-08.9): la
        // clave concatenada con \u{1}
        // asignaba una cadena por
        // nombre bajo mods/contents/
        // (hasta 200 000) solo para el
        // conjunto de vistos.
        // Clave por Substring
        // (r158-08.2): titulo/mod se
        // copiaban a String por nombre
        // bajo mods/contents/ (200 000)
        // antes de saber si la pareja era
        // nueva; solo se copia la que
        // entra en la lista.
        struct ClaveRyujinx: Hashable {
            let titulo: Substring
            let mod: Substring
        }
        var ryujinxVistos: Set<ClaveRyujinx> = []
        var ryujinxDLCConRomfs: Set<ClaveRyujinx> = []
        // esDLC memoizado por título
        // (r160-08.4): se revalidaba y
        // reparseaba el hex16 por nombre con
        // romfs (200 000 del mismo DLC).
        var dlcRyujinxVistos: [Substring: Bool] = [:]
        func esDLCRyujinx(_ titulo: Substring) -> Bool {
            if let visto = dlcRyujinxVistos[titulo] {
                return visto
            }
            let veredicto = esDLC(titulo)
            if dlcRyujinxVistos.count < 16384 {
                dlcRyujinxVistos[titulo] = veredicto
            }
            return veredicto
        }
        // Por índices (r200-08.2): el for copiaba cada
        // nombre (hasta 200 000) para juzgar su
        // prefijo, y hasSuffix buscaba la barra final
        // por grafemas; el byte 47 final dice lo mismo.
        for indiceNombre in limpios.indices
        where limpios[indiceNombre]
            .hasPrefix("mods/contents/") {
            // Primeros tramos sin split
            // (r159-08.4): split asignaba el
            // array y sus substrings por
            // nombre bajo mods/contents/
            // (hasta 200 000). Mismos tramos
            // no vacíos que split, parando en
            // el cuarto: solo mandan cuántos
            // hay (≥2/≥3/≥4) y los tres
            // primeros.
            // Por bytes, como esParche
            // (r185-08.10).
            let restoRyujinx = limpios[indiceNombre][
                limpios[indiceNombre].utf8.index(
                    limpios[indiceNombre].utf8.startIndex,
                    offsetBy: "mods/contents/"
                        .utf8.count)...]
            var parte0: Substring?
            var parte1: Substring?
            var parte2: Substring?
            var cuentaPartes = 0
            var inicioTramo = restoRyujinx.startIndex
            while inicioTramo < restoRyujinx.endIndex,
                  cuentaPartes < 4 {
                let corteTramo = restoRyujinx[inicioTramo...]
                    .firstIndex(of: "/")
                    ?? restoRyujinx.endIndex
                let tramo = restoRyujinx[
                    inicioTramo..<corteTramo]
                if !tramo.isEmpty {
                    switch cuentaPartes {
                    case 0: parte0 = tramo
                    case 1: parte1 = tramo
                    case 2: parte2 = tramo
                    default: break
                    }
                    cuentaPartes += 1
                }
                if corteTramo == restoRyujinx.endIndex {
                    break
                }
                inicioTramo = restoRyujinx
                    .index(after: corteTramo)
            }
            // Solo carpetas de mod: un archivo suelto
            // bajo el title ID (mods/contents/<title
            // ID>/README.txt) no es un segundo mod, y
            // contarlo rechazaba el único mod de verdad
            // (el original lista directorios). Es carpeta
            // si hay algo dentro o el nombre la cierra.
            guard cuentaPartes >= 2,
                  let tituloParte = parte0,
                  let modParte = parte1,
                  esHex16(tituloParte),
                  cuentaPartes >= 3
                      || limpios[indiceNombre]
                          .utf8.last == 47
            else { continue }
            let clave = ClaveRyujinx(
                titulo: tituloParte, mod: modParte)
            if ryujinxVistos.insert(clave).inserted {
                ryujinx.append((String(tituloParte),
                                String(modParte)))
            }
            if cuentaPartes >= 3, parte2 == "romfs",
               cuentaPartes >= 4
                   || limpios[indiceNombre]
                       .utf8.last == 47,
               esDLCRyujinx(tituloParte) {
                ryujinxDLCConRomfs.insert(clave)
            }
        }
        if !ryujinx.isEmpty {
            // Mayúsculas una vez por entrada (r94):
            // deEste, modsPorTitulo, deDLC y dlcs
            // las recalculaban cada uno. Hex16
            // ASCII, como arriba.
            // Mayúsculas, cuenta de este y
            // mods por título en una pasada
            // (r157-08.9): map, el bucle de
            // este y el de modsPorTitulo
            // recorrían las parejas tres
            // veces. Mismos valores.
            var ryujinxMayus: [String] = []
            ryujinxMayus.reserveCapacity(ryujinx.count)
            var deEsteCuenta = 0
            var deEstePrimero: (titulo: String, mod: String)?
            var modsPorTitulo: [String: Int] = [:]
            // Por índices (r201-08.5): el for
            // copiaba cada pareja título/mod
            // (hasta 200 000) para leer su
            // título; la copia solo entra si
            // es la primera de este juego.
            for indice in ryujinx.indices {
                let mayus = mayusculasASCII(
                    ryujinx[indice].titulo)
                ryujinxMayus.append(mayus)
                modsPorTitulo[mayus, default: 0] += 1
                if mayus == titulo {
                    deEsteCuenta += 1
                    if deEstePrimero == nil {
                        deEstePrimero = ryujinx[indice]
                    }
                }
            }
            // Los DLC en forma Ryujinx (mods/contents/
            // <DLC>/<mod>/romfs, addOnFolders del
            // original): solo-DLC se rechazaba como de
            // otro juego y junto a la base su romfs se
            // perdía sin nota.
            // Con el conjunto de la pasada de arriba:
            // buscar cada DLC en todos los nombres era
            // cuadrático con miles de mods Ryujinx.
            // Un DLC con varios mods bajo su title ID no
            // es un add-on que elegir en silencio: el
            // original solo toma el DLC con un solo mod
            // (mods.length == 1 por title ID). Varios
            // title ID de DLC con un mod cada uno sí.
            // Sin array de índices ni clave
            // concatenada (r157-08.9):
            // filter retenía los índices
            // DLC y concatenaba la clave
            // por pareja para preguntar al
            // conjunto; solo se usan el
            // conjunto de títulos y el
            // primer DLC.
            var conjuntoDLC: Set<String> = []
            var primeroDLCIndice: Int?
            // Por índices (r202-08.7):
            // enumerated copiaba cada pareja
            // título/mod (hasta 200 000) y
            // allSatisfy otra vez para leer
            // su título. Mismo conjunto DLC.
            for indice in ryujinx.indices
            where modsPorTitulo[ryujinxMayus[indice]]
                    == 1
                && ryujinxDLCConRomfs.contains(
                    ClaveRyujinx(
                        titulo: Substring(
                            ryujinx[indice].titulo),
                        mod: Substring(
                            ryujinx[indice].mod))) {
                conjuntoDLC.insert(ryujinxMayus[indice])
                if primeroDLCIndice == nil {
                    primeroDLCIndice = indice
                }
            }
            let dlcsRyujinx = conjuntoDLC.sorted()
            if deEsteCuenta == 1, let unico = deEstePrimero {
                var d = Disposicion(
                    nombre: "Ryujinx (\(unico.mod))",
                    raiz: "mods/contents/\(unico.titulo)/\(unico.mod)/")
                d.dlc = unionDLC(dlcsRyujinx)
                d.porTitleID = true
                rellena(&d, raiz: d.raiz)
                return d
            }
            if deEsteCuenta == 0,
               let primeroDLC = primeroDLCIndice
                   .map({ ryujinx[$0] }) {
                var d = Disposicion(
                    nombre: "Ryujinx (\(primeroDLC.mod))",
                    raiz: "mods/contents/\(primeroDLC.titulo)"
                        + "/\(primeroDLC.mod)/")
                d.dlc = unionDLC(dlcsRyujinx)
                d.soloDLC = true
                d.dlcSinExefs = true
                rellena(&d, raiz: d.raiz,
                        juzgarParches: false)
                d.tieneExefs = false
                d.tieneTrucos = false
                d.parchesExefs = false
                return d
            }
            if deEsteCuenta == 0, let primero = ryujinx.first {
                // Solo DLC con varios mods por title ID:
                // no es otro juego, es un paquete del que
                // hay que elegir; el original sigue a las
                // demás disposiciones y si no hay otra lo
                // rechaza. Otro title ID sí es otro juego.
                // Memoizado por título
                // (r185-08.6): esDLC revalidaba
                // y reparseaba el hex16 por
                // pareja, también las ya
                // juzgadas con romfs arriba.
                // Mismo veredicto.
                if !ryujinx.indices.contains(where: {
                    !esDLCRyujinx(Substring(
                        ryujinx[$0].titulo))
                }) {
                    variosRyujinx = true
                } else {
                    var d = Disposicion(nombre: "Ryujinx", raiz: "")
                    d.otroJuego = mayusculasASCII(
                        primero.titulo)
                    return d
                }
            }
            if deEsteCuenta > 1 {
                // Varios mods de este juego: no se elige
                // ninguno, pero una disposición de la raíz
                // (romfs/ a secas junto a mods/) sigue
                // valiendo, como el original, que tras
                // Ryujinx prueba la carpeta propia y el
                // envoltorio. Sin otra, rechazo con motivo
                // más abajo, nunca SD ni desenvolver
                // «mods/» como si fuera Atmosphère.
                variosRyujinx = true
            }
        }
        // Carpeta propia o envoltorio Yuzu/Eden: romfs/exefs/cheats
        // en la raíz o bajo una sola carpeta.
        func raizConMod(_ prefijo: String) -> Bool {
            // Como detectHere: romfs/ vale vacío, pero
            // exefs/cheats exigen hasFiles; un zip con
            // solo «exefs/» se registraba como carpeta
            // propia y el original lo rechaza sin mod.
            // Prefijos una vez y sin contar grafemas
            // de cada nombre (r94): se concatenaban
            // tres cadenas por nombre en el contains.
            let romfs = prefijo + "romfs/"
            let exefs = prefijo + "exefs/"
            let cheats = prefijo + "cheats/"
            // Despacho por el byte tras el
            // prefijo (r160-08.5): los tres
            // hasPrefix y los dropFirst por
            // grafemas se probaban en cada nombre
            // (200 000) aunque el primer byte ya
            // descartaba casi todos. «Algo tras»
            // por bytes: el resto no vacío tras
            // exefs//cheats/ en bytes dice lo
            // mismo que dropFirst vacío.
            let bytesPrefijo = prefijo.utf8.count
            // Por índices (r200-08.3): contains copiaba
            // cada nombre (hasta 200 000) para juzgar
            // su prefijo; el resto sale del sitio.
            return limpios.indices.contains {
                indiceNombre in
                guard limpios[indiceNombre]
                          .hasPrefix(prefijo)
                else { return false }
                let resto = limpios[indiceNombre][
                    limpios[indiceNombre].utf8.index(
                        limpios[indiceNombre]
                            .utf8.startIndex,
                        offsetBy: bytesPrefijo)...]
                switch resto.utf8.first {
                case 114:  // r
                    return resto.hasPrefix("romfs/")
                case 101:  // e
                    // «Algo tras» por prefijo
                    // (r177-08.5): count recorría el
                    // resto entero de la ruta por
                    // nombre (hasta 200 000) para
                    // mirar si pasaba del prefijo.
                    return resto.hasPrefix("exefs/")
                        && resto.utf8.prefix(7).count > 6
                case 99:  // c
                    return resto.hasPrefix("cheats/")
                        && resto.utf8.prefix(8).count > 7
                default:
                    return false
                }
            }
        }
        if raizConMod("") {
            var d = Disposicion(nombre: "Carpeta propia", raiz: "")
            rellena(&d, raiz: "")
            // Carpeta de DLC junto a la propia
            // (<DLC>/romfs/…): es del add-on, como en el
            // envoltorio Yuzu (addOnFolders); aquí entraba
            // entera como archivos de tarjeta SD y su
            // romfs se servía desde la SD, sin la nota de
            // DLC que sí llevan las demás disposiciones.
            d.dlc = dlcSueltos
            // exefs_patches/ no es SD: va a la zona de
            // parches al escenificar y contarlo también
            // como SD inflaba el resumen.
            // Por índices (r200-08.4): filter copiaba
            // cada nombre (hasta 200 000); la copia
            // solo entra en la SD, y la barra final
            // se mira por el byte 47.
            d.archivosSD = []
            // En el sitio (r203-08.6):
            // indices.filter+map montaban el
            // array de índices entero (hasta
            // 200 000) antes de la SD; la
            // copia solo entra si es SD.
            for indiceNombre in limpios.indices {
                // Despacho por el primer byte
                // (r162-08.1): los seis hasPrefix
                // se probaban en cada nombre
                // (hasta 200 000) aunque el
                // primer byte ya descartaba casi
                // todos, como raizConMod (r160).
                // El paquete Ryujinx de varios
                // mods junto a la carpeta propia
                // no es SD: el original lo ignora
                // al tomar la raíz, y aquí entraba
                // entero en la tarjeta.
                switch limpios[indiceNombre].utf8.first {
                case 114:  // r
                    if limpios[indiceNombre].hasPrefix("romfs/") {
                        continue
                    }
                case 101:  // e
                    if limpios[indiceNombre].hasPrefix("exefs/")
                        || limpios[indiceNombre].hasPrefix(
                            "exefs_patches/") {
                        continue
                    }
                case 99:  // c
                    if limpios[indiceNombre].hasPrefix("cheats/") {
                        continue
                    }
                case 97:  // a
                    if limpios[indiceNombre].hasPrefix("atmosphere/") {
                        continue
                    }
                case 109:  // m
                    if variosRyujinx
                        && limpios[indiceNombre].hasPrefix(
                            "mods/contents/") {
                        continue
                    }
                default:
                    break
                }
                if !esDeCarpetaDLCSuelta(limpios[indiceNombre])
                    && limpios[indiceNombre].utf8.contains(47)
                    && limpios[indiceNombre].utf8.last != 47 {
                    d.archivosSD.append(limpios[indiceNombre])
                }
            }
            d.prefijoParches = "exefs_patches/"
            // La carpeta elegida se llama como un DLC del
            // juego (contents/<DLC>/ elegida a secas): su
            // romfs es del DLC, no del base (pickAddOn del
            // original); se aplicaba al juego base.
            if d.tieneRomfs, let nombreElegido,
               esDLC(nombreElegido) {
                d.dlc = [mayusculasASCII(nombreElegido)]
                d.soloDLC = true
            }
            return d
        }
        // En una pasada: probar cada primera carpeta
        // contra todos los nombres era cuadrático (decenas
        // de miles de carpetas en un zip/carpeta colgaban
        // registrar y escenificar el mod).
        // Carpetas con nombre de DLC y romfs dentro son
        // del DLC, no un envoltorio más (addOnFolders):
        // junto a un mod Yuzu hacían dos envoltorios y el
        // mod entero se rechazaba, y a secas su romfs se
        // aplicaba al juego base.
        let carpetasDLC = carpetasDLCSueltas
        // Por Substring (r158-08.4): la
        // primera carpeta se copiaba a
        // String por nombre candidato
        // (200 000 con el mismo
        // envoltorio) para un conjunto
        // que ya la tenía.
        var envoltoriosSet: Set<Substring> = []
        // Por índices (r200-08.5): el for copiaba cada
        // nombre (hasta 200 000) para buscar su
        // primera carpeta; los trozos salen del sitio.
        for indiceNombre in limpios.indices {
            guard let corte = limpios[indiceNombre]
                      .firstIndex(of: "/")
            else { continue }
            let resto = limpios[indiceNombre][
                limpios[indiceNombre]
                    .index(after: corte)...]
            // También el envoltorio de solo parches
            // (<mod>/exefs_patches/<conjunto>/<archivo>,
            // hasIps del original): sin esto, junto a
            // una carpeta SD caía en «Tarjeta SD» y el
            // parche se escenificaba como archivo SD.
            // Despacho por el primer byte y
            // «algo tras» por bytes (r162-08.2):
            // los cuatro hasPrefix y los
            // dropFirst por grafemas se probaban
            // en cada nombre con carpeta (hasta
            // 200 000). Tras un prefijo ASCII,
            // resto no vacío en bytes dice lo
            // mismo que dropFirst vacío.
            let esEnvoltorio: Bool
            switch resto.utf8.first {
            case 114:  // r
                esEnvoltorio = resto.hasPrefix("romfs/")
            case 101:  // e
                esEnvoltorio =
                    (resto.hasPrefix("exefs/")
                        && resto.utf8.prefix(7).count > 6)
                    // Prefiltro (r94): construir el
                    // prefijo concatenando por nombre
                    // que ni trae exefs_patches/.
                    // El resto con prefijo fijo
                    // (r157-08.10): se concatenaba
                    // la primera carpeta por
                    // nombre candidato solo para
                    // recortarla dentro; el resto
                    // tras la barra da el mismo
                    // tramo de conjunto/archivo.
                    || (resto.hasPrefix("exefs_patches/")
                        && esParcheEnConjunto(
                            resto,
                            prefijo: "exefs_patches/"))
            case 99:  // c
                esEnvoltorio = resto.hasPrefix("cheats/")
                    && resto.utf8.prefix(8).count > 7
            default:
                esEnvoltorio = false
            }
            guard esEnvoltorio else { continue }
            let primera = limpios[indiceNombre][..<corte]
            guard primera != "atmosphere",
                  // Carpeta DLC juzgada una vez
                  // (r159-08.1), como en los
                  // filtros SD.
                  !esCarpetaDLCJuzgada(primera)
            else { continue }
            envoltoriosSet.insert(primera)
            // Con dos ya no hay envoltorio
            // único (r185-08.2): se seguían
            // juzgando los hasta 200 000
            // nombres restantes aunque
            // abajo solo mandan cuenta==1,
            // cuenta>1 y cuenta==0, como
            // ya corta desenvolver. Mismo
            // rechazo/nil.
            if envoltoriosSet.count > 1 { break }
        }
        // ¿Cuelga de una carpeta DLC? Por el primer
        // componente, no probando cada carpeta DLC contra
        // cada nombre (miles de DLC × 200.000 nombres).
        func esDeCarpetaDLC(_ nombre: String) -> Bool {
            // Mismo conjunto y mismo juicio
            // memoizado que esDeCarpetaDLCSuelta
            // (r159-08.2): carpetasDLC es
            // carpetasDLCSueltas. Y la misma
            // guarda de vacío (r160-08.6).
            // Corte por byte (r199-08.4):
            // firstIndex buscaba la barra
            // por grafemas en cada nombre
            // de los filtros SD (200 000);
            // el byte 47 solo es «/».
            guard !carpetasDLCSueltas.isEmpty,
                  let corte = nombre.utf8
                      .firstIndex(of: 47)
            else { return false }
            return esCarpetaDLCJuzgada(nombre[..<corte])
        }
        // Exactamente un envoltorio, como el original: con
        // dos, el alfabético no es «el» mod.
        // Sin ordenar (r156-08.8): solo
        // mandan la cuenta y, si hay uno,
        // ese; sorted ordenaba todas las
        // carpetas candidatas por registro.
        if envoltoriosSet.count == 1,
           let primeraSub = envoltoriosSet.first {
            let primera = String(primeraSub)
            var d = Disposicion(nombre: "Yuzu/Eden (\(primera))",
                                raiz: primera + "/")
            // Lo de fuera del envoltorio con carpeta es SD,
            // como en la carpeta propia (antes se perdía).
            // Por índices (r200-08.6), como la
            // carpeta propia: filter copiaba cada
            // nombre (hasta 200 000) y hasSuffix
            // buscaba la barra por grafemas.
            d.archivosSD = []
            // En el sitio (r203-08.7):
            // indices.filter+map montaban el
            // array de índices entero (hasta
            // 200 000) antes de la SD; la
            // copia solo entra si es SD.
            for indiceNombre in limpios.indices {
                // Guardas baratas y despacho por
                // el primer byte (r186-08.9),
                // como la carpeta propia
                // (r162-08.1): los tres hasPrefix
                // y el juicio DLC (corte y
                // conjunto) se pagaban por
                // nombre (hasta 200 000)
                // también sin barra o en
                // carpeta. Mismos archivos SD.
                guard limpios[indiceNombre].utf8.contains(47),
                      limpios[indiceNombre].utf8.last != 47,
                      !limpios[indiceNombre].hasPrefix(d.raiz)
                else { continue }
                switch limpios[indiceNombre].utf8.first {
                case 101:  // e
                    if limpios[indiceNombre].hasPrefix(
                        "exefs_patches/") {
                        continue
                    }
                case 97:  // a
                    if limpios[indiceNombre].hasPrefix(
                        "atmosphere/") {
                        continue
                    }
                case 109:  // m
                    if variosRyujinx,
                       limpios[indiceNombre].hasPrefix(
                        "mods/contents/") {
                        continue
                    }
                default:
                    break
                }
                if !esDeCarpetaDLC(limpios[indiceNombre]) {
                    d.archivosSD.append(limpios[indiceNombre])
                }
            }
            d.dlc = dlcSueltos
            // Envoltorio con el title ID: nombra el
            // juego como contents/<title ID>/. Solo
            // ASCII (r52): «\u{FB00}» + 14 hex subía a
            // este title ID y el envoltorio nombraba
            // el juego donde el original lo ve otra
            // carpeta.
            d.porTitleID = primera.utf8.allSatisfy {
                $0 < 0x80
            }
                && mayusculasASCII(primera) == titulo
            rellena(&d, raiz: d.raiz)
            // La carpeta/zip elegido se llama como un DLC
            // y dentro va un envoltorio con romfs/: como
            // en la carpeta propia, su romfs es del DLC,
            // no del base. Sin esto, contents/<DLC>/
            // elegido a secas se apartaba y el mismo
            // contenido con una carpeta de más se aplicaba
            // al juego base.
            if d.tieneRomfs, let nombreElegido,
               esDLC(nombreElegido) {
                d.dlc = [mayusculasASCII(nombreElegido)]
                d.soloDLC = true
            }
            return d
        }
        if envoltoriosSet.count > 1 {
            if variosRyujinx {
                var d = Disposicion(nombre: "Ryujinx", raiz: "")
                d.rechazo = rechazoVariosRyujinx
                return d
            }
            return nil
        }
        // min() y no sorted().first (r88): solo se usa
        // la primera carpeta DLC y ordenar el conjunto
        // entero al registrar el mod sobraba.
        if envoltoriosSet.isEmpty, let carpetaDLC = carpetasDLC
            .min() {
            var d = Disposicion(
                nombre: "Yuzu/Eden (\(carpetaDLC))",
                raiz: carpetaDLC + "/")
            d.dlc = dlcSueltos
            d.soloDLC = true
            d.dlcSinExefs = true
            // Por índices (r200-08.7), como arriba.
            d.archivosSD = []
            // En el sitio (r203-08.8):
            // indices.filter+map montaban el
            // array de índices entero (hasta
            // 200 000) antes de la SD; la
            // copia solo entra si es SD.
            for indiceNombre in limpios.indices {
                // Gemelo de arriba (r186-08.9):
                // guardas baratas y despacho por
                // el primer byte, juicio DLC al
                // final. Mismos archivos SD.
                guard limpios[indiceNombre].utf8.contains(47),
                      limpios[indiceNombre].utf8.last != 47
                else { continue }
                switch limpios[indiceNombre].utf8.first {
                case 101:  // e
                    if limpios[indiceNombre].hasPrefix(
                        "exefs_patches/") {
                        continue
                    }
                case 97:  // a
                    if limpios[indiceNombre].hasPrefix(
                        "atmosphere/") {
                        continue
                    }
                case 109:  // m
                    if variosRyujinx,
                       limpios[indiceNombre].hasPrefix(
                        "mods/contents/") {
                        continue
                    }
                default:
                    break
                }
                if !esDeCarpetaDLC(limpios[indiceNombre]) {
                    d.archivosSD.append(limpios[indiceNombre])
                }
            }
            rellena(&d, raiz: d.raiz,
                    juzgarParches: false)
            d.tieneExefs = false
            d.tieneTrucos = false
            d.parchesExefs = false
            return d
        }
        // Solo exefs_patches/ en la raíz (parche suelto en
        // su carpeta): caía en «Tarjeta SD» sin decir que
        // trae código.
        // Parches y SD en una pasada
        // (r185-08.5), como arriba:
        // contains + filter recorrían
        // dos veces los hasta 200 000
        // nombres. Mismo veredicto y
        // misma SD en orden.
        var hayParchesRaiz = false
        var sdParchesRaiz: [String] = []
        // Por índices (r200-08.8): el for copiaba cada
        // nombre (hasta 200 000) y hasSuffix buscaba
        // la barra final por grafemas; la copia solo
        // entra en la SD y el byte 47 final manda.
        for indiceNombre in limpios.indices {
            if !hayParchesRaiz,
               esParcheEnConjunto(
                   limpios[indiceNombre][...],
                   prefijo: "exefs_patches/") {
                hayParchesRaiz = true
            }
            if !limpios[indiceNombre]
                    .hasPrefix("exefs_patches/")
                && !limpios[indiceNombre]
                    .hasPrefix("atmosphere/")
                && !esDeCarpetaDLCSuelta(
                    limpios[indiceNombre])
                && !(variosRyujinx
                     && limpios[indiceNombre]
                         .hasPrefix("mods/contents/"))
                && limpios[indiceNombre].utf8.contains(47)
                && limpios[indiceNombre]
                    .utf8.last != 47 {
                sdParchesRaiz.append(limpios[indiceNombre])
            }
        }
        if hayParchesRaiz {
            var d = Disposicion(nombre: "Parches exefs", raiz: "")
            d.parchesExefs = true
            d.prefijoParches = "exefs_patches/"
            d.dlc = dlcSueltos
            d.archivosSD = sdParchesRaiz
            return d
        }
        if variosRyujinx {
            var d = Disposicion(nombre: "Ryujinx", raiz: "")
            d.rechazo = rechazoVariosRyujinx
            return d
        }
        // Solo carpetas de tarjeta SD (p. ej. engage/mods/<nombre>/).
        // atmosphere/ nunca es SD (sdcardFolders del
        // original la salta): un parche suelto o hondo
        // bajo atmosphere/exefs_patches/ entraba como
        // archivo SD y se servía en la tarjeta.
        // Por índices (r200-08.9): filter copiaba cada
        // nombre (hasta 200 000) y hasSuffix buscaba
        // la barra por grafemas; la copia solo entra
        // en la SD y el byte 47 final manda.
        // En el sitio (r203-08.9):
        // indices.filter+map montaban el
        // array de índices entero (hasta
        // 200 000) antes de la SD; la
        // copia solo entra si es SD.
        var conCarpeta: [String] = []
        for indiceNombre in limpios.indices
        where limpios[indiceNombre].utf8.contains(47)
            && limpios[indiceNombre].utf8.last != 47
            && !limpios[indiceNombre]
                .hasPrefix("atmosphere/") {
            conCarpeta.append(limpios[indiceNombre])
        }
        if !conCarpeta.isEmpty {
            var d = Disposicion(nombre: "Tarjeta SD", raiz: "")
            d.archivosSD = conCarpeta
            return d
        }
        // Parche suelto .ips/.pchtxt/.mncf en la raíz.
        // Bajo atmosphere/ a cualquier profundidad no
        // es un parche suelto: se registraba como
        // «Parche» y al escenificar no entraba en
        // ninguna zona.
        // Por índices (r200-08.9): contains copiaba
        // cada nombre (hasta 200 000) para juzgar
        // prefijo y sufijo.
        if limpios.indices.contains(where: {
            // Sufijo por la cola (r94), no plegar
            // cada nombre entero.
            !limpios[$0].hasPrefix("atmosphere/")
                && algunSufijoPlegadoAPFS(
                    limpios[$0],
                    [".ips", ".ips32", ".pchtxt",
                     ".mncf"])
        }) {
            var d = Disposicion(nombre: "Parche", raiz: "")
            d.parchesExefs = true
            return d
        }
        return nil
        }
        // Plugin de Skyline en el romfs, esté bajo el
        // envoltorio que esté: «romfs/skyline/plugins/»
        // con un .nro dentro, como Mod.nros del original.
        // Un .nro en otra parte del romfs es un archivo
        // del juego y va por el overlay como datos. Se
        // mira sobre los nombres ya canonicalizados, sin
        // distinguir mayúsculas.
        // Perezoso (r157-08.5): se
        // escaneaban los 200 000 nombres
        // buscando skyline/.nro antes de
        // detectar, también cuando la
        // disposición salía nil y el
        // desenvolver tampoco daba nada:
        // nadie miraba el resultado.
        func codigoEnRomfs() -> Bool {
        // Por índices y barra por byte 47
        // (r201-08.6): contains copiaba
        // cada nombre (hasta 200 000) para
        // el prefiltro y el corte de tramo
        // buscaba la barra por grafemas.
        limpios.indices.contains { indiceNombre in
            // Sin copiar en minúsculas los hasta 200.000
            // nombres de un mod sin plugins: solo se parte
            // el que nombra skyline y un .nro.
            // «kyline» y no «skyline»: «ſkyline» no
            // contiene la s y el prefiltro lo dejaba
            // fuera antes de plegar (r55).
            // Prefiltro por bytes (r94), no dos
            // range(caseInsensitive) ICU por nombre.
            // «yline» y no «skyline»: «ſkyline» y
            // «sKyline» lo contienen en crudo.
            guard contieneYlineYNro(limpios[indiceNombre])
            else { return false }
            // Sin plegar el nombre entero ni
            // partirlo (r160-08.7): cada candidato
            // con «yline» y «.nro» (hasta 200 000
            // artesanales) pagaba el plegado ICU
            // de la ruta y el array de tramos.
            // Mismo veredicto que el split del
            // plegado: tramos no vacíos, el primer
            // «romfs» manda, los dos siguientes
            // skyline/plugins, al menos un tramo
            // más tras plugins y el último acaba
            // en «.nro». Solo se pliega el tramo
            // que puede casar (≤15 bytes, como
            // «exefs_patches» en limpios; «plugins»
            // con ſ son 8).
            var estado = 0  // 0 busca romfs, 1 skyline,
                            // 2 plugins, 3 tras plugins
            var trasPlugins = 0
            var ultimoEsNro = false
            var inicioParte = limpios[indiceNombre].startIndex
            while inicioParte
                < limpios[indiceNombre].endIndex {
                let corteParte = limpios[indiceNombre]
                    .utf8[inicioParte...]
                    .firstIndex(of: 47)
                    ?? limpios[indiceNombre].endIndex
                let parte = limpios[indiceNombre][
                    inicioParte..<corteParte]
                inicioParte = corteParte
                    < limpios[indiceNombre].endIndex
                    ? limpios[indiceNombre].utf8
                        .index(after: corteParte)
                    : limpios[indiceNombre].endIndex
                if parte.isEmpty { continue }
                ultimoEsNro =
                    sufijoPlegadoAPFS(parte, ".nro")
                // Sin copiar/plegar el ya minúscula
                // ASCII (r178-08.2), como en limpios.
                func esEstructural(
                    _ literal: String) -> Bool {
                    parte.utf8.prefix(16).count <= 15
                        && (parte.utf8.allSatisfy({
                                $0 < 128
                                    && !(65...90).contains($0)
                            })
                            ? parte == literal
                            : plegadoAPFS(String(parte))
                                == literal)
                }
                switch estado {
                case 0:
                    // Topes por prefijo (r177-08.3),
                    // como en limpios.
                    if esEstructural("romfs") {
                        estado = 1
                    }
                case 1:
                    estado = esEstructural("skyline")
                        ? 2 : 4
                case 2:
                    estado = esEstructural("plugins")
                        ? 3 : 4
                case 3:
                    trasPlugins += 1
                default:
                    break
                }
                if estado == 4 { return false }
            }
            return estado == 3 && trasPlugins >= 1
                && ultimoEsNro
        }
        }
        var exterior = detectar(limpios)
        if exterior != nil {
            exterior?.codigoEnRomfs = codigoEnRomfs()
        }
        if let d = exterior, d.nombre != "Tarjeta SD" {
            return d
        }
        // Descarga desempaquetada en una carpeta de más
        // (<nombre>/atmosphere/…, también junto a un
        // README): la única carpeta de dentro es el mod,
        // como ModImporter.detect. Sin esto su atmosphere/
        // entraba como archivos de SD, donde el juego no
        // lo lee, y el resumen decía «Tarjeta SD».
        // Con tope de envoltorios: a/a/a/…/romfs/x con
        // cientos de niveles (una ruta de 1 KiB) recursaba
        // cientos de veces copiando los hasta 200.000
        // nombres en cada nivel al registrar el mod, en el
        // hilo principal. Ocho envoltorios ya es de sobra
        // para una descarga desempaquetada de más.
        guard profundidad < 8 else { return exterior }
        // Por Substring (r158-08.4), como
        // los envoltorios: con una sola
        // carpeta se copiaba su nombre
        // por cada uno de los 200 000.
        var carpetas: Set<Substring> = []
        // Por índices y barra/punto por
        // byte (r201-08.7): el for copiaba
        // cada nombre (hasta 200 000) y
        // firstIndex/hasPrefix buscaban
        // por grafemas; la primera carpeta
        // sale del sitio. Vacía entra,
        // como con hasPrefix.
        for indiceNombre in limpios.indices {
            guard let corte = limpios[indiceNombre]
                    .utf8.firstIndex(of: 47)
            else { continue }
            let primera = limpios[indiceNombre][..<corte]
            if primera.utf8.first != 46 {
                carpetas.insert(primera)
                // Con dos ya no hay envoltorio único: no
                // hace falta contar las demás carpetas de
                // un mod de 200.000 nombres.
                if carpetas.count > 1 { return exterior }
            }
        }
        guard carpetas.count == 1,
              let envoltorioSub = carpetas.first
        else { return exterior }
        let envoltorio = String(envoltorioSub)
        let prefijo = envoltorio + "/"
        // Una pasada (r156-08.3): filter
        // retenía los nombres con prefijo
        // (hasta 200 000) y map los
        // recorría otra vez al desenvolver.
        var dentro: [String] = []
        dentro.reserveCapacity(limpios.count)
        // Por índices (r201-08.8): el for
        // copiaba cada nombre (hasta
        // 200 000) para juzgar su prefijo;
        // el resto sale del sitio.
        for indiceNombre in limpios.indices
        where limpios[indiceNombre]
            .hasPrefix(prefijo) {
            // Por bytes (r185-08.10): una
            // marca combinante tras la
            // barra se comía el primer
            // grafema de dentro.
            dentro.append(String(
                limpios[indiceNombre][
                    limpios[indiceNombre].utf8.index(
                        limpios[indiceNombre]
                            .utf8.startIndex,
                        offsetBy: prefijo.utf8.count)...]))
        }
        // El nombre elegido viaja al desenvolver: un
        // <DLC>.zip con doble envoltorio
        // (Descarga/MiMod/romfs/…) perdía su nombre en la
        // recursión y su romfs se aplicaba al juego base,
        // igual que una carpeta envoltorio llamada como
        // el DLC (<DLC>/MiMod/romfs/…) a secas. La
        // disposición explícita de dentro (contents/<base>/)
        // sigue mandando: solo la carpeta propia y el
        // envoltorio Yuzu miran este nombre.
        func esDLC(_ id: String) -> Bool {
            // Hex16 en los dos lados, como en detectar
            // (addOnIndex del original, r54).
            func esHex16(_ texto: String) -> Bool {
                // Tope por prefijo (r178-08.4):
                // count recorría entero el
                // envoltorio/título (hasta 1 KiB)
                // para exigir 16, y el envoltorio
                // DLC se subía con uppercased()
                // también ya en mayúsculas.
                texto.utf8.prefix(17).count == 16
                    && texto.utf8.allSatisfy {
                    ($0 >= 48 && $0 <= 57)
                        || ($0 >= 65 && $0 <= 70)
                        || ($0 >= 97 && $0 <= 102)
                }
            }
            guard let titulo, esHex16(id), esHex16(titulo),
                  let v = UInt64(id, radix: 16),
                  let base = UInt64(titulo, radix: 16)
            else { return false }
            return (v & ~UInt64(0xFFF))
                == (base & ~UInt64(0xFFF)) &+ 0x1000
                && (v & 0xFFF) != 0
        }
        let nombreDentro = esDLC(envoltorio)
            ? mayusculasASCII(envoltorio) : nombreElegido
        guard var d = disposicion(nombres: dentro,
                                  titleID: titleID,
                                  nombreElegido: nombreDentro,
                                  profundidad: profundidad + 1),
              d.nombre != "Tarjeta SD" else {
            return exterior
        }
        d.codigoEnRomfs = d.codigoEnRomfs || codigoEnRomfs()
        d.raiz = prefijo + d.raiz
        // En el sitio (r202-08.8): map
        // copiaba cada nombre SD y de
        // parche (hasta 200 000) y montaba
        // otro array al desenvolver.
        for indice in d.archivosSD.indices {
            d.archivosSD[indice] =
                prefijo + d.archivosSD[indice]
        }
        d.prefijoSD = prefijo + d.prefijoSD
        for indice in d.prefijoParches.indices {
            d.prefijoParches[indice] =
                prefijo + d.prefijoParches[indice]
        }
        return d
    }


    // MARK: Contenido que nombra el juego/build (ModImporter)

    /// El title ID del exefs/main.npdm de un mod
    /// (npdmTitleId del original): el program ID de su
    /// ACI0, cuyo desplazamiento es el u32 de la
    /// cabecera META en 0x70 y el ID el u64 en
    /// ACI0+0x10, todo little endian. Nil si no es un
    /// npdm o pasa de 1 MiB: entonces no dice nada y
    /// no se rechaza por él.
    static func titleIDDeNpdm(_ datos: Data) -> String? {
        let b = [UInt8](datos)
        guard b.count >= 0x80, b.count <= 1 << 20,
              b[0] == 0x4D, b[1] == 0x45, b[2] == 0x54,
              b[3] == 0x41 else { return nil }
        func le(_ en: Int, _ n: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in (0..<n).reversed() {
                v = v << 8 | UInt64(b[en + i])
            }
            return v
        }
        let aci = le(0x70, 4)
        guard aci >= 0x80, aci + 0x18 <= UInt64(b.count)
        else { return nil }
        let en = Int(aci)
        guard b[en] == 0x41, b[en + 1] == 0x43,
              b[en + 2] == 0x49, b[en + 3] == 0x30
        else { return nil }
        let id = le(en + 0x10, 8)
        let hex = String(id, radix: 16, uppercase: true)
        return String(repeating: "0",
                      count: max(0, 16 - hex.count)) + hex
    }

    /// Si el main.npdm es de un programa de 32 bits
    /// (npdm32 del original): el bit 0 («64-bit
    /// instructions») del byte de flags META en 0xC
    /// está apagado. Falso si no es un npdm.
    static func npdmEs32(_ datos: Data) -> Bool {
        let b = [UInt8](datos)
        guard b.count >= 0x80, b.count <= 1 << 20,
              b[0] == 0x4D, b[1] == 0x45, b[2] == 0x54,
              b[3] == 0x41 else { return false }
        return b[0xC] & 1 == 0
    }

    /// El build que un .pchtxt nombra en su línea
    /// «@nsobid-» (pchtxtBuildId del original, leído
    /// en ISO-8859-1 con el BOM de Notepad quitado y
    /// parando en «@stop»). Vacío si no nombra ninguno
    /// o pasa de 1 MiB.
    static func buildDePchtxt(_ datos: Data) -> String {
        guard datos.count <= 1 << 20,
              let texto = String(data: datos,
                                 encoding: .isoLatin1)
        else { return "" }
        // Líneas como readAllLines del original: CRLF de
        // Windows (el .pchtxt habitual de Ryujinx/Yuzu,
        // guardado en Notepad) y CR suelto también cortan.
        // split(separator: "\n") no corta en CRLF —es un
        // solo Character— y el build quedaba sin leer: un
        // mod de otra versión solo con .pchtxt CRLF pasaba
        // la puerta y se escenificaba.
        // Trozos sin copiar (r95): cada línea
        // (hasta 1 MiB) se copiaba y el BOM se
        // buscaba reconstruyéndola entera.
        for lineaCruda in trozosFisicos(texto) {
            // trim() de Java: con U+0001 delante de
            // «@nsobid-» el original juzga el build y aquí
            // la puerta no lo veía; con NBSP (0xA0 en
            // Latin-1) delante se juzgaba aquí y no allí.
            let sinBom = lineaCruda.contains(
                    "\u{00EF}\u{00BB}\u{00BF}")
                ? Substring(lineaCruda
                    .replacingOccurrences(
                        of: "\u{00EF}\u{00BB}\u{00BF}",
                        with: ""))
                : lineaCruda
            let linea = recortarJavaTrozo(sinBom)
            if linea.hasPrefix("@nsobid-") {
                // Solo el primer trozo: «@nsobid-<build>
                // // comentario» devolvía el comentario
                // pegado, no era hex y la puerta de build
                // no juzgaba ese .pchtxt.
                return String(linea.dropFirst(8)
                    .split(whereSeparator: {
                        $0 == " " || $0 == "\t"
                    }).first ?? "")
            }
            if linea.hasPrefix("@stop") { break }
        }
        return ""
    }

    /// Lector de un archivo regular sin colgar la
    /// apertura: `FileHandle(forReadingFrom:)` sobre
    /// un FIFO (un «mod.zip» que es un tubo en la
    /// carpeta elegida) bloquea hasta que alguien
    /// escriba, en el hilo principal al registrar.
    /// `O_NONBLOCK` + `fstat` regular, como
    /// `importaLdn` (r79); sin `O_NOFOLLOW`: un
    /// enlace a un regular se sigue, como antes.
    static func lectorRegular(_ url: URL) -> FileHandle? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var estado = stat()
        guard Darwin.fstat(fd, &estado) == 0,
              (estado.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd,
                          closeOnDealloc: true)
    }

    /// El contenido de unas entradas concretas de un
    /// zip en disco, sin cargarlo ni descomprimirlo
    /// entero: al registrar un mod solo hay que leer
    /// su main.npdm y sus .pchtxt (≤1 MiB cada uno,
    /// como el original), y el zip puede pesar
    /// gigas. Por el directorio central, como
    /// nombresEnZip(url:), con los mismos topes y sin
    /// multidisco ni ZIP64. De una entrada repetida
    /// vienen todas sus variantes, en orden del
    /// central: la puerta de contenido juzga cada
    /// main.npdm/.pchtxt que el zip trae, y quedarse
    /// con la última dejaba pasar la de otro juego o
    /// de 32 bits si la buena iba después. El trabajo
    /// intentado se acota a 64 MiB (un lote de 64
    /// nombres de 1 MiB): inflar miles de variantes
    /// repetidas de 1 MiB mataba la app al registrar,
    /// y si el tope corta variantes legibles se
    /// declara `incompleto` para que la puerta no
    /// dé por juzgado lo que no leyó.
    /// La que no se puede leer, pasa del tope o no
    /// casa con su CRC no viene en el resultado: no
    /// dice nada, como un archivo ilegible allí.
    static func datosEnZip(url: URL, nombres: Set<String>,
                           maximo: Int)
        -> (datos: [String: [Data]], incompleto: Bool) {
        guard !nombres.isEmpty, maximo >= 0,
              let lector = lectorRegular(url),
              let tamano = try? lector.seekToEnd(), tamano >= 22
        else { return ([:], false) }
        defer { try? lector.close() }
        // Data tal cual, sin copiar a [UInt8]
        // (r95): el central puede pesar 64 MiB
        // y se duplicaba entero al listar o
        // juzgar un mod.
        func leer(_ desde: UInt64, _ cuanto: Int) -> Data? {
            guard cuanto >= 0, cuanto <= 64 << 20,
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
        else { return ([:], false) }
        var eocd: Int?
        var cursor = cola - 22
        while cursor >= 0 {
            if u32(fin, cursor) == 0x0605_4B50,
               cursor + 22 + u16(fin, cursor + 20) == cola {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd else { return ([:], false) }
        let entradas = u16(fin, eocd + 10)
        let centralBytes = u32(fin, eocd + 12)
        let centralEn = u32(fin, eocd + 16)
        guard entradas <= 200_000,
              u16(fin, eocd + 4) == 0, u16(fin, eocd + 6) == 0,
              u16(fin, eocd + 8) == entradas,
              centralBytes <= 64 << 20,
              UInt64(centralEn + centralBytes)
                  == tamano - UInt64(cola) + UInt64(eocd),
              let central = leer(UInt64(centralEn), centralBytes)
        else { return ([:], false) }
        struct Pedida {
            let metodo: Int
            let crc: UInt32
            let comprimido: Int
            let descomprimido: Int
            let desplazamiento: Int
            let banderas: Int
        }
        var pedidas: [(nombre: String, pedida: Pedida)] = []
        // Solo se decodifica lo que puede
        // casar (r161-08.1): cada nombre del
        // central (hasta 200 000) se
        // decodificaba a String y se hasheaba
        // contra un conjunto de pocos pedidos
        // (main.npdm/.pchtxt); una longitud en
        // bytes que ningún pedido tiene no
        // puede ser ninguno.
        let largosPedidos = Set(
            nombres.map { $0.utf8.count })
        var en = 0
        for _ in 0..<entradas {
            guard en + 46 <= central.count,
                  u32(central, en) == 0x0201_4B50
            else { return ([:], false) }
            let largoNombre = u16(central, en + 28)
            let largoExtra = u16(central, en + 30)
            let largoComentario = u16(central, en + 32)
            guard largoNombre <= 1024,
                  en + 46 + largoNombre + largoExtra
                      + largoComentario <= central.count
            else { return ([:], false) }
            if largosPedidos.contains(largoNombre),
               let nombre = String(
                bytes: central[(central.startIndex + en + 46)
                    ..<(central.startIndex + en + 46
                        + largoNombre)],
                encoding: .utf8),
               nombres.contains(nombre) {
                pedidas.append((nombre, Pedida(
                    metodo: u16(central, en + 10),
                    crc: UInt32(u32(central, en + 16)),
                    comprimido: u32(central, en + 20),
                    descomprimido: u32(central, en + 24),
                    desplazamiento: u32(central, en + 42),
                    banderas: u16(central, en + 8))))
            }
            en += 46 + largoNombre + largoExtra + largoComentario
        }
        guard en == centralBytes else { return ([:], false) }
        var salida: [String: [Data]] = [:]
        // Cuenta lo intentado, no solo lo que pasó el
        // CRC: 200.000 variantes del mismo nombre
        // apuntando al mismo deflate de 1 MiB con el CRC
        // malo inflaban 200 GiB al registrar sin acercarse
        // al tope, porque el contador solo subía al pasar
        // (r62). El zip artesanal pesa unos 12 MiB.
        var bytesIntentados = 0
        // Y pedidas intentadas (r147-08.1): el
        // presupuesto cobraba bytes, no entradas,
        // y 200.000 variantes del nombre pedido
        // con coste 0/1 hacían tres seek+lectura
        // cada una (600.000) y retenían 200.000
        // Data en salida, en el hilo principal al
        // registrar, sin acercarse al tope de
        // bytes. 8.192 variantes legibles ya es
        // de sobra para main.npdm/.pchtxt; pasado
        // eso, incompleto como con los bytes.
        var pedidasIntentadas = 0
        var incompleto = false
        // Por índices (r204-08.4): el for
        // copiaba la tupla nombre/pedida
        // de cada variante (hasta
        // 200 000) también de las que
        // pasan del tope y se descartan
        // sin leer; ese juicio va en el
        // sitio y la ligadura solo entra
        // si la pedida sigue. Mismo
        // orden y mismo incompleto.
        for indicePedida in pedidas.indices {
            // Cifrada, método que no se lee, o tamaños
            // fuera del tope (el comprimido de un
            // deflate legítimo de ≤1 MiB no pasa del
            // tope más un margen pequeño): no dice nada.
            // Pedida que pasa del tope de lectura
            // (r108, 05-9): incompleto, no saltada
            // como si no existiera.
            if pedidas[indicePedida].1.descomprimido
                > maximo {
                incompleto = true
                continue
            }
            let nombre = pedidas[indicePedida].0
            let pedida = pedidas[indicePedida].1
            guard pedida.banderas & 0x01 == 0,
                  pedida.metodo == 0 || pedida.metodo == 8,
                  pedida.comprimido <= maximo + (64 << 10),
                  pedida.desplazamiento + 30 <= centralEn
            else { continue }
            // Variante legible que ya no cabe en el
            // total: incompleto, no silencio. El coste
            // es el mayor de comprimido y descomprimido:
            // cobrar solo el descomprimido declarado
            // dejaba 65.535 variantes del mismo nombre
            // (un zip de ~5 MiB, todas al mismo local)
            // declarando 1 byte y trayendo 1 MiB
            // comprimido cada una: se leían e inflaban
            // ~132 GiB en el hilo principal al registrar
            // sin acercarse al tope (r69).
            let coste = max(pedida.comprimido,
                            pedida.descomprimido)
            guard bytesIntentados + coste <= 64 << 20
            else {
                incompleto = true
                continue
            }
            bytesIntentados += coste
            pedidasIntentadas += 1
            guard pedidasIntentadas <= 8192 else {
                incompleto = true
                continue
            }
            guard let local = leer(
                      UInt64(pedida.desplazamiento), 30),
                  u32(local, 0) == 0x0403_4B50,
                  u16(local, 8) == pedida.metodo,
                  u16(local, 6) & 0x01 == 0
            else { continue }
            let largoNombre = u16(local, 26)
            let largoExtra = u16(local, 28)
            let inicioDatos = pedida.desplazamiento + 30
                + largoNombre + largoExtra
            guard inicioDatos + pedida.comprimido <= centralEn,
                  let nombreLocal = leer(
                      UInt64(pedida.desplazamiento + 30),
                      largoNombre),
                  String(bytes: nombreLocal, encoding: .utf8)
                      == nombre,
                  let crudo = leer(UInt64(inicioDatos),
                                   pedida.comprimido)
            else { continue }
            let contenido: Data?
            if pedida.metodo == 0 {
                contenido = crudo
            } else {
                contenido = try? Inflar.descomprimir(
                    crudo, maximo: maximo)
            }
            guard let contenido,
                  contenido.count == pedida.descomprimido,
                  ZipPnc.crc32(contenido) == pedida.crc
            else { continue }
            salida[nombre, default: []].append(contenido)
        }
        return (salida, incompleto)
    }

    /// Nombres de un zip en disco sin cargarlo: solo la
    /// cola (fin del directorio) y el directorio central
    /// acotado. Cargar el zip entero (hasta 512 MiB, y
    /// otra copia en [UInt8]) solo para listar nombres
    /// mataba la app por memoria al importar un mod
    /// grande, y en el hilo principal. Sin tope de tamaño del zip
    /// (escenificar ya pone el suyo al copiarlo).
    static func nombresEnZip(url: URL) -> [String]? {
        guard let lector = lectorRegular(url),
              let tamano = try? lector.seekToEnd(), tamano >= 22
        else { return nil }
        defer { try? lector.close() }
        // Data tal cual, sin copiar a [UInt8]
        // (r95): el central puede pesar 64 MiB
        // y se duplicaba entero al listar o
        // juzgar un mod.
        func leer(_ desde: UInt64, _ cuanto: Int) -> Data? {
            guard cuanto >= 0, cuanto <= 64 << 20,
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
        else { return nil }
        var eocd: Int?
        var cursor = cola - 22
        while cursor >= 0 {
            if u32(fin, cursor) == 0x0605_4B50,
               cursor + 22 + u16(fin, cursor + 20) == cola {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd else { return nil }
        let entradas = u16(fin, eocd + 10)
        let centralBytes = u32(fin, eocd + 12)
        let centralEn = u32(fin, eocd + 16)
        // El central tiene que acabar donde empieza el
        // fin, sin multidisco ni ZIP64: un zip a medias o
        // con el central apuntando a los datos daba nombres
        // inventados que la disposición anunciaba como mod.
        // Y se lee de una vez, acotado: cabecera y nombre
        // por seek eran 400.000 lecturas para un mod de
        // 200.000 archivos, en el hilo principal.
        guard entradas <= 200_000,
              u16(fin, eocd + 4) == 0, u16(fin, eocd + 6) == 0,
              u16(fin, eocd + 8) == entradas,
              centralBytes <= 64 << 20,
              UInt64(centralEn + centralBytes)
                  == tamano - UInt64(cola) + UInt64(eocd),
              let central = leer(UInt64(centralEn), centralBytes)
        else { return nil }
        var nombres: [String] = []
        nombres.reserveCapacity(entradas)
        var bytesNombres = 0
        var en = 0
        for _ in 0..<entradas {
            guard en + 46 <= central.count,
                  u32(central, en) == 0x0201_4B50
            else { return nil }
            let largoNombre = u16(central, en + 28)
            let largoExtra = u16(central, en + 30)
            let largoComentario = u16(central, en + 32)
            bytesNombres += largoNombre
            guard largoNombre <= 1024,
                  bytesNombres <= 32 << 20,
                  en + 46 + largoNombre + largoExtra
                      + largoComentario <= central.count,
                  let nombre = String(
                      bytes: central[
                          (central.startIndex + en + 46)
                          ..<(central.startIndex + en + 46
                              + largoNombre)],
                      encoding: .utf8)
            else { return nil }
            nombres.append(nombre)
            en += 46 + largoNombre + largoExtra + largoComentario
        }
        guard en == centralBytes else { return nil }
        return nombres
    }

    /// ¿El zip descomprime como mucho `maximo` bytes en
    /// total, según su directorio central? Se mira ANTES de
    /// `ZipPnc.leer`, que infla cada entrada en memoria sin
    /// tope total (una entrada puede inflar 96 MiB y hay
    /// hasta 1025): un zip bomba de pocos MiB mataba la app
    /// en LiveContainer al importar Miis, un mod, una
    /// partida o un companion. Sin directorio central
    /// legible, tamaños ZIP64 o más entradas de las que el
    /// lector acepta, no vale.
    static func totalDescomprimidoEnZip(
        _ datos: Data, maximo: Int,
        maximoEntradas: Int = 1025) -> Bool {
        // Sin copiar a [UInt8] (r95): el zip
        // puede pesar 512 MiB y se duplicaba
        // entero solo para mirar su central,
        // antes de inflarlo en ZipPnc.leer.
        // Data se indexa desde su startIndex,
        // que en una porción no es cero.
        let b = datos
        func u16(_ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
        }
        func u32(_ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
                | Int(b[b.startIndex + en + 2]) << 16
                | Int(b[b.startIndex + en + 3]) << 24
        }
        guard b.count >= 22 else { return false }
        var fin: Int?
        var cursor = b.count - 22
        let desde = max(0, b.count - 22 - 65535)
        while cursor >= desde {
            // El fin de verdad cierra el archivo (su
            // comentario llega justo al final): una firma
            // dentro del comentario no es el fin.
            if u32(cursor) == 0x0605_4B50,
               cursor + 22 + u16(cursor + 20) == b.count {
                fin = cursor
                break
            }
            cursor -= 1
        }
        guard let fin else { return false }
        let entradas = u16(fin + 10)
        // Sin multidisco ni ZIP64 en el fin: el lector no los
        // lee y aceptarlos aquí dejaba pasar lo que luego
        // inflaba por otro camino.
        guard entradas > 0, entradas <= maximoEntradas,
              u16(fin + 4) == 0, u16(fin + 6) == 0,
              u16(fin + 8) == entradas,
              u32(fin + 12) != 0xFFFF_FFFF,
              u32(fin + 16) != 0xFFFF_FFFF else { return false }
        let centralEn = u32(fin + 16)
        let centralBytes = u32(fin + 12)
        guard centralEn + centralBytes == fin else { return false }
        // El central, entrada a entrada.
        struct Central {
            // Rango del nombre en el central, sin
            // copiarlo (r95): 200.000 nombres se
            // copiaban a arrays retenidos.
            let nombreEn: Int
            let nombreLargo: Int
            let metodo: Int
            let crc: Int
            let comprimido: Int
            let descomprimido: Int
            let desplazamiento: Int
            let banderas: Int
        }
        var centrales: [Central] = []
        var en = centralEn
        var total = 0
        for _ in 0..<entradas {
            guard en + 46 <= fin, u32(en) == 0x0201_4B50
            else { return false }
            let nombreLargo = u16(en + 28)
            let extraLargo = u16(en + 30)
            let comentarioLargo = u16(en + 32)
            guard en + 46 + nombreLargo + extraLargo
                    + comentarioLargo <= fin,
                  u32(en + 20) != 0xFFFF_FFFF,
                  u32(en + 24) != 0xFFFF_FFFF,
                  u32(en + 42) != 0xFFFF_FFFF,
                  u16(en + 34) == 0,
                  // Método que el lector no lee, entrada
                  // cifrada o nombre que no es UTF-8: pasaba
                  // el tope y solo fallaba (o salía con otro
                  // nombre) al inflar/restaurar/extraer.
                  [0, 8].contains(u16(en + 10)),
                  u16(en + 8) & 0x01 == 0,
                  String(bytes: b[
                      (b.startIndex + en + 46)
                      ..<(b.startIndex + en + 46
                          + nombreLargo)],
                      encoding: .utf8) != nil
            else { return false }
            let descomprimido = u32(en + 24)
            total += descomprimido
            guard total <= maximo else { return false }
            centrales.append(Central(
                nombreEn: en + 46,
                nombreLargo: nombreLargo,
                metodo: u16(en + 10), crc: u32(en + 16),
                comprimido: u32(en + 20),
                descomprimido: descomprimido,
                desplazamiento: u32(en + 42),
                banderas: u16(en + 8)))
            en += 46 + nombreLargo + extraLargo + comentarioLargo
        }
        guard en == fin else { return false }
        // Y las cabeceras locales, que son las que el lector
        // sigue de verdad: antes solo se miraba el central y
        // un zip con el central declarando una entrada pequeña
        // y cien locales inflando 96 MiB cada una pasaba el
        // tope y mataba la app al leerlo. Cada local tiene
        // que ser la entrada del central que dice, en orden,
        // sin huecos ni entradas de más antes del central.
        // r205 (05-3, imprescindible): cursor ya
        // estaba declarado arriba en el mismo ambito
        // (busqueda del fin del zip); redeclararlo no
        // compilaba. Se reutiliza, mismo recorrido.
        cursor = 0
        // El central no tiene por qué venir en orden de
        // archivo; las locales sí van una tras otra.
        // En sitio, sin copia ordenada (r95).
        centrales.sort {
            $0.desplazamiento < $1.desplazamiento
        }
        // Por índices (r204-08.5): el for
        // copiaba cada Central (hasta
        // cientos de miles de entradas
        // mínimas) para leer sus campos;
        // se leen en el sitio. Mismo
        // juicio y mismo cursor.
        for indiceCentral in centrales.indices {
            guard cursor == centrales[indiceCentral]
                    .desplazamiento,
                  cursor + 30 <= centralEn,
                  u32(cursor) == 0x0403_4B50,
                  (u16(cursor + 6) & 0x08)
                      == (centrales[indiceCentral].banderas & 0x08),
                  u16(cursor + 6) & 0x01 == 0,
                  u16(cursor + 8) == centrales[indiceCentral].metodo
            else { return false }
            let nombreLargo = u16(cursor + 26)
            let extraLargo = u16(cursor + 28)
            let inicioDatos = cursor + 30 + nombreLargo + extraLargo
            guard inicioDatos <= centralEn,
                  nombreLargo == centrales[indiceCentral].nombreLargo,
                  b[(b.startIndex + cursor + 30)
                    ..<(b.startIndex + cursor + 30
                        + nombreLargo)]
                      == b[(b.startIndex
                            + centrales[indiceCentral].nombreEn)
                           ..<(b.startIndex
                               + centrales[indiceCentral].nombreEn
                               + nombreLargo)]
            else { return false }
            // Con descriptor (bit 3) los tamaños locales van a
            // cero y mandan los del central; sin él tienen que
            // coincidir con el central.
            if centrales[indiceCentral].banderas & 0x08 == 0 {
                guard u32(cursor + 14) == centrales[indiceCentral].crc,
                      u32(cursor + 18) == centrales[indiceCentral].comprimido,
                      u32(cursor + 22) == centrales[indiceCentral].descomprimido
                else { return false }
            }
            cursor = inicioDatos + centrales[indiceCentral].comprimido
            guard cursor <= centralEn else { return false }
            if centrales[indiceCentral].banderas & 0x08 != 0 {
                if cursor + 4 <= centralEn,
                   u32(cursor) == 0x0807_4B50 {
                    cursor += 4
                }
                guard cursor + 12 <= centralEn,
                      u32(cursor) == centrales[indiceCentral].crc,
                      u32(cursor + 4) == centrales[indiceCentral].comprimido,
                      u32(cursor + 8) == centrales[indiceCentral].descomprimido
                else { return false }
                cursor += 12
            }
        }
        guard cursor == centralEn else { return false }
        return true
    }

    /// Total descomprimido que declara el
    /// directorio central (r243-08.1), para el
    /// preflight de disco al instalar: el
    /// chequeo de r104 exigía el doble del
    /// .pnk comprimido, pero la expansión
    /// temporal puede descomprimir hasta
    /// 256 MiB desde un kit de pocos MiB y el
    /// disco se llenaba a mitad de desempaquetar
    /// con el genérico del verificador. Solo
    /// estima: nil (ZIP64, central ilegible,
    /// más entradas o total que el tope) deja
    /// el chequeo de siempre, y el tamaño real
    /// lo sigue juzgando el instalador.
    static func totalDescomprimidoDeclaradoEnZip(
        _ datos: Data, maximo: Int,
        maximoEntradas: Int = 4096) -> Int? {
        let b = datos
        func u16(_ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
        }
        func u32(_ en: Int) -> Int {
            Int(b[b.startIndex + en])
                | Int(b[b.startIndex + en + 1]) << 8
                | Int(b[b.startIndex + en + 2]) << 16
                | Int(b[b.startIndex + en + 3]) << 24
        }
        guard b.count >= 22 else { return nil }
        var fin: Int?
        var cursor = b.count - 22
        let desde = max(0, b.count - 22 - 65535)
        while cursor >= desde {
            if u32(cursor) == 0x0605_4B50,
               cursor + 22 + u16(cursor + 20) == b.count {
                fin = cursor
                break
            }
            cursor -= 1
        }
        guard let fin else { return nil }
        let entradas = u16(fin + 10)
        guard entradas > 0,
              entradas <= maximoEntradas,
              u16(fin + 4) == 0, u16(fin + 6) == 0,
              u16(fin + 8) == entradas,
              u32(fin + 12) != 0xFFFF_FFFF,
              u32(fin + 16) != 0xFFFF_FFFF
        else { return nil }
        let centralEn = u32(fin + 16)
        guard centralEn + u32(fin + 12) == fin
        else { return nil }
        var en = centralEn
        var total = 0
        for _ in 0..<entradas {
            guard en + 46 <= fin,
                  u32(en) == 0x0201_4B50,
                  u32(en + 24) != 0xFFFF_FFFF
            else { return nil }
            total += u32(en + 24)
            guard total <= maximo else { return nil }
            en += 46 + u16(en + 28) + u16(en + 30)
                + u16(en + 32)
            guard en <= fin else { return nil }
        }
        guard en == fin else { return nil }
        return total
    }
}

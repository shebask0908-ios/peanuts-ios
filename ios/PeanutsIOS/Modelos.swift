import Foundation
import UIKit

extension KeyedDecodingContainer {
    /// Como decodeIfPresent pero un valor de otro tipo o un
    /// enum con un raw que esta versión ya no conoce lee
    /// como ausente en vez de tumbar todo el estado guardado
    /// (biblioteca y ajustes) a la copia .bak o a cero.
    func decodeTolerante<T: Decodable>(_ type: T.Type,
                                       forKey key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Lista tolerante por elemento: una fila rota (un
    /// número donde va un juego, una variante sin etiqueta)
    /// tumbaba la lista entera —la biblioteca guardada o
    /// el catálogo completo— y no solo esa fila (r29).
    func decodeListaTolerante<T: Decodable>(
        _ elemento: T.Type, forKey key: Key) -> [T] {
        decodeTolerante(ListaTolerante<T>.self,
                        forKey: key)?.elementos ?? []
    }

    /// Diccionario tolerante por valor: un valor de otro
    /// tipo (interruptores guardados tocados) vaciaba el
    /// diccionario entero, no solo esa clave (r38 nombrado).
    func decodeDiccionarioTolerante(
        forKey key: Key) -> [String: String] {
        let crudo = decodeTolerante(
            [String: ValorTolerante<String>].self,
            forKey: key) ?? [:]
        var salida: [String: String] = [:]
        // Por índices y con reserva
        // (r204-07.7): el for copiaba
        // clave y envoltorio de cada
        // entrada guardada (interruptores
        // tocados, miles) también de las
        // de otro tipo que se descartan,
        // y salida crecía realojando. La
        // copia solo entra si el valor
        // vale. Mismo diccionario.
        salida.reserveCapacity(crudo.count)
        for indice in crudo.indices {
            if let valor = crudo[indice].value.valor {
                salida[crudo[indice].key] = valor
            }
        }
        return salida
    }
}

/// JSON propio restaurado o editado en Windows puede
/// traer BOM UTF-8 delante (r249-07.4): JSONDecoder
/// lo rechaza entero y el estado caía al .bak viejo
/// (o a cero) aunque el JSON fuera el bueno, como ya
/// se quita en el .pnc (FormatoPncV2). Sin BOM, los
/// mismos bytes sin copiar.
func datosSinBOM(_ datos: Data) -> Data {
    datos.starts(with: [0xEF, 0xBB, 0xBF])
        ? datos.dropFirst(3) : datos
}

struct ValorTolerante<T: Decodable>: Decodable {
    var valor: T?
    init(from decoder: Decoder) throws {
        valor = try? T(from: decoder)
    }
}

struct ListaTolerante<T: Decodable>: Decodable {
    var elementos: [T] = []

    private struct Elemento: Decodable {
        var valor: T?
        init(from decoder: Decoder) throws {
            valor = try? T(from: decoder)
        }
    }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        // Tope de filas EXAMINADAS, no solo guardadas:
        // millones de filas rotas mínimas se recorrían
        // enteras aunque ninguna entrara (r38 nombrado).
        var examinadas = 0
        while !c.isAtEnd, examinadas < 100_000 {
            examinadas += 1
            let elemento = try c.decode(Elemento.self)
            if let valor = elemento.valor {
                elementos.append(valor)
            }
        }
    }
}

extension URL {
    /// Los datos del archivo solo si no pasa del tope,
    /// comprobando el tamaño en disco ANTES de cargarlo
    /// entero en memoria: elegir por error un archivo de
    /// gigabytes para una foto o un kit no debe tumbar la
    /// app por memoria (LiveContainer) antes de rechazarlo.
    func datosSiNoPasaDe(_ maximo: Int) -> Data? {
        // Solo archivo regular y lectura por trozos hasta el
        // tope: mirar el tamaño y luego Data(contentsOf:)
        // dejaba pasar un FIFO (tamaño 0, lectura que bloquea
        // para siempre) y un archivo que crece entre la
        // comprobación y la carga (se cargaba entero).
        guard maximo >= 0,
              (try? resourceValues(
                  forKeys: [.isRegularFileKey]))?.isRegularFile
                  == true,
              let lector = try? FileHandle(forReadingFrom: self)
        else { return nil }
        defer { try? lector.close() }
        var datos = Data()
        do {
            while true {
                // Un byte más distingue el límite exacto de un
                // archivo demasiado grande sin sumar 1 a Int.max.
                let quedan = maximo - datos.count
                let pedido = min(quedan, (1 << 20) - 1) + 1
                guard let trozo = try lector.read(upToCount: pedido),
                      !trozo.isEmpty else { return datos }
                guard trozo.count <= quedan else { return nil }
                datos.append(trozo)
            }
        } catch {
            // Un error del proveedor después de leer un bloque
            // no es fin de archivo. Descarta también el prefijo.
            return nil
        }
    }
}

/// Un valor guardado de picker, ya dentro de sus opciones:
/// fuera de la lista el picker se quedaba en blanco y el
/// valor crudo viajaba al motor.
/// Ruta relativa guardada, solo si de verdad es relativa y
/// no sale de su carpeta: sin «..» ni «.», sin barra inicial
/// ni invertida y sin caracteres de control. Si no, vacía.
func rutaRelativaSegura(_ ruta: String) -> String {
    // Una pasada por bytes (r177-07.1): contains,
    // allSatisfy de controles y split materializando
    // cada componente recorrían la ruta tres veces
    // (hasta 4 096 bytes por archivo guardado, miles
    // al decodificar). Control es Cc (U+0000–U+001F,
    // U+007F–U+009F; el último tramo es C2 80–9F en
    // UTF-8) y componente vacío/«.»/«..» se juzga
    // al cerrar cada tramo: mismo veredicto.
    var largoComponente = 0
    var primeroComponente: UInt8 = 0
    var segundoComponente: UInt8 = 0
    var anterior: UInt8 = 0
    for byte in ruta.utf8 {
        if byte < 0x20 || byte == 0x7F || byte == 0x5C
            || (anterior == 0xC2
                && (0x80...0x9F).contains(byte)) {
            return ""
        }
        anterior = byte
        if byte == 0x2F {  // /
            if largoComponente == 0
                || (largoComponente == 1
                    && primeroComponente == 0x2E)
                || (largoComponente == 2
                    && primeroComponente == 0x2E
                    && segundoComponente == 0x2E) {
                return ""
            }
            largoComponente = 0
            continue
        }
        if largoComponente == 0 {
            primeroComponente = byte
        } else if largoComponente == 1 {
            segundoComponente = byte
        }
        largoComponente += 1
    }
    if largoComponente == 0
        || (largoComponente == 1
            && primeroComponente == 0x2E)
        || (largoComponente == 2
            && primeroComponente == 0x2E
            && segundoComponente == 0x2E) {
        return ""
    }
    return ruta
}

/// Texto de un buffer C rellenado por el puente: hasta el
/// primer cero DENTRO del buffer. String(cString:) leía
/// fuera del array si el C lo llenaba sin terminador.
func textoDeBufferC(_ buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

/// Texto guardado/importado con tope de bytes UTF-8: una
/// sola cadena de decenas de MiB dentro del JSON de estado
/// se pintaba, se buscaba y se re-codificaba en cada
/// guardado. Los topes de quien llama van muy por encima
/// de cualquier valor real de ese campo.
func textoAcotado(_ texto: String, maximo: Int) -> String {
    guard maximo > 0 else { return "" }
    if maximo == Int.max { return texto }
    // Tope por prefijo (r175-07.1): utf8.count
    // recorría entero un texto pegado/restaurado
    // de megas (95 llamadores) solo para mirar si
    // pasaba del tope, y el grafema que no cabe
    // se contaba entero (megas de marcas) para
    // rechazarlo. Mismo corte.
    guard texto.utf8.prefix(maximo + 1).count
            > maximo else { return texto }
    // Los editores comprueban bytes, pero prefix(n) contaba
    // caracteres. Un solo carácter puede tener miles de marcas
    // combinadas. Cortar siempre antes del carácter completo.
    var quedan = maximo
    let cortado = String(texto.prefix { caracter in
        let bytes = caracter.utf8
            .prefix(quedan + 1).count
        guard bytes <= quedan else { return false }
        quedan -= bytes
        return true
    })
    if !cortado.isEmpty { return cortado }
    // El primer grafema solo ya pasa del tope (marcas
    // combinadas pegadas en un buscador, r108-07.4):
    // devolver vacío leía la búsqueda como vacía y
    // enseñaba todas las filas. Se corta por escalares
    // válidos hasta el tope; un escalar suelto solo se
    // pierde si ni él cabe en el máximo.
    var salida = ""
    var bytes = 0
    for escalar in texto.unicodeScalars {
        // Coste por rango (r148-08.6, gemelo).
        let coste = escalar.value < 0x80 ? 1
            : escalar.value < 0x800 ? 2
            : escalar.value < 0x10000 ? 3 : 4
        guard bytes + coste <= maximo else { break }
        bytes += coste
        salida.unicodeScalars.append(escalar)
    }
    return salida
}

/// Texto externo para un aviso/error: acotado por
/// bytes y sin invisibles/bidi/controles, que si no
/// un nombre de MiB o con U+202E se pintaba entero o
/// disfrazado en el mensaje (r54).
func textoSeguroAcotado(_ texto: String,
                        maximo: Int) -> String {
    ModsYTrucosAplicados.nombreVisibleSeguro(
        textoAcotado(texto, maximo: maximo))
}

/// Fecha guardada sin futuro: con el reloj adelantado
/// y luego corregido, un ultimoJugado/fechaAnadido
/// futuro ganaba siempre el orden y «Continuar» y
/// «última vez» decía hoy (r74). Y sin pasado
/// imposible (r219-07.6): un número artesanal de
/// -1e15 en el estado llegaba a Calendar/DateFormatter
/// al pintar «última vez» y al ordenar; ninguna fecha
/// real de la app es anterior a 1970.
func fechaAcotada(_ fecha: Date?) -> Date? {
    fecha.map {
        min(max($0, Date(timeIntervalSince1970: 0)),
            Date())
    }
}

func textoAcotado(_ texto: String?, maximo: Int) -> String? {
    texto.map { textoAcotado($0, maximo: maximo) }
}

/// Mayúsculas/minúsculas solo ASCII, para identidad y
/// marcadores de máquina (title ID, «.pnk», «:base/»):
/// `uppercased()` expande ligaduras («ﬀ»→«FF» fabricaba
/// el prefijo de un kit de otro juego y desregistraba el
/// suyo al instalar el del feed), `lowercased()` baja el
/// signo Kelvin a «k» («.pnK» pasaba por kit .pnk) y la
/// búsqueda `caseInsensitive` de NSString pliega «ſ» a
/// «s» («:baſe/» cortaba la ruta como marcador de
/// montaje). Donde el original también sube primero
/// (claves games del .pnc, usos amiibo) se deja
/// `uppercased()` tal cual, por paridad (r53).
func mayusculasASCII(_ texto: String) -> String {
    // Sin minúsculas ASCII no hay nada que
    // subir (r151-07.3): se reconstruía escalar
    // a escalar también el title ID/nombre ya
    // en mayúsculas, por fila y render. El
    // mismo texto comparte almacenamiento.
    // Una pasada por bytes (r195-07.2):
    // contains escaneaba y, si había
    // minúscula, se reconstruía escalar a
    // escalar. Solo cambia a-z; los demás
    // bytes UTF-8 quedan tal cual y sin
    // cambio se devuelve el mismo texto.
    var salida: [UInt8]?
    var indice = 0
    for byte in texto.utf8 {
        if byte >= 97, byte <= 122 {
            if salida == nil {
                salida = Array(
                    texto.utf8.prefix(indice))
            }
            salida?.append(byte - 32)
        } else {
            salida?.append(byte)
        }
        indice += 1
    }
    guard let salida else { return texto }
    return String(decoding: salida, as: UTF8.self)
}

/// Plegado de APFS (ſ→s, ß→ss, K→k), para identidad de
/// carpetas: `lowercased()` dejaba «importadaſ» e
/// «importadas» como distintas siendo la misma (r56).
func plegadoAPFS(_ texto: String) -> String {
    // ASCII sin ICU (r145-08.11), como el gemelo
    // de ModKits: plegado y forma canónica de un
    // ASCII son bajar A-Z y nada más.
    var hayMayuscula = false
    var hayNoASCII = false
    for byte in texto.utf8 {
        if byte >= 128 { hayNoASCII = true }
        if (65...90).contains(byte) {
            hayMayuscula = true
        }
    }
    // Identidad no ASCII sin ICU (r146-08.11),
    // como el gemelo de ModKits.
    if !hayNoASCII
        || ModKits.esIdentidadPlegadoAPFS(texto) {
        return hayMayuscula
            ? minusculasASCII(texto) : texto
    }
    return texto.folding(
        options: [.caseInsensitive], locale: nil)
        .precomposedStringWithCanonicalMapping
}

func minusculasASCII(_ texto: String) -> String {
    // Gemelo de mayusculasASCII (r151-07.3).
    // Una pasada por bytes (r195-07.2),
    // gemelo de mayusculasASCII.
    var salida: [UInt8]?
    var indice = 0
    for byte in texto.utf8 {
        if byte >= 65, byte <= 90 {
            if salida == nil {
                salida = Array(
                    texto.utf8.prefix(indice))
            }
            salida?.append(byte + 32)
        } else {
            salida?.append(byte)
        }
        indice += 1
    }
    guard let salida else { return texto }
    return String(decoding: salida, as: UTF8.self)
}

/// Id desde su nombre de archivo en base64 seguro para
/// URL, solo si es la codificación canónica: los bits de
/// relleno del último carácter no se comprueban al
/// decodificar y «QR.img»/«QS.img»/«QT.img» decodifican
/// el mismo id que «QQ.img», así que un archivo plantado
/// con la forma no canónica pisaba la carátula/foto real
/// según el orden de nombres al cargar (r53).
func idDesdeNombreBase64(_ codificado: String) -> String? {
    // Una pasada por bytes (r178-07.10): cinco
    // replacingOccurrences y el count de
    // grafemas copiaban/recorrían el nombre
    // por archivo al cargar carátulas/fotos
    // (hasta 10 000). Fuera del alfabeto
    // seguro nunca era canónico (el re-
    // codificado sin relleno no trae «=»,
    // «+» ni «/»), y dentro grafema y byte
    // coinciden para el relleno. La forma
    // canónica se compara byte a byte sin
    // montar las tres copias.
    var base64 = ""
    var bytesCodificado = 0
    for byte in codificado.utf8 {
        bytesCodificado += 1
        switch byte {
        case 45: base64.append("+")  // «-»
        case 95: base64.append("/")  // «_»
        case 48...57, 65...90, 97...122:
            base64.unicodeScalars.append(
                Unicode.Scalar(byte))
        default: return nil
        }
    }
    while bytesCodificado % 4 != 0 {
        base64 += "="
        bytesCodificado += 1
    }
    guard let datos = Data(base64Encoded: base64),
          let id = String(data: datos, encoding: .utf8)
    else { return nil }
    var canonico = datos.base64EncodedString().utf8
        .makeIterator()
    for byte in codificado.utf8 {
        var esperado = canonico.next()
        while esperado == 61 {  // «=» de relleno
            esperado = canonico.next()
        }
        let seguro: UInt8? = esperado == 43 ? 45
            : esperado == 47 ? 95 : esperado
        guard seguro == byte else { return nil }
    }
    // Sin bytes canónicos de sobra (salvo relleno).
    var resto = canonico.next()
    while resto == 61 { resto = canonico.next() }
    guard resto == nil else { return nil }
    return id
}

/// Primera aparición de un marcador ASCII sin distinguir
/// mayúsculas ASCII: el plegado conserva escalares y
/// longitudes UTF-16, así que el rango de la copia vale
/// en el original.
func rangoMarcadorASCII(_ marcador: String,
                        en texto: String) -> Range<String.Index>? {
    let plegado = minusculasASCII(texto)
    guard let rango = plegado.range(
        of: minusculasASCII(marcador)) else { return nil }
    return Range(NSRange(rango, in: plegado), in: texto)
}

/// Bookmark guardado con tope: uno real ocupa KiB; uno de
/// MiB no resuelve y viajaba entero en cada guardado.
/// r265 (06-1): vacio es ausente, como el saneado de
/// r262 (05-2) para mod/copia/amiibo: un Data de cero
/// bytes contaba como companion/claves/firmware/carpeta
/// importados (con su nombre) sin resolver nunca.
func bookmarkAcotado(_ datos: Data?) -> Data? {
    guard let datos, !datos.isEmpty,
          datos.count <= 1 << 20 else { return nil }
    return datos
}

/// Diccionario guardado con tope de filas y de clave/valor
/// (interruptores: el catálogo real tiene 662 claves).
/// Orden determinista al recortar, como EstadoSuperficie.
func diccionarioAcotado(_ dict: [String: String],
                        maximoFilas: Int = 4096,
                        prioritarias: Set<String> = [])
    -> [String: String] {
    // Filtrar antes de recortar y las claves reales
    // primero, como envTxt (r31): miles de claves basura
    // tempranas o de más de 128 bytes (estado editado o
    // importado) empujaban fuera interruptores reales
    // fijados, y al guardar se perdían para siempre (r32).
    // No recortar una clave hasta convertirla en otra ya
    // válida.
    // Selección acotada (r148-07.8): ordenar
    // todas las claves de un estado artesanal
    // (64 MiB, ~un millón) para quedarse con
    // 4 096 colgaba el arranque. Montón máximo
    // de maximoFilas con el mismo orden
    // (prioritaria, antesUTF16): quedan las
    // mismas claves, ordenadas al final.
    // Prioridad ligada a la clave
    // (r189-07.2): menor hasheaba las dos
    // claves contra prioritarias en cada
    // comparación del montón (un estado
    // artesanal de ~un millón de claves,
    // log 4 096 comparaciones por clave
    // que entra). Se juzga una vez por
    // candidata y viaja con ella en el
    // montón; mismo orden y mismas
    // claves que quedan.
    func menor(_ a: (String, Bool),
               _ b: (String, Bool)) -> Bool {
        a.1 != b.1 ? a.1 : antesUTF16(a.0, b.0)
    }
    var monton: [(String, Bool)] = []
    if maximoFilas > 0 {
        monton.reserveCapacity(
            min(maximoFilas, dict.count))
        // Por índices (r204-07.4):
        // dict.keys copiaba cada clave
        // del estado guardado (artesanal,
        // ~un millón) para juzgarla, y
        // la candidata se montaba aunque
        // no entrara en el montón. Se
        // juzga en el sitio; la copia
        // solo entra si la clave entra
        // o desplaza. Mismas claves.
        for indice in dict.indices
        where !dict[indice].key.isEmpty
                && dict[indice].key.utf8
                    .prefix(129).count <= 128 {
            let prioritaria = prioritarias
                .contains(dict[indice].key)
            if monton.count < maximoFilas {
                monton.append(
                    (dict[indice].key, prioritaria))
                var i = monton.count - 1
                while i > 0 {
                    let padre = (i - 1) / 2
                    guard menor(monton[padre],
                                monton[i]) else { break }
                    monton.swapAt(padre, i)
                    i = padre
                }
            } else if prioritaria != monton[0].1
                        ? prioritaria
                        : antesUTF16(dict[indice].key,
                                     monton[0].0) {
                monton[0] = (dict[indice].key,
                             prioritaria)
                var i = 0
                while true {
                    let izq = 2 * i + 1
                    let der = izq + 1
                    var mayor = i
                    if izq < monton.count,
                       menor(monton[mayor],
                             monton[izq]) {
                        mayor = izq
                    }
                    if der < monton.count,
                       menor(monton[mayor],
                             monton[der]) {
                        mayor = der
                    }
                    if mayor == i { break }
                    monton.swapAt(i, mayor)
                    i = mayor
                }
            }
        }
    }
    var salida: [String: String] = [:]
    salida.reserveCapacity(monton.count)
    // En el sitio (r204-07.5):
    // sorted copiaba el montón
    // entero (hasta 4 096 tuplas)
    // antes de emitir y el for
    // copiaba cada tupla otra vez.
    // Mismo orden (menor) y misma
    // salida.
    monton.sort(by: menor)
    for indice in monton.indices {
        // Clave del catálogo en minúsculas
        // (r221-07.3): la fila y el editor casan
        // por el nombre canónico y el motor lee
        // getenv exacto, así que «dm_…» guardado
        // salía en el env sin efecto y su fila
        // enseñaba Auto contando como fijado.
        // Pasa a la canónica; si vienen las dos
        // formas manda la canónica (va primera
        // en el montón, prioritaria).
        let clave = monton[indice].0
        let canonica = mayusculasASCII(clave)
        let destino = canonica != clave
            && prioritarias.contains(canonica)
            ? canonica : clave
        if destino == clave || salida[destino] == nil {
            salida[destino] = textoAcotado(
                dict[clave] ?? "", maximo: 4096)
        }
    }
    return salida
}

/// Hijos directos examinados con tope, sin asignar ni
/// ordenar todos: contentsOfDirectory(...).prefix(n)
/// cargaba millones de hijos antes del corte. Devuelve
/// nil ante errores de lectura. El indicador de truncado
/// distingue un listado limitado de uno completo.
func hijosSuperficiales(
    _ url: URL, maximo: Int, saltarOcultos: Bool = false
) -> (hijos: [URL], truncado: Bool)? {
    guard maximo >= 0,
          (try? url.resourceValues(forKeys: [.isDirectoryKey]))?
              .isDirectory == true else { return nil }
    var opciones: FileManager.DirectoryEnumerationOptions = [
        .skipsSubdirectoryDescendants]
    if saltarOcultos { opciones.insert(.skipsHiddenFiles) }
    var lecturaIncompleta = false
    guard let enumerador = FileManager.default.enumerator(
        at: url, includingPropertiesForKeys: nil,
        options: opciones, errorHandler: { _, _ in
            lecturaIncompleta = true
            return false
        }) else { return nil }
    var hijos: [URL] = []
    // Hasta 200.000 hijos en una tarea detached: los
    // temporales ObjC del enumerador se acumulaban
    // hasta acabar el trabajo (el pool de la tarea
    // drena al final, no por vuelta).
    while true {
        let sigue = autoreleasepool { () -> Bool in
            guard let hijo = enumerador.nextObject()
                as? URL else { return false }
            if hijos.count == maximo {
                hijos.append(hijo)
                return false
            }
            hijos.append(hijo)
            return true
        }
        if !sigue { break }
    }
    if hijos.count > maximo {
        hijos.removeLast()
        return (hijos, true)
    }
    return lecturaIncompleta ? nil : (hijos, false)
}

/// Borra solo un archivo regular o un enlace, nunca una
/// carpeta: `removeItem` sobre el nombre donde se espera
/// un archivo (foto vieja, carátula, estado `.roto`, zip
/// de caché) borraba recursiva una carpeta plantada con
/// ese nombre y todo lo que llevara dentro (r55; la poda
/// de fotos amiibo ya miraba `isRegularFile`). Devuelve
/// false si queda algo en su sitio.
@discardableResult
func borrarSoloArchivo(_ url: URL) -> Bool {
    let valores = try? url.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey])
    guard valores?.isRegularFile == true
            || valores?.isSymbolicLink == true
    else {
        return !FileManager.default.fileExists(
            atPath: url.path)
    }
    return (try? FileManager.default.removeItem(at: url))
        != nil
        && !FileManager.default.fileExists(atPath: url.path)
}

/// Consulta de buscador acotada: pegar un texto enorme
/// hacía folding/lowercased/contains sobre las listas en
/// cada tecla y se pintaba entero en «sin resultados».
func consultaAcotada(_ texto: String) -> String {
    textoAcotado(texto, maximo: 256)
}

/// Orden como `String.compareTo`/`TreeMap` de Java: por
/// unidades UTF-16. El «<» de Swift ordena por escalares
/// (y da por iguales las formas canónicamente
/// equivalentes): un nombre fuera del BMP (primer
/// surrogate D800) va antes que uno en U+E000–U+FFFF
/// allí y después aquí, y con dos carpetas/archivos
/// gemelos ganaba otro al escanear, instalar o recortar
/// un diccionario a su tope (r53 nombrado, r54).
func antesUTF16(_ a: String, _ b: String) -> Bool {
    a.utf16.lexicographicallyPrecedes(b.utf16)
}

/// Orden como `compareToIgnoreCase` de Java (LibrarySort/
/// LibraryScanner): por unidad UTF-16 con
/// toUpperCase/toLowerCase de un solo char, no colación
/// localizada — «Ábaco» va tras «Zoo» allí y antes aquí
/// con localizedCaseInsensitiveCompare, y ß/ﬀ no se
/// expanden (r57).
// Transformada no ASCII de antesNombreJava
// cacheada (r147-07.6): ordenar 10 000 nombres
// con prefijo común no ASCII asignaba dos
// cadenas (uppercased/lowercased) por unidad
// UTF-16 y comparación. La transformada es
// función pura de la unidad; caché acotada
// con cerrojo, como la del buscador.
private let cerrojoTransformadaJava = NSLock()
nonisolated(unsafe) private var
    cacheTransformadaJava: [UInt16: UInt16] = [:]

private func transformadaJava(
    _ unidad: UInt16) -> UInt16 {
    if (65...90).contains(unidad) {
        return unidad + 32
    }
    if unidad < 128 { return unidad }
    cerrojoTransformadaJava.lock()
    let cacheada = cacheTransformadaJava[unidad]
    cerrojoTransformadaJava.unlock()
    if let cacheada { return cacheada }
    let resultado: UInt16
    if let escalar = Unicode.Scalar(UInt32(unidad)) {
        func una(_ t: String, _ siNo: UInt16) -> UInt16 {
            t.utf16.count == 1 ? t.utf16.first! : siNo
        }
        let alta = una(
            String(escalar).uppercased(), unidad)
        if let escalarAlta =
            Unicode.Scalar(UInt32(alta)) {
            resultado = una(
                String(escalarAlta).lowercased(), alta)
        } else {
            resultado = alta
        }
    } else {
        resultado = unidad
    }
    cerrojoTransformadaJava.lock()
    if cacheTransformadaJava.count < 8192 {
        cacheTransformadaJava[unidad] = resultado
    }
    cerrojoTransformadaJava.unlock()
    return resultado
}

/// Clave de orden de antesNombreJava, una vez
/// por nombre (r151-07.1): ordenar la
/// biblioteca comparaba unidad a unidad y
/// cada unidad no ASCII tomaba el cerrojo de
/// la transformada en cada comparación
/// (~10 000 nombres de prefijo común no ASCII:
/// millones de cerrojos por render). Con la
/// clave precalculada el orden es el mismo:
/// lexicographicallyPrecedes sobre las
/// unidades transformadas, prefijo incluido.
func claveNombreJava(_ nombre: String) -> [UInt16] {
    nombre.utf16.map(transformadaJava)
}

func antesNombreJava(_ a: String, _ b: String) -> Bool {
    // En flujo, sin clave entera por comparación
    // (r144-07.2): ordenar la biblioteca (10 000
    // juegos, nombre de 256 bytes) reconstruía las
    // dos claves en cada comparación y asignaba
    // dos cadenas por unidad UTF-16 (uppercased/
    // lowercased), decenas de millones de
    // asignaciones por render con nombres
    // artesanales del mismo prefijo. ASCII por
    // aritmética y parada en la primera
    // diferencia: el orden es el mismo.
    var ia = a.utf16.startIndex
    var ib = b.utf16.startIndex
    while ia < a.utf16.endIndex, ib < b.utf16.endIndex {
        let x = transformadaJava(a.utf16[ia])
        let y = transformadaJava(b.utf16[ib])
        if x != y { return x < y }
        ia = a.utf16.index(after: ia)
        ib = b.utf16.index(after: ib)
    }
    return ia == a.utf16.endIndex
        && ib < b.utf16.endIndex
}

/// `%.Nf` de Java (Formatter: mitad hacia arriba sobre el
/// decimal corto), no el de C que usa String(format:):
/// mitad a par sobre el binario exacto. 1,25 MB salía
/// «1,2 MB» aquí y «1.3 MB» en BuildLogBundle.size, y
/// 0,125 con %.2f «0.12» contra «0.13» (r59).
// Manejadores de redondeo una vez
// (r151-07.6): formatoJava creaba un
// NSDecimalNumberHandler por llamada y
// textoTamanoArchivo lo paga por tarjeta y
// render (27 sitios). Solo 1 y 2 decimales
// tienen llamadores; otro valor crea el suyo
// como antes. El manejador es inmutable.
private let manejadorJava1 = NSDecimalNumberHandler(
    roundingMode: .plain, scale: 1,
    raiseOnExactness: false, raiseOnOverflow: false,
    raiseOnUnderflow: false, raiseOnDivideByZero: false)
private let manejadorJava2 = NSDecimalNumberHandler(
    roundingMode: .plain, scale: 2,
    raiseOnExactness: false, raiseOnOverflow: false,
    raiseOnUnderflow: false, raiseOnDivideByZero: false)
// Locales una vez (r193-07.5): las
// ramas de formato sin decimal
// construían el Locale en cada
// llamada. Mismos locales.
private let localeJavaEspanol =
    Locale(identifier: "es_ES")
private let localeJavaPosix =
    Locale(identifier: "en_US_POSIX")

func formatoJava(_ valor: Double, _ decimales: Int,
                 coma: Bool = true) -> String {
    guard valor.isFinite, abs(valor) < 1e15 else {
        return String(format: "%.\(decimales)f",
                      locale: coma
                          ? localeJavaEspanol
                          : localeJavaPosix, valor)
    }
    let manejador = decimales == 1 ? manejadorJava1
        : decimales == 2 ? manejadorJava2
        : NSDecimalNumberHandler(
            roundingMode: .plain, scale: Int16(decimales),
            raiseOnExactness: false, raiseOnOverflow: false,
            raiseOnUnderflow: false, raiseOnDivideByZero: false)
    let redondeado = NSDecimalNumber(string: String(abs(valor)))
        .rounding(accordingToBehavior: manejador)
    var texto = redondeado.stringValue
    // e/E en una pasada y decimales
    // actuales una vez (r189-07.10): dos
    // contains reescaneaban el texto y
    // distance se recalculaba por cero
    // añadido, por tarjeta y render.
    // Mismo formato.
    if texto.utf8.contains(where: {
        $0 == 101 || $0 == 69
    }) {
        return String(format: "%.\(decimales)f",
                      locale: coma
                          ? localeJavaEspanol
                          : localeJavaPosix, valor)
    }
    if decimales > 0 {
        if let punto = texto.firstIndex(of: ".") {
            var actuales = texto.distance(
                from: punto, to: texto.endIndex) - 1
            while actuales < decimales {
                texto += "0"
                actuales += 1
            }
        } else if decimales == 1 {
            // Ceros literales (r194-07.8):
            // String(repeating:) asignaba por
            // tarjeta/render en los dos únicos
            // decimales con llamadores.
            texto += ".0"
        } else if decimales == 2 {
            texto += ".00"
        } else {
            texto += "." + String(repeating: "0",
                                  count: decimales)
        }
    }
    if valor < 0 || (valor == 0 && valor.sign == .minus) {
        texto = "-" + texto
    }
    // Coma por byte (r194-07.8):
    // replacingOccurrences buscaba por
    // grafemas en cada tarjeta/render; el
    // byte 46 solo es el punto decimal.
    guard coma, texto.utf8.contains(46)
    else { return texto }
    var bytes = Array(texto.utf8)
    for i in bytes.indices where bytes[i] == 46 {
        bytes[i] = 44
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Tamaño de archivo en español, como el resto de la UI:
/// ByteCountFormatter sigue el idioma del teléfono y con
/// el iPhone en inglés salía «1.5 MB»/«bytes» en medio
/// del texto español, igual que las fechas de r42 (r57).
/// La magnitud es la de BuildLogBundle.size del original
/// (binaria: 1 500 000 B son «1,4 MB», no «1,5 MB» de
/// dividir por 1000; 1500 B, «1 KB») (r58).
func textoTamanoArchivo(_ bytes: Int64) -> String {
    if bytes >= 10_737_418_240 {
        return "\(numeroEspanol(Int((Double(bytes) / 1_073_741_824).rounded()))) GB"
    }
    // Desde donde el MB con un decimal redondearía a
    // «1.024,0 MB» (r109-07.8), ya es GB.
    if bytes >= 1_073_689_395 {
        return formatoJava(Double(bytes) / 1_073_741_824, 1)
            + " GB"
    }
    if bytes >= 1_048_576 {
        return formatoJava(Double(bytes) / 1_048_576, 1)
            + " MB"
    }
    if bytes >= 1024 {
        // Con miles (r263-07.4): el KB de
        // cuatro cifras salía crudo.
        return "\(numeroEspanol(Int(bytes >> 10))) KB"
    }
    return plural(Int(bytes), "byte", "bytes")
}

/// «quedan X y hacen falta Y» sin que el redondeo
/// los iguale (r228-08.1): con 1,0 MB libres y
/// 1,0 MB necesarios el aviso de espacio parecía
/// decir que cabía; si el texto redondeado coincide
/// y los bytes no, van los bytes exactos.
func textoEspacioInsuficiente(libre: Int64,
                              necesario: Int64) -> String {
    let quedan = textoTamanoArchivo(max(0, libre))
    let hacenFalta = textoTamanoArchivo(necesario)
    if quedan != hacenFalta || max(0, libre) == necesario {
        return "quedan \(quedan) y hacen falta "
            + "\(hacenFalta)"
    }
    return "quedan "
        + plural(Int(max(0, libre)), "byte", "bytes")
        + " y hacen falta "
        + plural(Int(necesario), "byte", "bytes")
}

/// Número con su sustantivo en singular o plural
/// (r104: «1 segundos/1 usuarios» no salen).
/// Entero con separador de miles en español
/// (r257-07.3): «10.000» como ya dicen los
/// textos de topes, no «10000» en conteos,
/// bytes exactos ni horas jugadas.
func numeroEspanol(_ n: Int) -> String {
    let digitos = String(n.magnitude) // r281 (07-1): abs(Int.min) atrapaba
    var salida = n < 0 ? "-" : ""
    for (indice, caracter) in digitos.enumerated() {
        if indice > 0,
           (digitos.count - indice) % 3 == 0 {
            salida += "."
        }
        salida.append(caracter)
    }
    return salida
}

func plural(_ n: Int, _ singular: String,
            _ plural: String) -> String {
    "\(numeroEspanol(n)) \(n == 1 ? singular : plural)"
}

/// Sin el blanco que recortan los lectores C
/// (espacio/tab/CR/LF) en los bordes
/// (r259-07.2): una elección guardada con
/// « auto » se perdía aunque el lector la
/// acepta recortada. Solo textos cortos: lo
/// de más de 64 bytes no es una opción y
/// vuelve tal cual, sin escanearlo entero.
func recorteBlancoC(_ texto: String) -> String {
    guard texto.utf8.prefix(65).count <= 64
    else { return texto }
    var inicio = texto.utf8.startIndex
    while inicio < texto.utf8.endIndex,
          texto.utf8[inicio] == 32
              || texto.utf8[inicio] == 9
              || texto.utf8[inicio] == 13
              || texto.utf8[inicio] == 10 {
        inicio = texto.utf8.index(after: inicio)
    }
    var fin = texto.utf8.endIndex
    while fin > inicio {
        let anterior = texto.utf8.index(before: fin)
        guard texto.utf8[anterior] == 32
                || texto.utf8[anterior] == 9
                || texto.utf8[anterior] == 13
                || texto.utf8[anterior] == 10
        else { break }
        fin = anterior
    }
    return inicio == texto.utf8.startIndex
        && fin == texto.utf8.endIndex
        ? texto : String(texto[inicio..<fin])
}

func opcionValida(_ guardada: String, en opciones: [String],
                  defecto: String) -> String {
    if opciones.contains(guardada) { return guardada }
    // La misma opción en otra caja ASCII
    // (r224-07.2): un estado restaurado con
    // «mínimo», «ES-419» o «personalizado»
    // no casaba con la lista y caía al
    // defecto, perdiendo la elección. Solo
    // caja ASCII: los acentos siguen
    // mandando («minimo» no es «Mínimo») y
    // una ligadura/Kelvin no fabrica otra
    // opción. Ninguna lista tiene gemelas
    // que solo difieran en caja ASCII; si
    // las hubiera, la primera manda. Tope
    // antes de plegar: ninguna opción real
    // pasa de 64 bytes.
    guard guardada.utf8.prefix(65).count <= 64
    else { return defecto }
    // Y sin el blanco de los bordes
    // (r259-07.2), como recortan los
    // lectores C: « auto » es la misma
    // elección que «auto».
    let plegada = minusculasASCII(
        recorteBlancoC(guardada))
    return opciones.first {
        minusculasASCII($0) == plegada
    } ?? defecto
}

/// Enum guardado por su texto en español, en
/// cualquier caja ASCII (r224-07.3): el
/// `Codable` del rawValue casa exacto y un
/// «actualización»/«portátil»/«metalfx»
/// restaurado caía a desconocido/nil, como
/// si la elección no existiera. Nil si no
/// casa con ningún caso, como antes.
func enumValido<T: RawRepresentable & CaseIterable>(
    _ guardado: String?) -> T?
where T.RawValue == String {
    guard let guardado else { return nil }
    let texto = opcionValida(
        guardado, en: T.allCases.map(\.rawValue),
        defecto: "")
    return texto.isEmpty ? nil : T(rawValue: texto)
}

/// Sin repetidos, conservando el orden: una lista guardada
/// con ids duplicados rompe la identidad de los ForEach
/// (filas que se pisan, toques que van a otra fila).
func sinDuplicados<T: Identifiable>(_ lista: [T]) -> [T]
where T.ID: Hashable {
    var vistos: Set<T.ID> = []
    vistos.reserveCapacity(lista.count) // r136 (06-4)
    // Por índices (r200-07.1): filter copiaba cada
    // elemento (juego entero, hasta 10 000) para leer
    // su id; la copia solo entra si es nuevo.
    var salida: [T] = []
    salida.reserveCapacity(lista.count)
    for indice in lista.indices
    where vistos.insert(lista[indice].id).inserted {
        salida.append(lista[indice])
    }
    return salida
}

/// «1 archivo» / «3 archivos», sin «truco(s)».
func textoCantidad(_ n: Int, _ singular: String,
                   _ plural: String) -> String {
    // Con miles en español (r260-07.5),
    // como plural en r257-07.3: «10000
    // listos/importados» salía crudo.
    "\(numeroEspanol(n)) \(n == 1 ? singular : plural)"
}

func sinDuplicados(_ lista: [String]) -> [String] {
    var vistos: Set<String> = []
    vistos.reserveCapacity(lista.count) // r136 (06-5)
    // Por índices (r200-07.1): filter copiaba cada
    // cadena para hashearla; solo entra la nueva.
    var salida: [String] = []
    salida.reserveCapacity(lista.count)
    for indice in lista.indices
    where vistos.insert(lista[indice]).inserted {
        salida.append(lista[indice])
    }
    return salida
}

/// Filtrar/transformar, deduplicar y recortar parando
/// al llegar al tope: la cadena
/// `.map{}.filter{}.prefix(n)` sobre una lista guardada
/// tocada recorría y transformaba las 100 000 filas de
/// ListaTolerante para quedarse con 16/32/64 (regex de
/// aspectos incluido) y colgaba el arranque. El
/// resultado es el mismo: solo viajan `maximo`.
func primerosUnicos(
    _ lista: [String], maximo: Int,
    // Clave de unicidad distinta del
    // valor (r253-08.1): los kits
    // importados se deduplican por su
    // plegado APFS sin cambiar el nombre
    // que se enseña; el resto, como
    // siempre, por el propio valor.
    claveUnicidad: (String) -> String = { $0 },
    transformar: (String) -> String?)
    -> [String] {
    var vistos: Set<String> = []
    var salida: [String] = []
    // r136 (06-6): la salida nunca pasa del tope ni de la lista.
    vistos.reserveCapacity(max(0, min(maximo, lista.count)))
    salida.reserveCapacity(max(0, min(maximo, lista.count)))
    // Por índices (r202-07.1): el for
    // copiaba cada cadena guardada
    // (hasta 100 000) para transformarla.
    for indice in lista.indices {
        if salida.count >= maximo { break }
        guard let valor = transformar(lista[indice]),
              vistos.insert(
                  claveUnicidad(valor)).inserted
        else { continue }
        salida.append(valor)
    }
    return salida
}

/// Un juego del catálogo de perfiles de Peanuts Native (`games/<titleID>/game.tsv`).
/// Además de nombre y versiones viajan los datos de perfil
/// que la UI consume (tools/generar_catalogo.py): el defecto
/// de fps/variante, modos y topes, plan de aspecto, aspectos
/// de cámara, escenas y UI a otra forma. Sin ellos el
/// defecto del perfil no llegaba al iPhone: el motor iOS
/// ignora `fps_limit` del perfil (solo Android lo aplica,
/// hle_fpslock.c) y nadie emitía DM_ASPECT_PLAN.
struct JuegoCatalogo: Codable, Identifiable, Hashable {
    struct Variante: Codable, Hashable {
        var nombre: String
        var etiqueta: String
    }
    struct Escena: Codable, Hashable {
        var nombre: String
        var etiqueta: String
    }
    let titleID: String
    let nombre: String
    let versiones: [String]
    /// Versiones numéricas de Switch (262144 = la 1.3.0):
    /// el nombre de un volcado trae [v262144], no la de
    /// pantalla, y compararla solo con `versiones` marcaba
    /// «versión no probada» una copia con perfil.
    var versionesNumero: [String] = []
    /// También conocido como (release/games.tsv): FE3H,
    /// BDSP… para la búsqueda del catálogo (GameSearch).
    var aka: [String] = []
    /// Nombre del jugador (release/games.tsv) cuando
    /// difiere del del perfil: manda en «Juegos con
    /// perfil» y su búsqueda, como en About del
    /// original; la biblioteca sigue con el del perfil.
    var nombreCatalogo: String?
    /// Tiene companion de doble pantalla (games.tsv).
    var companion: Bool = false
    /// Llegó en esta versión de la app (since == VERSION).
    var esNuevo: Bool = false
    /// Esa versión (el VERSION del generador), para la
    /// etiqueta «Nuevo en X»: fija en la UI, al subir de
    /// versión mentía (r33). nil en catálogos viejos.
    var nuevoEn: String?
    /// Cuentas de GitHub de quienes lo trajeron.
    var colaboradores: [String] = []
    var nombreParaCatalogo: String { nombreCatalogo ?? nombre }
    /// Versiones de pantalla como `Entry.versions` del
    /// original: un build sin display y con número > 0 se
    /// lee v<número>>16> (o v<número>), no «sin registrar»
    /// —Disco Elysium enseñaba eso en la fila y la ficha
    /// mientras «Qué volcar» decía v13 (r31)—. La base
    /// sin versión (número 0, display "") sigue fuera.
    /// Sin números alineados (estado viejo) manda el
    /// display tal cual, como antes.
    var versionesPantalla: [String] {
        // Por índices (r200-07.6): filter y
        // zip/compactMap copiaban cada display y
        // número (hasta 64) por acceso; solo entra
        // el que se enseña, en el mismo orden.
        var salida: [String] = []
        salida.reserveCapacity(versiones.count)
        guard versiones.count == versionesNumero.count
        else {
            for indice in versiones.indices
            where !versiones[indice].isEmpty {
                salida.append(versiones[indice])
            }
            return salida
        }
        for indice in versiones.indices {
            if !versiones[indice].isEmpty {
                salida.append(versiones[indice])
                continue
            }
            guard let numero = Int(
                versionesNumero[indice]), numero > 0
            else { continue }
            salida.append(numero % 65536 == 0
                ? "v\(numero / 65536)" : "v\(numero)")
        }
        return salida
    }
    /// versionesPantalla ya unidas, o nil si
    /// no hay (r151-07.9): cada fila/tarjeta
    /// calculaba la lista dos veces por render
    /// (isEmpty y joined), con zip/compactMap
    /// de hasta 64 pares.
    var textoVersionesPantalla: String? {
        // Unido en una pasada (r168-07.7):
        // versionesPantalla materializaba la
        // lista (zip/compactMap o filter) en
        // cada fila/tarjeta por render solo
        // para unirla. Mismos elementos y
        // orden que versionesPantalla.
        // En el sitio (r190-07.5): cada
        // anade copiaba lo ya unido
        // (hasta 64 versiones por fila y
        // render, cuadrático en el texto
        // final). Mismo texto y mismo nil
        // sin versiones.
        var salida = ""
        var haySalida = false
        func anade(_ version: String) {
            if haySalida { salida += ", " }
            salida += version
            haySalida = true
        }
        // Por índices (r201-07.3): zip/for
        // copiaban display y número (hasta 64)
        // por fila y render; se lee en el
        // sitio, mismo texto.
        if versiones.count == versionesNumero.count {
            for indice in versiones.indices {
                if !versiones[indice].isEmpty {
                    anade(versiones[indice])
                } else if let numero = Int(
                    versionesNumero[indice]),
                          numero > 0 {
                    anade(numero % 65536 == 0
                        ? "v\(numero / 65536)"
                        : "v\(numero)")
                }
            }
        } else {
            for indice in versiones.indices
            where !versiones[indice].isEmpty {
                anade(versiones[indice])
            }
        }
        return haySalida ? salida : nil
    }
    var fpsLimitePerfil: Int = 0        // fps_limit, 0 = sin fila
    var fpsSoloPresenta: Bool = false   // fps_limit_present
    var fpsDefectoDelJuego: Bool = false // fps_owned_default
    var fpsDesacoplado: Bool = false    // fps_decouple
    var fpsModos: [Int] = []            // fps_modes
    var fpsLimiteMax: Int = 60          // fps_limit_max
    var fpsLimiteMin: Int = 20          // fps_limit_min
    var fpsObjetivoPerfil: Int = 0      // fps_target (viaja en profile.bin)
    var tienePlanFpsLocker: Bool = false
    /// Solo divisores enteros de 60 (FrameRateCaps.paceCaps:
    /// paso entero o locker vsync_u32): sus caps son
    /// {el del juego, 60, 30, 20}, sin 40/45. Lo emite
    /// tools/generar_catalogo.py (r26); sin fps_modes solo
    /// afecta a Advance Wars 1+2 y Fire Emblem Engage.
    var fpsSoloDivisores: Bool = false
    var variantes: [Variante] = []
    var aspectosCamara: [String] = []   // filas aspect
    var planAspecto: String = ""        // aspect_plan, formato DM_ASPECT_PLAN
    /// Plan nunca corrido en un dispositivo
    /// (aspectUntestedOf: release/aspect-tested.tsv no
    /// lo lista): Fill lo dice en el original y aquí
    /// «Forma de la pantalla» se ofrecía sin aviso en
    /// 35 de los 39 juegos con plan (r71).
    var planSinProbar: Bool = false
    var escenas: [Escena] = []          // scene_scale/scene_arg
    var uiOtraForma: Bool = false       // ue_ui_layout
    /// Modo consola del perfil (ScreenMode): fijo,
    /// portatil-perfil, portatil-defecto o poca-ram;
    /// vacío = sobremesa. Sin esto se ofrecía
    /// Sobremesa en juegos que necesitan portátil
    /// (r71).
    var modoConsolaPerfil: String = ""
    var modoConsolaNota: String = ""
    /// Fila local_play del perfil (LdnGames del
    /// original): "" sin fila, "0" sin Peanuts Local,
    /// "tested …" probado y las palabras del juego
    /// tras él. La puerta (imports nn::ldn + fila),
    /// el chip y las palabras los lee LocalRed
    /// (ofreceLocal/localProbado/palabrasLocal, r79);
    /// aquí solo viaja la fila, ausente = "".
    var localPlay: String = ""
    var id: String { titleID }

    init(titleID: String, nombre: String, versiones: [String]) {
        self.titleID = titleID
        self.nombre = nombre
        self.versiones = versiones
    }

    // Tolerante: una entrada sin versiones no tumba el
    // catálogo entero ni la biblioteca guardada.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Solo componente seguro: el title ID se interpola
        // en rutas (packs/, saves/, temp/, logs/…) y uno
        // guardado con «../» salía de su carpeta. Los
        // internos SINID-… siguen valiendo. Un title ID de
        // 16 hex se normaliza a mayúsculas: en APFS de iOS
        // (sensible a mayúsculas) packs/<id en minúsculas>
        // es otra carpeta que la que crea el constructor y
        // el juego parecía sin construir para siempre.
        let crudo = c.decodeTolerante(String.self, forKey: .titleID)
            ?? ""
        // Topes por prefijo (r175-07.5): utf8.count
        // recorría enteros campos guardados de
        // megas (clave del montón, title ID, plan,
        // rutas, escena) para rechazarlos por
        // largo al decodificar. Mismos veredictos.
        // Tope amplio: un SINID-<nombre> de un archivo con
        // nombre largo pasa de 128 bytes y con el tope
        // anterior se vaciaba al recargar el estado (la
        // entrada quedaba con id vacío y se fundía con
        // cualquier otra igual).
        // Juicios ASCII por bytes (r194-07.1):
        // contains/allSatisfy/count por grafemas
        // en el decode de cada juego del
        // catálogo/biblioteca (hasta 10 000, plan
        // de 8 192). Lo válido es ASCII: letra,
        // número y hex son los rangos de bytes.
        let seguro = crudo.utf8.prefix(1025).count <= 1024
            && !crudo.utf8.contains(47)
            && rutaRelativaSegura(crudo) == crudo ? crudo : ""
        titleID = seguro.utf8.prefix(17).count == 16
            && seguro.utf8.allSatisfy({
                (48...57).contains($0)
                    || (65...70).contains($0)
                    || (97...102).contains($0)
            }) ? seguro.uppercased() : seguro
        // Nombre visible: bidi/invisibles fuera, como el
        // resto (r74); el generador ya los rechaza, pero
        // un estado restaurado los pintaba disfrazados.
        // Solo invisibles/bidi: quedaba «» en tarjeta
        // y diálogos (r206-07.3), como los nombres de
        // configuración ya caen a nil si quedan vacíos.
        let nombreSaneado = textoSeguroAcotado(
            c.decodeTolerante(String.self, forKey: .nombre)
                ?? titleID, maximo: 256)
        nombre = nombreSaneado.isEmpty
            ? titleID : nombreSaneado
        // Builds emparejados (r30): versiones[i] es el
        // display de versionesNumero[i], con "" para la
        // base sin versión. Deduplicar cada lista por su
        // lado rompía el emparejamiento y el «por qué lo
        // encontró» de una búsqueda [v<número>] enseñaba
        // la versión de otro build. Un estado viejo, con
        // las listas desalineadas, se lee como antes.
        // Sin mapear las 100 000 filas por adelantado:
        // el recorte a 64 bytes se hace por fila dentro
        // de cada bucle, que para al llegar a 64.
        let versionesCrudas = c.decodeListaTolerante(
            String.self, forKey: .versiones)
        let numerosCrudos = c.decodeListaTolerante(
            String.self, forKey: .versionesNumero)
        if versionesCrudas.count == numerosCrudos.count,
           !versionesCrudas.isEmpty {
            var pares: [(String, String)] = []
            // Por índices (r201-07.1): zip copiaba
            // display y número de cada fila (hasta
            // 100 000 por juego) antes del corte
            // de 64; el corte va primero y el
            // número solo entra si vale.
            for indicePar in versionesCrudas.indices {
                if pares.count >= 64 { break }
                let display = textoSeguroAcotado(
                    versionesCrudas[indicePar],
                    maximo: 64)
                // Solo viajan 64: seguir deduplicando
                // hasta 100 000 filas con contains
                // lineal era cuadrático y colgaba el
                // arranque con un estado/catálogo
                // tocado; el resultado no cambia.
                // Topes por prefijo (r175-07.4):
                // utf8.count recorría enteras filas
                // guardadas de megas (100 000) para
                // rechazarlas por largo al arrancar;
                // igual en nuevoEn/colaboradores/
                // variantes/escenas. Mismos veredictos.
                // Tope por bytes, no grafemas
                // (r151-07.4): numero.count recorría
                // entera una fila guardada de megas
                // (100 000 filas) antes del
                // allSatisfy ASCII; con bytes el
                // veredicto es el mismo, porque lo
                // válido es ASCII de un byte. Igual
                // en nuevoEn/colaboradores/variantes/
                // escenas/plan/escenaResolucion.
                let numeroValido =
                    numerosCrudos[indicePar].utf8
                        .prefix(13).count <= 12
                    && numerosCrudos[indicePar].utf8
                        .allSatisfy({
                            (48...57).contains($0)
                        }) ? numerosCrudos[indicePar] : ""
                var repetido = false
                for indiceVisto in pares.indices
                where pares[indiceVisto].0 == display
                    && pares[indiceVisto].1
                        == numeroValido {
                    repetido = true
                    break
                }
                if !repetido {
                    pares.append((display, numeroValido))
                }
            }
            // Una pasada (r201-07.2): dos map
            // copiaban cada tupla (hasta 64) por
            // juego al decodificar; mismos pares
            // y orden en las dos listas.
            versiones = []
            versionesNumero = []
            versiones.reserveCapacity(pares.count)
            versionesNumero.reserveCapacity(pares.count)
            for indicePar in pares.indices {
                versiones.append(pares[indicePar].0)
                versionesNumero.append(pares[indicePar].1)
            }
        } else {
            // Filtrar antes de recortar: filas inválidas
            // al principio desplazaban las válidas.
            versiones = primerosUnicos(
                versionesCrudas, maximo: 64) {
                let display = textoSeguroAcotado($0, maximo: 64)
                return display.isEmpty ? nil : display
            }
            versionesNumero = primerosUnicos(
                numerosCrudos, maximo: 64) {
                !$0.isEmpty && $0.utf8.prefix(13).count <= 12
                    && $0.utf8.allSatisfy({
                        (48...57).contains($0)
                    }) ? $0 : nil
            }
        }
        aka = primerosUnicos(
            c.decodeListaTolerante(String.self, forKey: .aka),
            maximo: 16) {
            let nombre = textoSeguroAcotado($0, maximo: 64)
            return nombre.isEmpty ? nil : nombre
        }
        let nombreCatalogoCrudo = textoSeguroAcotado(
            c.decodeTolerante(String.self,
                              forKey: .nombreCatalogo) ?? "",
            maximo: 256)
        nombreCatalogo = nombreCatalogoCrudo.isEmpty
            || nombreCatalogoCrudo == nombre
            ? nil : nombreCatalogoCrudo
        companion = c.decodeTolerante(
            Bool.self, forKey: .companion) ?? false
        esNuevo = c.decodeTolerante(
            Bool.self, forKey: .esNuevo) ?? false
        // Solo una versión como la del generador
        // (0.2.3): otra cosa guardada no se pinta como
        // versión en la etiqueta «Nuevo en …». \z y no
        // $: el $ de ICU casa antes de un salto final y
        // «0.2.3\n»/«4:3\n» pasaban como válidos (r52).
        nuevoEn = c.decodeTolerante(
            String.self, forKey: .nuevoEn).flatMap {
            $0.utf8.prefix(33).count <= 32
                && Self.regexNuevoEn.firstMatch(
                    in: $0,
                    range: NSRange($0.startIndex...,
                                   in: $0)) != nil
                ? $0 : nil
        }
        colaboradores = primerosUnicos(
            c.decodeListaTolerante(String.self,
                                   forKey: .colaboradores),
            maximo: 32) {
            !$0.isEmpty && $0.utf8.prefix(40).count <= 39
                && $0.utf8.allSatisfy({
                    (65...90).contains($0)
                        || (97...122).contains($0)
                        || (48...57).contains($0)
                        || $0 == 45
                }) ? $0 : nil
        }
        // Válidos por switch (r190-07.9):
        // el array literal se construía
        // por campo y juego al decodificar
        // el catálogo/biblioteca (hasta
        // 10 000). Mismos válidos.
        func fps(_ clave: CodingKeys,
                 _ valido: (Int) -> Bool,
                 _ defecto: Int) -> Int {
            let v = c.decodeTolerante(Int.self, forKey: clave)
                ?? defecto
            return valido(v) ? v : defecto
        }
        fpsLimitePerfil = fps(.fpsLimitePerfil, {
            switch $0 {
            case 0, 15, 20, 30, 40, 45, 60, 90, 120:
                true
            default: false
            }
        }, 0)
        fpsSoloPresenta = c.decodeTolerante(
            Bool.self, forKey: .fpsSoloPresenta) ?? false
        fpsDefectoDelJuego = c.decodeTolerante(
            Bool.self, forKey: .fpsDefectoDelJuego) ?? false
        fpsDesacoplado = c.decodeTolerante(
            Bool.self, forKey: .fpsDesacoplado) ?? false
        let modos = c.decodeListaTolerante(Int.self,
                                           forKey: .fpsModos)
        // Sin literal por elemento ni
        // sorted/Set (r168-07.8): el array de
        // válidos se construía por modo y
        // sorted+Set copiaban la lista en cada
        // decode del catálogo; ordenado sin
        // repetidos es estrictamente creciente
        // entre vecinos, lo mismo que
        // sorted y sin duplicados.
        fpsModos = modos.count <= 7
            && modos.allSatisfy({
                switch $0 {
                case 20, 30, 40, 45, 60, 90, 120: true
                default: false
                }
            }) && modos.contains(60)
            && zip(modos, modos.dropFirst())
                .allSatisfy { $0 < $1 } ? modos : []
        fpsLimiteMax = fps(.fpsLimiteMax, {
            switch $0 {
            case 60, 90, 120: true
            default: false
            }
        }, 60)
        fpsLimiteMin = fps(.fpsLimiteMin, {
            switch $0 {
            case 20, 30: true
            default: false
            }
        }, 20)
        fpsObjetivoPerfil = fps(.fpsObjetivoPerfil, {
            switch $0 {
            case 0, 15, 20, 30, 40, 45, 60: true
            default: false
            }
        }, 0)
        tienePlanFpsLocker = c.decodeTolerante(
            Bool.self, forKey: .tienePlanFpsLocker) ?? false
        fpsSoloDivisores = c.decodeTolerante(
            Bool.self, forKey: .fpsSoloDivisores) ?? false
        // Bucle con parada al tope, como primerosUnicos:
        // filtrar y mapear las 100 000 filas para
        // quedarse con 16 colgaba el arranque.
        var nombresVariante: Set<String> = []
        var variantesValidas: [Variante] = []
        nombresVariante.reserveCapacity(16) // r136 (06-7)
        variantesValidas.reserveCapacity(16)
        // Por índices (r200-07.5): el for copiaba cada
        // variante decodificada para leer nombre y
        // etiqueta; solo se copia la que entra.
        let variantesCrudas = c.decodeListaTolerante(
            Variante.self, forKey: .variantes)
        for indiceVariante in variantesCrudas.indices {
            if variantesValidas.count >= 16 { break }
            guard !variantesCrudas[indiceVariante]
                      .nombre.isEmpty,
                  variantesCrudas[indiceVariante].nombre
                      .utf8.prefix(65).count <= 64,
                  variantesCrudas[indiceVariante].nombre
                      .utf8.allSatisfy({
                      (65...90).contains($0)
                          || (97...122).contains($0)
                          || (48...57).contains($0)
                          || $0 == 95 || $0 == 45
                  }),
                  // Gemela por caja fuera, como el
                  // generador (r54): «Foo»/«foo» son la
                  // misma carpeta de variante en APFS.
                  nombresVariante.insert(
                      minusculasASCII(
                          variantesCrudas[indiceVariante]
                              .nombre)).inserted
            else { continue }
            // Etiqueta vacía: fila en blanco en el
            // picker; manda el nombre, como el
            // generador sin columna de etiqueta.
            let etiqueta = textoSeguroAcotado(
                variantesCrudas[indiceVariante].etiqueta,
                maximo: 64)
            variantesValidas.append(Variante(
                nombre: variantesCrudas[indiceVariante]
                    .nombre,
                etiqueta: etiqueta.isEmpty
                    ? variantesCrudas[indiceVariante]
                        .nombre : etiqueta))
        }
        variantes = variantesValidas
        aspectosCamara = primerosUnicos(
            c.decodeListaTolerante(String.self,
                                   forKey: .aspectosCamara),
            maximo: 16) {
            // Por bytes (r151-07.7), sin regex:
            // «999:999» son 7 y una fila de MiB
            // no entra a ningún motor.
            Self.esAspecto($0) ? $0 : nil
        }
        // El plan va crudo a DM_ASPECT_PLAN: solo el alfabeto
        // de aspectPlanOf (hex, comas, punto y coma, guiones
        // bajos y la m de m0x…), con tope.
        let plan = c.decodeTolerante(String.self,
                                     forKey: .planAspecto) ?? ""
        planAspecto = plan.utf8.prefix(8193).count <= 8192
            && plan.utf8.allSatisfy({
            (65...90).contains($0)
                || (97...122).contains($0)
                || (48...57).contains($0)
                || $0 == 44 || $0 == 59 || $0 == 95
        }) ? plan : ""
        planSinProbar = !planAspecto.isEmpty
            && (c.decodeTolerante(
                Bool.self, forKey: .planSinProbar) ?? false)
        var nombresEscena: Set<String> = []
        var escenasValidas: [Escena] = []
        nombresEscena.reserveCapacity(32) // r136 (06-8)
        escenasValidas.reserveCapacity(32)
        // Por índices (r200-07.5), como variantes.
        let escenasCrudas = c.decodeListaTolerante(
            Escena.self, forKey: .escenas)
        for indiceEscena in escenasCrudas.indices {
            if escenasValidas.count >= 32 { break }
            guard !escenasCrudas[indiceEscena]
                      .nombre.isEmpty,
                  escenasCrudas[indiceEscena].nombre
                      .utf8.prefix(65).count <= 64,
                  escenasCrudas[indiceEscena].nombre
                      .utf8.allSatisfy({
                      (65...90).contains($0)
                          || (97...122).contains($0)
                          || (48...57).contains($0)
                          || $0 == 95 || $0 == 45
                  }),
                  nombresEscena.insert(
                      minusculasASCII(
                          escenasCrudas[indiceEscena]
                              .nombre)).inserted
            else { continue }
            let etiqueta = textoSeguroAcotado(
                escenasCrudas[indiceEscena].etiqueta,
                maximo: 128)
            // Etiqueta vacía tal cual (r68): el
            // clean() del original la deja así y
            // rellenarla con el nombre enseñaba
            // otra fila en el picker.
            escenasValidas.append(Escena(
                nombre: escenasCrudas[indiceEscena]
                    .nombre,
                etiqueta: etiqueta))
        }
        escenas = escenasValidas
        uiOtraForma = c.decodeTolerante(
            Bool.self, forKey: .uiOtraForma) ?? false
        let modoPerfil = c.decodeTolerante(
            String.self, forKey: .modoConsolaPerfil) ?? ""
        // Por switch (r191-07.8): el
        // literal se construía al
        // decodificar cada juego.
        // Mismos modos aceptados.
        switch modoPerfil {
        case "fijo", "portatil-perfil",
             "portatil-defecto", "poca-ram":
            modoConsolaPerfil = modoPerfil
        default:
            modoConsolaPerfil = ""
        }
        modoConsolaNota = textoSeguroAcotado(
            c.decodeTolerante(
                String.self, forKey: .modoConsolaNota),
            maximo: 256) ?? ""
        // Como el nombre: las palabras se pintan en
        // los pasos de Local y un estado tocado no
        // las disfraza con bidi/invisibles (r78).
        localPlay = textoSeguroAcotado(
            c.decodeTolerante(
                String.self, forKey: .localPlay) ?? "",
            maximo: 256)
    }

    /// La lista de límite de fps del original
    /// (FrameRateCaps.limited): desacoplado, fps_limit,
    /// solo-presenta sin fps_limit, o fps_owned_default.
    var esLimitadoPerfil: Bool {
        fpsDesacoplado || fpsLimitePerfil > 0
            || (fpsSoloPresenta && fpsLimitePerfil == 0)
            || fpsDefectoDelJuego
    }
    /// FrameRateCaps.ownedBefore: arrancaba «el del juego»
    /// antes de 0.1.8 y ahora arranca a su defecto (60).
    var defectoAntesDelJuego: Bool {
        (fpsSoloPresenta && fpsLimitePerfil == 0
            && !fpsDesacoplado) || fpsDefectoDelJuego
    }
    /// Límites que el perfil ofrece (paceCaps sin pantalla):
    /// los modos si los hay; si no, hasta fps_limit_max y
    /// desde fps_limit_min. Sin lista de límite, la de
    /// siempre de esta app.
    // Listas fijas una vez (r169-07.10):
    // el literal y su filter se construían
    // en cada acceso, y el defecto/efectivo
    // accedían varias veces por render.
    private static let limitesSoloDivisores = [20, 30, 60]
    private static let limitesObjetivo = [15, 20, 30, 40, 45, 60]
    private static let limites60Min20 = [20, 30, 40, 45, 60]
    private static let limites60Min30 = [30, 40, 45, 60]
    private static let limites90Min20 = [20, 30, 40, 45, 60, 90]
    private static let limites90Min30 = [30, 40, 45, 60, 90]
    private static let limites120Min20 =
        [20, 30, 40, 45, 60, 90, 120]
    private static let limites120Min30 =
        [30, 40, 45, 60, 90, 120]

    var limitesFpsOfrecidos: [Int] {
        if !fpsModos.isEmpty {
            // paceCaps devuelve los modos; targetCaps los
            // recorta a 60: el objetivo del host no pasa
            // de 60 (target_ok) y un 90/120 elegido en un
            // juego sin lista de límite no hacía nada y
            // dejaba el log en rojo (r29).
            return esLimitadoPerfil
                ? fpsModos : fpsModos.filter { $0 <= 60 }
        }
        if fpsSoloDivisores && esLimitadoPerfil {
            // paceCaps del original: {el del juego, 60, 30,
            // 20}; 40/45 no son divisores enteros de 60 y
            // su paso entero/locker vsync no los sostiene.
            return Self.limitesSoloDivisores
        }
        if esLimitadoPerfil {
            // paceMax del original: fps_limit_max solo
            // para limitado no desacoplado con fps_limit
            // o solo-presenta; desacoplado y
            // fps_owned_default a secas topan a 60.
            let maximo = !fpsDesacoplado
                && (fpsLimitePerfil > 0
                    || (fpsSoloPresenta && fpsLimitePerfil == 0))
                ? fpsLimiteMax : 60
            switch (maximo, fpsLimiteMin) {
            case (60, 20): return Self.limites60Min20
            case (60, 30): return Self.limites60Min30
            case (90, 20): return Self.limites90Min20
            case (90, 30): return Self.limites90Min30
            case (120, 20): return Self.limites120Min20
            case (120, 30): return Self.limites120Min30
            default:
                return [20, 30, 40, 45, 60, 90, 120]
                    .filter {
                        $0 <= maximo && $0 >= fpsLimiteMin
                    }
            }
        }
        // Lista objetivo (targetCaps): 15 a 60, nunca
        // 90/120 (target_ok del host los rechaza).
        return Self.limitesObjetivo
    }
    /// El límite sin elección del jugador ni global
    /// (Prefs.paceCap): el defecto de ownedBefore (60, o
    /// 30 sin 60 en sus modos, o 0 = el del juego), si no
    /// el fps_limit del perfil; nil = el perfil no pone
    /// límite (manda fps_target de profile.bin o el juego).
    /// El perfil gana al global, como en el original.
    var limiteFpsDefectoPerfil: Int? {
        defectoPerfil(ofrecidos: limitesFpsOfrecidos)
    }

    private func defectoPerfil(ofrecidos: [Int]) -> Int? {
        if defectoAntesDelJuego {
            if ofrecidos.contains(60) { return 60 }
            if ofrecidos.contains(30) { return 30 }
            return 0
        }
        if fpsLimitePerfil > 0 {
            // fpsMode: un límite fuera de los modos cae a 60.
            if !fpsModos.isEmpty,
               !fpsModos.contains(fpsLimitePerfil) { return 60 }
            return fpsLimitePerfil
        }
        // Desacoplado sin fps_limit: el perfil no pone
        // límite y manda el global de pantalla principal
        // (Prefs.paceCap cae a fps_cap); antes salía 60
        // fijo y un global 30/20/15 nunca mandaba (r62).
        return nil
    }
    /// ¿Este límite lo ofrece el perfil? 0 («el del
    /// juego») siempre; el resto, solo si está entre los
    /// ofrecidos. Antes de r23 la página ofrecía 15–120 a
    /// todos: una elección guardada de entonces (120 en un
    /// juego con modos 30/60, 15 en uno con mínimo 30)
    /// seguía emitiéndose tal cual, sin fila que la
    /// enseñara en la página ni tag en el menú en el
    /// juego, y pisaba el tope del perfil.
    func limiteFpsValido(_ limite: Int?) -> Int? {
        guard let limite else { return nil }
        return limite == 0 || limitesFpsOfrecidos.contains(limite)
            ? limite : nil
    }
    /// Límite efectivo: elección del juego, defecto del
    /// perfil, global; nil = no escribir límite. Una
    /// elección (o un global, p. ej. 15 en un juego con
    /// modos 20/30/60 sin defecto de perfil) fuera de lo
    /// ofrecido no manda: cae al siguiente escalón, como
    /// si no estuviera fijada.
    func limiteFpsEfectivo(eleccion: Int?,
                           global: Int?) -> Int? {
        // Ofrecidos una vez (r169-07.10): la
        // elección, el defecto y el global los
        // reconstruían cada uno por acceso.
        let ofrecidos = limitesFpsOfrecidos
        if let eleccion,
           eleccion == 0 || ofrecidos.contains(eleccion) {
            return eleccion
        }
        if let defecto = defectoPerfil(ofrecidos: ofrecidos) {
            return defecto
        }
        // Desacoplado sin fps_limit: el global en la lista
        // pace del original (FrameRateCaps.paceOf: sin
        // fijar o 0 = 60, 15 se lee 20); fuera de los
        // modos del perfil cae a 60, como fpsMode (r62).
        if fpsDesacoplado, fpsLimitePerfil == 0,
           !defectoAntesDelJuego {
            let mapeado = global.map {
                $0 == 0 ? 60 : $0 < 30 ? 20 : $0
            } ?? 60
            return ofrecidos.contains(mapeado)
                ? mapeado : 60
        }
        guard let global else { return nil }
        return global == 0 || ofrecidos.contains(global)
            ? global : nil
    }
    /// FrameRateCaps.limitRate(onScreen) del original:
    /// un 90/120 guardado corre a lo que la pantalla da
    /// (120 en 60 Hz corre a 60); hz desconocido, tal cual.
    static func capadoPantalla(_ limite: Int?,
                               hz: Int) -> Int? {
        guard let limite else { return nil }
        return limite > 60 && hz > 0
            ? max(60, min(limite, hz)) : limite
    }
    /// Etiqueta de un límite en los pickers, con la nota
    /// del original si esta pantalla no lo da (r63): el
    /// valor guardado no se borra, corre capado.
    static func etiquetaLimite(_ limite: Int, hz: Int) -> String {
        guard limite > 60 else { return "\(limite)" }
        let corre = capadoPantalla(limite, hz: hz) ?? limite
        return corre < limite
            ? "\(limite) (experimental; corre a \(corre) "
                + "en esta pantalla)"
            : "\(limite) (experimental)"
    }
    /// Formas que la página ofrece para este juego:
    /// 16:9, las que actúan y 4:3/21:9 (guardadas sin
    /// efecto donde no actúan, como en el original).
    /// «^[1-9][0-9]{0,2}:[1-9][0-9]{0,2}$»
    /// por bytes (r151-07.7): aspectosQueActuan
    /// compilaba la regex por variante y acceso
    /// (la página lo lee tres veces por render,
    /// vía aspectosOfrecidos incluido) y el
    /// decode de aspectos/relación, por fila.
    /// Mismo veredicto: lo válido es ASCII.
    static func esAspecto(_ texto: String) -> Bool {
        // Una pasada sin Array (r169-07.8):
        // Array(utf8) copiaba la etiqueta
        // entera (una fila aspectosCamara
        // artesanal de megas, hasta 100 000
        // filas examinadas en el decode) para
        // un veredicto de 3 a 7 bytes. Mismo
        // «^[1-9][0-9]{0,2}:[1-9][0-9]{0,2}$».
        var corte = -1
        var pos = 0
        for byte in texto.utf8 {
            if pos >= 7 { return false }
            if byte == 58 {
                if corte >= 0 { return false }
                corte = pos
            } else {
                guard byte >= 48, byte <= 57,
                      !(pos == 0 && byte == 48),
                      !(pos == corte + 1 && byte == 48)
                else { return false }
            }
            pos += 1
        }
        return corte >= 1 && corte <= 3
            && pos - corte - 1 >= 1
            && pos - corte - 1 <= 3
    }

    var aspectosOfrecidos: [String] {
        aspectosOfrecidosDesde(aspectosQueActuan)
    }
    /// Ofrecidos desde los que actúan ya
    /// calculados (r191-07.5): la página
    /// pedía ofrecidos y queActuan y el
    /// escaneo de variantes/etiquetas se
    /// hacía dos veces por render, y la
    /// suma copiaba los que actúan.
    /// Mismas formas y orden.
    func aspectosOfrecidosDesde(
        _ queActuan: [String]) -> [String] {
        var formas = ["16:9"]
        // Por índices (r202-07.2): el for
        // copiaba cada forma por render
        // para juzgar si ya estaba.
        for indice in queActuan.indices
        where !formas.contains(queActuan[indice]) {
            formas.append(queActuan[indice])
        }
        // Sin literal (r195-07.9): el array
        // de dos formas se construía por
        // render de la página. Mismo orden.
        if !formas.contains("4:3") {
            formas.append("4:3")
        }
        if !formas.contains("21:9") {
            formas.append("21:9")
        }
        // ScreenShape del original: con cámaras que siguen
        // la forma, «Forma de la pantalla» al final; sin
        // ella la imagen nunca llenaba un iPhone 20:9 (r62).
        // Y con plan de aspecto también (Display › Fill,
        // Profile.fillable): 39 juegos con plan y sin
        // cámara no podían rellenar pese a viajar su
        // plan y la forma real (r64).
        if !aspectosCamara.isEmpty || !planAspecto.isEmpty {
            formas.append("screen")
        }
        return formas
    }
    /// `ScreenShape.ratio` del original para la ventana
    /// apaisada del juego: reducida por el mcd, nada si
    /// está a menos del 4 % de 16:9, recortada a
    /// 4:5–399:100 (r62).
    static func formaPantalla() -> String? {
        // La ventana, como ScreenShape del original
        // (getCurrentWindowMetrics), no la pantalla
        // entera: en LiveContainer/ventana partida la
        // forma real es la de la ventana (r63).
        // La de la ventana clave o la activa
        // (r261-07.3): la primera del
        // conjunto sin orden podía ser otra
        // ventana del teléfono (ventana
        // partida) y la forma aplicada era
        // la suya, no la de la ventana que
        // se ve. r131: no la externa (TV).
        let escenas = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter {
                $0.session.role == .windowApplication
            }
        let escena = escenas.first {
                $0.windows.contains(where: \.isKeyWindow)
            } ?? escenas.first {
                $0.activationState == .foregroundActive
            } ?? escenas.first
        let ventana = escena?.windows.first {
            $0.isKeyWindow
        } ?? escena?.windows.first
        let pantalla = escena?.screen   // r130 (01-9): sin UIScreen.main (deprecado en iOS 26); sin escena ni ventana no hay forma que medir
        guard let limites = ventana?.bounds
                ?? pantalla?.bounds else { return nil }
        let escala = pantalla?.scale ?? 1
        let w = Int((limites.width * escala).rounded())
        let h = Int((limites.height * escala).rounded())
        guard w > 0, h > 0 else { return nil }
        let ancho = max(w, h), alto = min(w, h)
        let a = Double(ancho) / Double(alto)
        if abs(a / (16.0 / 9.0) - 1) < 0.04 { return nil }
        if a < 0.8 { return "4:5" }
        if a > 3.99 { return "399:100" }
        func mcd(_ x: Int, _ y: Int) -> Int {
            y == 0 ? x : mcd(y, x % y)
        }
        let g = mcd(ancho, alto)
        return "\(ancho / g):\(alto / g)"
    }
    /// La relación guardada si es una de las ofrecidas;
    /// otra (un 32:9 de un estado viejo o editado a mano)
    /// no se emite: salía como DM_VK_PICTURE_ASPECT y
    /// DM_ASPECT_PLAN sin fila que la enseñara y la nota
    /// decía que la forma actuaba. Una línea manual del
    /// jugador sigue mandando entera, como siempre.
    func relacionAspectoValida(_ guardada: String?) -> String? {
        guard let guardada,
              aspectosOfrecidos.contains(guardada) else {
            return nil
        }
        return guardada
    }
    /// Formas que actúan en este juego: cámara del host,
    /// variante nativa (etiqueta w:h) y, con plan de
    /// aspecto, las de siempre.
    var aspectosQueActuan: [String] {
        var formas = aspectosCamara
        // Por índices (r199-07.6): el for
        // copiaba cada Variante (dos
        // cadenas) por render de Gráficos
        // para leer su etiqueta.
        for indiceVariante in variantes.indices
        where Self.esAspecto(
                variantes[indiceVariante].etiqueta)
            && !formas.contains(
                variantes[indiceVariante].etiqueta) {
            formas.append(
                variantes[indiceVariante].etiqueta)
        }
        if !planAspecto.isEmpty {
            // Sin literal (r195-07.9).
            if !formas.contains("4:3") {
                formas.append("4:3")
            }
            if !formas.contains("21:9") {
                formas.append("21:9")
            }
        }
        return formas
    }
    /// Versión punteada sin ceros finales: «1.2» y
    /// «1.2.0» son la misma; «1.20» es otra.
    private static func versionNormal(_ v: String) -> [Int]? {
        // Sin split/map/compactMap
        // (r169-07.7): tres pasadas y dos
        // arrays por versión, y numeroDeVersion
        // lo paga por comparación al ordenar
        // actualizaciones. Mismo veredicto que
        // Int(parte) por componente: signo
        // opcional, dígitos ASCII y desborde
        // de Int = nil.
        var numeros: [Int] = []
        var magnitud: UInt64 = 0
        var negativo = false
        var digitos = 0
        var primero = true
        func cierra() -> Bool {
            guard digitos > 0 else { return false }
            numeros.append(
                negativo
                    ? (magnitud == 9_223_372_036_854_775_808
                        ? Int.min : -Int(magnitud))
                    : Int(magnitud))
            magnitud = 0
            negativo = false
            digitos = 0
            primero = true
            return true
        }
        for byte in v.utf8 {
            if byte == 46 {
                guard cierra() else { return nil }
                continue
            }
            if primero, byte == 43 || byte == 45 {
                negativo = byte == 45
                primero = false
                continue
            }
            primero = false
            guard byte >= 48, byte <= 57 else {
                return nil
            }
            digitos += 1
            let limite: UInt64 = negativo
                ? 9_223_372_036_854_775_808
                : 9_223_372_036_854_775_807
            let digito = UInt64(byte - 48)
            guard magnitud <= (limite - digito) / 10
            else { return nil }
            magnitud = magnitud * 10 + digito
        }
        guard cierra() else { return nil }
        while numeros.count > 1, numeros.last == 0 {
            numeros.removeLast()
        }
        return numeros
    }

    /// ¿La versión detectada es una con perfil? Vale la de
    /// pantalla, la numérica de Switch y la punteada
    /// equivalente: el nombre del volcado trae «1.2» y
    /// el display del perfil «1.2.0» y salía «versión
    /// no probada» con perfil (r71).
    func versionConPerfil(_ version: String) -> Bool {
        if versiones.contains(version)
            || versionesNumero.contains(version) {
            return true
        }
        guard let buscada = Self.versionNormal(version)
        else { return false }
        // Por índices (r199-07.7): contains
        // copiaba cada display (hasta 64)
        // por llamada para normalizarlo.
        for indiceVersion in versiones.indices
        where Self.versionNormal(
                versiones[indiceVersion]) == buscada {
            return true
        }
        return false
    }

    /// Número de build de una versión detectada, para
    /// ordenar actualizaciones: el del perfil si la
    /// nombra (display, equivalente o número). Comparar
    /// partes punteadas ponía [v65536] por encima de
    /// [v2.0.0] (327680 en el perfil) y se construía
    /// la actualización vieja (r71).
    func numeroDeVersion(_ version: String?) -> Int? {
        guard let version else { return nil }
        if versionesNumero.contains(version) {
            return Int(version)
        }
        let buscada = Self.versionNormal(version)
        // Por índices (r199-07.7), como
        // versionConPerfil: enumerated
        // copiaba cada display por llamada.
        for i in versiones.indices
        where i < versionesNumero.count
            && (versiones[i] == version
                || (buscada != nil
                    && Self.versionNormal(
                        versiones[i]) == buscada)) {
            return Int(versionesNumero[i])
        }
        return nil
    }

    /// ScreenMode.fixed: portátil sin elección.
    var modoConsolaFijo: Bool { modoConsolaPerfil == "fijo" }
    /// El modo del perfil sin línea (op_mode).
    var modoConsolaDelPerfil: AjustesJuego.ModoConsola {
        modoConsolaPerfil == "fijo"
            || modoConsolaPerfil == "portatil-perfil"
            ? .portatil : .sobremesa
    }
    /// ScreenMode.own/ownMode: defecto sin elección
    /// ni global (poca RAM = 12 GiB o menos).
    var modoConsolaDefecto: AjustesJuego.ModoConsola {
        switch modoConsolaPerfil {
        case "fijo", "portatil-perfil", "portatil-defecto":
            return .portatil
        case "poca-ram":
            return ProcessInfo.processInfo.physicalMemory
                <= 12 << 30 ? .portatil : .sobremesa
        default:
            return .sobremesa
        }
    }
    func modoConsolaEfectivo(
        eleccion: AjustesJuego.ModoConsola?,
        global: AjustesJuego.ModoConsola?
    ) -> AjustesJuego.ModoConsola {
        modoConsolaFijo ? .portatil
            : eleccion ?? global ?? modoConsolaDefecto
    }

    // MARK: Búsqueda del catálogo (GameSearch del original)
    //
    // «pokemon» encuentra Pokémon, las palabras valen en
    // cualquier orden, las iniciales (SMO, BotW, FF7) y
    // el aka (FE3H) encuentran su juego, y un title ID
    // —el suyo, el de su actualización (…800) o el de un
    // DLC (…+0x1000)— encuentra solo ese. Antes era una
    // subcadena tal cual: sin acento o con las palabras
    // al revés no salía nada (r29). El rango ordena como
    // el original; dentro de cada rango manda el orden
    // del catálogo. Los «parecidos» por errata, el
    // porqué y el title ID desconocido van abajo (r30).

    /// GameSearch.fold: minúsculas, sin acentos ni
    /// apóstrofos, & como «and», el resto a espacios.
    // Plegado del catálogo cacheado (r147-07.4):
    // rango/motivo/parecidos repliegan consulta,
    // nombre, aka y cortos de los 282 juegos en
    // cada tecla (la consulta sola, 282 veces),
    // con descomposición, lowercased y cuatro
    // replacingOccurrences por llamada, y los
    // cortos con sus regex por parte. Entradas
    // acotadas (consulta/nombre ≤256 bytes, aka
    // ≤64) y caché acotada con cerrojo: el
    // texto plano es función pura de la entrada.
    private static let cerrojoCacheBusqueda = NSLock()

    /// r243 (01-1): aviso de presión de memoria de iOS: las
    /// cachés de búsqueda (hasta 8192+1024+128 entradas de
    /// texto) son funciones puras y se sueltan enteras; se
    /// rehacen al buscar. Sin esto el aviso solo soltaba el
    /// asignador C y estas quedaban residentes.
    static func soltarCachesBusqueda() {
        cerrojoCacheBusqueda.lock()
        cachePlanoBusqueda.removeAll()
        cacheCortosBusqueda.removeAll()
        cacheConsultaCatalogo.removeAll()
        cerrojoCacheBusqueda.unlock()
    }
    nonisolated(unsafe) private static var
        cachePlanoBusqueda: [String: String] = [:]
    nonisolated(unsafe) private static var
        cacheCortosBusqueda: [String: [String]] = [:]
    // Sin base una vez (r194-07.3): el
    // conjunto se pedía por escalar de cada
    // plegado sin caché (consulta por tecla,
    // nombres del catálogo la primera vez).
    private static let sinBase =
        CharacterSet.nonBaseCharacters

    static func textoBusquedaPlano(_ texto: String) -> String {
        // Cacheable una vez por prefijo
        // (r176-07.10): utf8.count recorría
        // el texto entero dos veces para
        // mirar si cabía en la caché.
        let cacheable =
            texto.utf8.prefix(257).count <= 256
        if cacheable {
            cerrojoCacheBusqueda.lock()
            let cacheado = cachePlanoBusqueda[texto]
            cerrojoCacheBusqueda.unlock()
            if let cacheado { return cacheado }
        }
        // \p{M} de Java es Mn+Mc+Me; nonBaseCharacters
        // deja las Mc (p. ej. U+093E) y partían la
        // palabra aquí donde allí se quitan (r58).
        // Directo a la vista (r167-07.3): el
        // filter materializaba el array de
        // escalares antes de copiarlo a la
        // vista, en cada plegado sin caché
        // (consulta por tecla, nombres del
        // catálogo la primera vez).
        var vista = String.UnicodeScalarView()
        for escalar in texto
            .decomposedStringWithCanonicalMapping
            .unicodeScalars
        where !Self.sinBase.contains(escalar)
            && escalar.properties.generalCategory
                != .spacingMark {
            vista.append(escalar)
        }
        let plano = String(vista).lowercased()
        // Apóstrofos y & en la pasada de
        // palabras (r195-07.1): se escaneaba
        // el plano para marcarlos, hasta
        // cuatro replacingOccurrences lo
        // copiaban y la pasada final lo
        // reescaneaba, por plegado sin caché
        // (consulta por tecla, nombres y aka
        // del catálogo la primera vez).
        // Quitar '/\u{2019}/` no parte la
        // palabra y & es la palabra «and»
        // separada, como el « and » de la
        // sustitución de Java; el resto no
        // [a-zA-Z0-9] separa, por escalar
        // como el [^a-z0-9]+ de Java: el
        // grafema «a\u{200D}» es un solo
        // Character no ASCII y el split por
        // grafemas se comía la a
        // («a\u{200D}b» -> «b», allí «a b»)
        // (r71). Mismo resultado.
        var resultado = ""
        var enPalabra = false
        for escalar in plano.unicodeScalars {
            let v = escalar.value
            if (97...122).contains(v)
                || (65...90).contains(v)
                || (48...57).contains(v) {
                if !enPalabra, !resultado.isEmpty {
                    resultado.append(" ")
                }
                resultado.unicodeScalars.append(escalar)
                enPalabra = true
            } else if v == 0x27 || v == 0x2019
                        || v == 0x60 {
                continue
            } else if v == 0x26 {
                if !resultado.isEmpty {
                    resultado.append(" ")
                }
                resultado.append("and")
                enPalabra = false
            } else {
                enPalabra = false
            }
        }
        if cacheable {
            cerrojoCacheBusqueda.lock()
            if cachePlanoBusqueda.count < 8192 {
                cachePlanoBusqueda[texto] = resultado
            }
            cerrojoCacheBusqueda.unlock()
        }
        return resultado
    }

    /// Iniciales de un nombre y de sus partes tras «:» o
    /// « - » (GameSearch.shortNames), en plano y sin
    /// espacios: MK8D, TLoZBotW y BotW, FFVII y FF7.
    private var nombresCortosPlanos: [String] {
        // Cacheado por nombre (r147-07.4): las
        // regex de partes/iniciales/romano se
        // pagaban por juego y tecla.
        Self.cerrojoCacheBusqueda.lock()
        let cacheado =
            Self.cacheCortosBusqueda[nombreParaCatalogo]
        Self.cerrojoCacheBusqueda.unlock()
        if let cacheado { return cacheado }
        func romano(_ palabra: String) -> Int {
            // Prefiltro (r168-07.9): la regex se
            // compilaba por palabra aunque no
            // pudiera ser romano (más de 8 o con
            // otra letra que X/V/I, el patrón no
            // casa); con eso manda la de siempre.
            // Por bytes (r196-07.4): count y
            // allSatisfy por grafemas; pasa
            // igual solo si todo es X/V/I
            // ASCII y no pasa de ocho, y
            // entonces grafema y byte son
            // lo mismo para el resto.
            guard !palabra.isEmpty,
                  palabra.utf8.count <= 8,
                  palabra.utf8.allSatisfy({
                      $0 == 88 || $0 == 86 || $0 == 73
                  }) else { return 0 }
            guard Self.regexRomano.firstMatch(
                in: palabra,
                range: NSRange(palabra.startIndex...,
                               in: palabra)) != nil
            else { return 0 }
            var valor = 0, ultimo = 0
            for c in palabra.utf8.reversed() {
                let v = c == 88 ? 10 : c == 86 ? 5 : 1
                valor += v < ultimo ? -v : v
                ultimo = max(ultimo, v)
            }
            return valor
        }
        func iniciales(_ parte: String) -> [String] {
            var letras = "", numeros = "", hayRomano = false
            // Mixto sin copiar si es ASCII
            // (r196-07.3): uppercased()
            // copiaba la parte entera por
            // nombre corto; en ASCII difiere
            // solo si hay minúscula. Con no
            // ASCII manda el de siempre
            // (ligaduras y demás).
            var mixto = false
            var parteASCII = true
            for byte in parte.utf8 {
                if byte >= 128 { parteASCII = false; break }
                if byte >= 97, byte <= 122 { mixto = true }
            }
            if !parteASCII {
                mixto = parte != parte.uppercased()
            }
            // El split de Java es por escalar no L/N: una
            // marca parte la palabra («E\u{301}clair» da
            // E+clair); el grafema de Swift la fundía en
            // una y el nombre corto salía otro (r58).
            // Sustitución solo si está
            // (r168-07.9): tres copias por parte
            // aunque no llevara apóstrofo ni
            // marca combinada, que es lo normal.
            // Marcas en una pasada
            // (r192-07.4): dos contains y el
            // de marcas reescaneaban la parte
            // cada uno. Quitar apóstrofos no
            // crea ni borra el curvo ni las
            // marcas, así que las marcas de
            // la parte valen tras quitarlos.
            var hayApostrofo = false
            var hayApostrofoCurvo = false
            var hayMarca = false
            for escalar in parte.unicodeScalars {
                if escalar.value == 0x27 {
                    hayApostrofo = true
                } else if escalar.value == 0x2019 {
                    hayApostrofoCurvo = true
                } else {
                    switch escalar.properties
                        .generalCategory {
                    case .nonspacingMark,
                         .spacingMark,
                         .enclosingMark:
                        hayMarca = true
                    default: break
                    }
                }
            }
            var sinApostrofos = parte
            if hayApostrofo {
                sinApostrofos = sinApostrofos
                    .replacingOccurrences(of: "'", with: "")
            }
            if hayApostrofoCurvo {
                sinApostrofos = sinApostrofos
                    .replacingOccurrences(
                        of: "\u{2019}", with: "")
            }
            if hayMarca {
                sinApostrofos = Self.regexMarcas
                    .stringByReplacingMatches(
                        in: sinApostrofos,
                        range: NSRange(
                            sinApostrofos.startIndex...,
                            in: sinApostrofos),
                        withTemplate: " ")
            }
            // Sin array ni map (r202-07.3):
            // se materializaban todas las
            // palabras de la parte para
            // juzgarlas una a una; cada
            // trozo sale en su sitio.
            for trozo in sinApostrofos
                // Por escalar, no por grafema: «a\u{200D}b»
                // son dos palabras allí y una aquí, y la
                // inicial salía otra (r71, gemelo de fold).
                .unicodeScalars.split(whereSeparator: {
                    let c = Character($0)
                    return !(c.isLetter || c.isNumber)
                }) {
                let palabra =
                    String(String.UnicodeScalarView(trozo))
                // Dígito y caja por bytes
                // (r196-07.3): contains y
                // uppercased() por grafema/
                // copia en cada palabra; un
                // dígito ASCII es byte 0-9 y
                // en ASCII ya en mayúsculas
                // es sin minúscula. Con no
                // ASCII manda uppercased().
                var conNumero = false
                var palabraASCII = true
                var hayMinuscula = false
                for byte in palabra.utf8 {
                    if byte >= 48, byte <= 57 {
                        conNumero = true
                    } else if byte >= 97, byte <= 122 {
                        hayMinuscula = true
                    } else if byte >= 128 {
                        palabraASCII = false
                    }
                }
                // w.length() de Java (UTF-16): dos letras
                // astrales son 2 grafemas y 4 unidades;
                // como abreviatura entraban enteras aquí
                // y allí solo su inicial (r69).
                let abreviatura = mixto
                    && (2...3).contains(palabra.utf16.count)
                    && (palabraASCII
                        ? !hayMinuscula
                        : palabra == palabra.uppercased())
                    && romano(palabra) == 0
                if conNumero || abreviatura {
                    letras += palabra
                    numeros += palabra
                    continue
                }
                // Más de un grafema sin
                // contarlos todos (r196-07.3).
                let r = !palabra.dropFirst().isEmpty
                    || palabra == "I" || palabra == "V"
                    ? romano(palabra) : 0
                if r > 0 {
                    letras += palabra
                    numeros += String(r)
                    hayRomano = true
                    continue
                }
                if let primera = palabra.first {
                    letras.append(primera)
                    numeros.append(primera)
                }
            }
            return hayRomano ? [letras, numeros] : [letras]
        }
        var cortos: [String] = []
        // Partes como GameSearch: «:», «–» y «—» con o
        // sin espacios, y « - » con espacios; antes
        // «Juego–Subtítulo» no partía y su nombre corto
        // no salía (r30). El nombre es el del catálogo
        // (jugador), como en About del original.
        // \s ASCII, como el split de Java: con NBSP
        // alrededor del guión aquí partía en dos partes
        // y allí es una, con otro nombre corto (r58).
        // El blanco ASCII va en el patrón
        // estático regexPartesNombre.
        // El split de Java conserva los vacíos
        // iniciales e interiores y tira los de cola:
        // «: Breath of the Wild» son dos partes allí
        // (y sale BotW) y con split(separator:) una
        // aquí, sin su nombre corto (r69).
        // Sin separador no hay partes
        // (r168-07.9): la regex y components
        // copiaban el nombre entero aunque no
        // llevara «:», «–», «—» ni «-».
        var partes: [String]
        if nombreParaCatalogo.unicodeScalars.contains(where: {
            $0 == ":" || $0 == "\u{2013}"
                || $0 == "\u{2014}" || $0 == "-"
        }) {
            partes = Self.regexPartesNombre
                .stringByReplacingMatches(
                    in: nombreParaCatalogo,
                    range: NSRange(
                        nombreParaCatalogo.startIndex...,
                        in: nombreParaCatalogo),
                    withTemplate: ":")
                .components(separatedBy: ":")
        } else {
            partes = [nombreParaCatalogo]
        }
        while partes.last?.isEmpty == true {
            partes.removeLast()
        }
        // Sin suma de arrays (r202-07.4):
        // [nombre] + partes copiaba el
        // nombre y cada parte por juego
        // para sacar sus cortos; el
        // nombre y las partes se juzgan
        // en su sitio, en el mismo orden.
        func juzgarParte(_ parte: String) {
            // s.length() de Java: una sola letra astral
            // es corto de 2 allí y de 1 grafema aquí.
            for corto in iniciales(parte)
            where corto.utf16.count >= 2 {
                let planoCrudo = Self.textoBusquedaPlano(corto)
                let plano = planoCrudo.utf8.contains(32)
                    ? planoCrudo.replacingOccurrences(
                        of: " ", with: "")
                    : planoCrudo
                if !plano.isEmpty, !cortos.contains(plano) {
                    cortos.append(plano)
                }
            }
        }
        juzgarParte(nombreParaCatalogo)
        if partes.count > 1 {
            for indice in partes.indices {
                juzgarParte(partes[indice])
            }
        }
        Self.cerrojoCacheBusqueda.lock()
        if Self.cacheCortosBusqueda.count < 1024 {
            Self.cacheCortosBusqueda[
                nombreParaCatalogo] = cortos
        }
        Self.cerrojoCacheBusqueda.unlock()
        return cortos
    }

    /// Lo que la consulta dice una sola vez
    /// (r150-07.1): rango, motivo, title ID
    /// desconocido y parecidos recalculaban por
    /// juego y tecla el recorte/minúsculas, el
    /// compacta y hasta dos regex (title ID y
    /// prefijo) sobre la misma consulta de 256
    /// bytes —282 juegos, y el motivo volvía a
    /// llamar a rango para cada fila enseñada—.
    /// Función pura de la consulta; caché
    /// acotada con cerrojo, como el plegado.
    private struct ConsultaCatalogo {
        var q: String
        var compacta: String
        var compactaLarga: Bool
        var hayID: Bool
        var buscado: UInt64?
        var numeroVersion: Int?
        var prefijoID: Bool
        var palabras: [String]
        var palabrasUnicas: [String]
        // Patrones KMP de palabras/compacta
        // (r199-07.1): contienePlano montaba
        // patrón y fallo por palabra, juego
        // (282) y tecla; son de la consulta
        // cacheada y se montan una vez.
        var patronesPalabras:
            [(patron: [UInt8], fallo: [Int])]
        var patronCompacta:
            (patron: [UInt8], fallo: [Int])
    }
    nonisolated(unsafe) private static var
        cacheConsultaCatalogo:
            [String: ConsultaCatalogo] = [:]
    // Regex compiladas una vez (r188-07.3):
    // range(of:options:.regularExpression)
    // compilaba los tres patrones por
    // consulta nueva, es decir por tecla
    // del buscador del catálogo. Mismos
    // patrones ICU y mismos rangos.
    private static let regexIDConsulta =
        try! NSRegularExpression(
            pattern:
                "(?<![0-9a-f])01[0-9a-f]{14}(?![0-9a-f])")
    private static let regexVersionConsulta =
        try! NSRegularExpression(
            pattern:
                "(?<![a-z0-9])v([0-9]{1,10})(?![0-9])")
    private static let regexPrefijoConsulta =
        try! NSRegularExpression(
            pattern: "^01[0-9a-f]{4,13}$")
    // Las demás regex del catálogo, una
    // vez (r189-07.3): nuevoEn compilaba
    // la suya por entrada al decodificar
    // (282) y romano/marcas/partes las
    // suyas por palabra y parte al montar
    // los nombres cortos de cada juego en
    // la primera tecla. Mismos patrones
    // ICU y mismos veredictos/textos.
    private static let regexNuevoEn =
        try! NSRegularExpression(
            pattern: "^[0-9]+(\\.[0-9]+){1,3}\\z")
    private static let regexRomano =
        try! NSRegularExpression(
            pattern: "^(X{0,3})(IX|IV|V?I{0,3})$")
    private static let regexMarcas =
        try! NSRegularExpression(pattern: "\\p{M}+")
    private static let regexPartesNombre =
        try! NSRegularExpression(
            pattern: "[ \\t\\n\\x0B\\f\\r]*"
                + "[:\u{2013}\u{2014}]"
                + "[ \\t\\n\\x0B\\f\\r]*|"
                + "[ \\t\\n\\x0B\\f\\r]+-"
                + "[ \\t\\n\\x0B\\f\\r]+")

    /// ¿La consulta queda vacía en plano?
    /// (r192-07.5): encontrados plegaba la
    /// consulta por su cuenta y rango la
    /// volvía a plegar dentro de la
    /// consulta cacheada, por tecla. Mismo
    /// vacío: es el q de esa caché.
    static func consultaPlanaVacia(
        _ consulta: String) -> Bool {
        consultaCatalogo(consulta).q.isEmpty
    }

    private static func consultaCatalogo(
        _ consulta: String) -> ConsultaCatalogo {
        // Cacheable una vez por prefijo
        // (r176-07.10), como el plegado.
        let cacheable =
            consulta.utf8.prefix(257).count <= 256
        if cacheable {
            cerrojoCacheBusqueda.lock()
            let cacheada =
                cacheConsultaCatalogo[consulta]
            cerrojoCacheBusqueda.unlock()
            if let cacheada { return cacheada }
        }
        let cruda = consulta.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        let q = textoBusquedaPlano(consulta)
        // Sin espacio no se copia
        // (r196-07.7): replacingOccurrences
        // copiaba la compacta de una sola
        // palabra, que es lo normal.
        let compacta = q.utf8.contains(32)
            ? q.replacingOccurrences(
                of: " ", with: "") : q
        var hayID = false
        var buscado: UInt64?
        var numeroVersion: Int?
        let rangoCruda = NSRange(
            cruda.startIndex..., in: cruda)
        if let hallado = Self.regexIDConsulta
            .firstMatch(in: cruda, range: rangoCruda),
           let rangoID = Range(hallado.range,
                               in: cruda) {
            hayID = true
            buscado = UInt64(cruda[rangoID], radix: 16)
            if let hallada = Self.regexVersionConsulta
                .firstMatch(in: cruda,
                            range: rangoCruda),
               let rangoV = Range(hallada.range,
                                  in: cruda) {
                numeroVersion =
                    Int(cruda[rangoV].dropFirst())
            }
        }
        let prefijoID = Self.regexPrefijoConsulta
            .firstMatch(
                in: compacta,
                range: NSRange(compacta.startIndex...,
                               in: compacta)) != nil
        // Únicas en la misma pasada
        // (r196-07.7): map y filter
        // recorrían las palabras dos
        // veces y filter copiaba el array.
        var palabras: [String] = []
        var palabrasUnicas: [String] = []
        var vistasPalabra: Set<String> = []
        // Por índices (r202-07.5): el for
        // copiaba cada trozo de la
        // consulta por tecla y el map de
        // patrones cada palabra única.
        let trozosConsulta = q.split(separator: " ")
        for indice in trozosConsulta.indices {
            let palabra = String(trozosConsulta[indice])
            palabras.append(palabra)
            if vistasPalabra.insert(palabra).inserted {
                palabrasUnicas.append(palabra)
            }
        }
        let resultado = ConsultaCatalogo(
            q: q, compacta: compacta,
            // Largo una vez (r196-07.8):
            // compacta.count por grafemas se
            // pagaba por juego y tecla.
            compactaLarga: compacta.count >= 3,
            hayID: hayID,
            buscado: buscado,
            numeroVersion: numeroVersion,
            prefijoID: prefijoID, palabras: palabras,
            palabrasUnicas: palabrasUnicas,
            patronesPalabras: {
                var patrones: [(patron: [UInt8],
                                fallo: [Int])] = []
                patrones.reserveCapacity(
                    palabrasUnicas.count)
                for indice in palabrasUnicas.indices {
                    patrones.append(Self.patronKMP(
                        palabrasUnicas[indice]))
                }
                return patrones
            }(),
            patronCompacta: Self.patronKMP(compacta))
        if cacheable {
            cerrojoCacheBusqueda.lock()
            if cacheConsultaCatalogo.count < 128 {
                cacheConsultaCatalogo[consulta] =
                    resultado
            }
            cerrojoCacheBusqueda.unlock()
        }
        return resultado
    }

    /// ¿`buscado` es un DLC de `propio` (el siguiente
    /// 0x1000 y un número)? Sin sumar a `propio`: un
    /// title ID guardado cerca de UInt64.max (estado
    /// editado/importado, el decode admite 16 hex
    /// cualesquiera) desbordaba la suma y cerraba la
    /// app al buscar por title ID (r31); en Java el
    /// long desborda en silencio y no casa.
    static func esDLC(buscado: UInt64, de propio: UInt64) -> Bool {
        (buscado & 0xFFF) != 0
            && (buscado & ~UInt64(0xFFF)) >= 0x1000
            && (buscado & ~UInt64(0xFFF)) - 0x1000 == propio
    }

    // Prefijo de title ID sin bajarlo
    // (r167-07.4): lowercased copiaba el
    // title ID de los 282 juegos por tecla
    // con prefijo buscado. El prefijo es
    // [0-9a-f] y ningún carácter no ASCII
    // baja a un dígito o a a-f, así que
    // comparar en ASCII sin caso da el
    // mismo veredicto que
    // lowercased().hasPrefix.
    private static func titleIDTienePrefijo(
        _ id: String, _ prefijo: String) -> Bool {
        var escalares = id.unicodeScalars.makeIterator()
        for buscado in prefijo.unicodeScalars {
            guard let escalar = escalares.next()
            else { return false }
            let bajo = (65...90).contains(escalar.value)
                ? escalar.value + 32 : escalar.value
            if bajo != buscado.value { return false }
        }
        return true
    }

    /// Cada palabra buscada empieza alguna
    /// del texto plano, sin partirlo
    /// (r184-07.10): split materializaba
    /// las palabras del nombre y de cada
    /// aka de los 282 juegos en cada
    /// tecla. Se miran los inicios de
    /// palabra en el sitio; mismo
    /// veredicto que contains hasPrefix
    /// sobre el split (los tramos vacíos
    /// no empiezan ninguna palabra no
    /// vacía, y sin palabras es cierto,
    /// como allSatisfy).
    private static func cadaPalabraEmpieza(
        _ palabras: [String],
        en plano: String) -> Bool {
        // Palabras del plano una vez
        // (r192-07.7): por cada palabra de
        // la consulta se reandaba el plano
        // entero buscando cortes de
        // espacio (282 juegos y hasta
        // decenas de palabras por tecla).
        // Los trozos son los inicios de
        // palabra de antes, sin copiarlos;
        // una palabra vacía casa con
        // cualquier trozo y sin trozos no
        // casa, como antes.
        // Una palabra sin partir
        // (r196-07.6): split asignaba el
        // array de trozos del nombre y de
        // cada aka por juego y tecla
        // también con una sola palabra,
        // que es lo normal. Se miran los
        // inicios de palabra en el sitio;
        // la vacía casa si hay algún
        // trozo, como con el split.
        if palabras.count == 1 {
            let palabra = palabras[0]
            var indice = plano.startIndex
            var enInicio = true
            while indice < plano.endIndex {
                if plano[indice] == " " {
                    enInicio = true
                } else {
                    if enInicio,
                       palabra.isEmpty
                        || plano[indice...]
                            .hasPrefix(palabra) {
                        return true
                    }
                    enInicio = false
                }
                indice = plano.index(after: indice)
            }
            return false
        }
        // Varias sin partir (r197-07.1):
        // el split asignaba el array de
        // trozos del nombre y de cada aka
        // por juego y tecla también con
        // varias palabras. Una pasada por
        // los inicios del plano (ASCII de
        // textoBusquedaPlano, como las
        // palabras de la consulta) juzga
        // las aún no casadas por bytes y
        // las marca en dos máscaras; la
        // vacía casa con el primer trozo
        // y una con espacio nunca, como
        // con el split. Más de 128 no
        // caben en las máscaras y manda
        // el split de siempre.
        if palabras.count > 128 {
            // Por índices (r202-07.6): el for
            // copiaba cada palabra (>128) y
            // contains cada trozo, por juego
            // y tecla. Mismo veredicto.
            let trozos = plano.split(separator: " ")
            for indice in palabras.indices {
                var casa = false
                for indiceTrozo in trozos.indices
                where trozos[indiceTrozo]
                        .hasPrefix(palabras[indice]) {
                    casa = true
                    break
                }
                if !casa { return false }
            }
            return true
        }
        var baja: UInt64 = 0
        var alta: UInt64 = 0
        var casadas = 0
        var indice = plano.utf8.startIndex
        var enInicio = true
        while indice < plano.utf8.endIndex {
            let byte = plano.utf8[indice]
            if byte == 32 {
                enInicio = true
            } else if enInicio {
                enInicio = false
                for i in palabras.indices {
                    let yaCasa = i < 64
                        ? baja & (UInt64(1)
                            << UInt64(i)) != 0
                        : alta & (UInt64(1)
                            << UInt64(i - 64)) != 0
                    if yaCasa { continue }
                    let palabra = palabras[i]
                    var casa = true
                    var j = indice
                    for buscado in palabra.utf8 {
                        if buscado == 32
                            || j >= plano.utf8.endIndex
                            || plano.utf8[j] != buscado {
                            casa = false
                            break
                        }
                        j = plano.utf8.index(after: j)
                    }
                    if casa {
                        if i < 64 {
                            baja |= UInt64(1)
                                << UInt64(i)
                        } else {
                            alta |= UInt64(1)
                                << UInt64(i - 64)
                        }
                        casadas += 1
                        if casadas == palabras.count {
                            return true
                        }
                    }
                }
            }
            indice = plano.utf8.index(after: indice)
        }
        return casadas == palabras.count
    }

    /// ¿El plano sin espacios es la
    /// compacta, o empieza por ella si
    /// es larga, sin copiar el compacto
    /// (r197-07.3): replacingOccurrences
    /// copiaba el aka plano de cada
    /// juego y tecla solo para esa
    /// igualdad/prefijo. Plano y
    /// compacta son ASCII de
    /// textoBusquedaPlano; se comparan
    /// los bytes que no son espacio.
    private static func compactoCoincide(
        _ plano: String, con compacta: String,
        larga: Bool) -> Bool {
        var buscados = compacta.utf8.makeIterator()
        var siguiente = buscados.next()
        for byte in plano.utf8 where byte != 32 {
            guard let esperado = siguiente
            else {
                // Sobran bytes: solo vale el
                // prefijo si la compacta es
                // larga, como cortoCoincide.
                return larga
            }
            if byte != esperado { return false }
            siguiente = buscados.next()
        }
        return siguiente == nil
    }

    /// ¿El plano sin espacios contiene
    /// la compacta, sin copiar el
    /// compacto (r197-07.4): el rango 4
    /// copiaba el nombre plano de cada
    /// juego y tecla con
    /// replacingOccurrences para un
    /// contains. KMP sobre los bytes
    /// que no son espacio, como el
    /// contains del compacto ASCII.
    // Patrón/fallo una vez por consulta
    // (r199-07.1), como arriba.
    private static func patronKMP(
        _ buscado: String)
        -> (patron: [UInt8], fallo: [Int]) {
        let patron = Array(buscado.utf8)
        var fallo = [Int](
            repeating: 0, count: patron.count)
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
        return (patron, fallo)
    }

    private static func contienePlano(
        _ plano: String,
        patron: [UInt8], fallo: [Int],
        saltandoEspacios: Bool) -> Bool {
        if patron.isEmpty { return true }
        var estado = 0
        for byte in plano.utf8
        where !saltandoEspacios || byte != 32 {
            while estado > 0,
                  byte != patron[estado] {
                estado = fallo[estado - 1]
            }
            if byte == patron[estado] {
                estado += 1
                if estado == patron.count {
                    return true
                }
            }
        }
        return false
    }

    /// Rango de esta entrada para la consulta (0 title
    /// ID, 1 el nombre empieza, 2 cada palabra empieza
    /// una del nombre, 3 nombre corto/aka, 4 el nombre
    /// lo contiene); nil si no la encuentra. Consulta
    /// vacía en plano: rango 4 para todas (sin buscar).
    func rangoBusquedaCatalogo(consulta: String) -> Int? {
        let datos = Self.consultaCatalogo(consulta)
        let q = datos.q
        if q.isEmpty { return 4 }
        let compacta = datos.compacta
        // Un title ID en la consulta (solo o en un nombre
        // de archivo): ese juego y nada más.
        if datos.hayID {
            guard let buscado = datos.buscado,
                  let propio = UInt64(titleID, radix: 16)
            else { return nil }
            return buscado == propio
                || buscado == (propio | 0x800)
                || Self.esDLC(buscado: buscado, de: propio)
                ? 0 : nil
        }
        // Palabras únicas (r149-07.2), ya en la
        // consulta cacheada (r150-07.1).
        let palabras = datos.palabrasUnicas
        if datos.prefijoID,
           Self.titleIDTienePrefijo(titleID, compacta) {
            return 0
        }
        let nombrePlano = Self.textoBusquedaPlano(
            nombreParaCatalogo)
        if nombrePlano.hasPrefix(q) { return 1 }
        if Self.cadaPalabraEmpieza(
            palabras, en: nombrePlano) {
            return 2
        }
        let compactaLarga = datos.compactaLarga
        func cortoCoincide(_ corto: String) -> Bool {
            corto == compacta
                || (compactaLarga
                    && corto.hasPrefix(compacta))
        }
        if nombresCortosPlanos.contains(where: cortoCoincide) {
            return 3
        }
        // Por índices (r196-07.8): el
        // for copiaba cada aka por juego
        // y tecla para plegarlo.
        for indiceAka in aka.indices {
            let plano = Self.textoBusquedaPlano(
                aka[indiceAka])
            // Sin espacio no se copia
            // (r167-07.4): replacingOccurrences
            // copiaba el aka plano de cada
            // juego por tecla aunque fuera una
            // sola palabra, que es lo normal.
            // Espacio por byte (r193-07.3):
            // contains(" ") buscaba por
            // grafemas en el aka, el nombre
            // plano, los cortos y los
            // parecidos, por juego y tecla;
            // el byte 32 solo es U+0020.
            // Compacto sin copiar
            // (r197-07.3, arriba).
            if Self.compactoCoincide(
                    plano, con: compacta,
                    larga: compactaLarga)
                || plano.hasPrefix(q)
                || Self.cadaPalabraEmpieza(
                    palabras, en: plano) {
                return 3
            }
        }
        // Contains por KMP de bytes
        // (r198-07.10): contains por
        // grafemas reescaneaba el nombre
        // plano por palabra, juego y
        // tecla; nombre y palabras son
        // plano ASCII, así que el KMP
        // de bytes dice lo mismo.
        var contienePalabras = true
        for indicePatron
            in datos.patronesPalabras.indices
        where !Self.contienePlano(
            nombrePlano,
            patron: datos.patronesPalabras[
                indicePatron].patron,
            fallo: datos.patronesPalabras[
                indicePatron].fallo,
            saltandoEspacios: false) {
            contienePalabras = false
            break
        }
        if contienePalabras
            || (compactaLarga
                && Self.contienePlano(
                    nombrePlano,
                    patron: datos.patronCompacta.patron,
                    fallo: datos.patronCompacta.fallo,
                    saltandoEspacios: true)) {
            return 4
        }
        return nil
    }

    /// Display de un build por su número, como
    /// GameCatalog.Entry.version: el del perfil, o
    /// v<número>>16> si no trae display y es múltiplo
    /// de 65536, o v<número>. nil si no lo construye.
    func versionPantalla(numero: Int) -> String? {
        // Por índices (r198-07.9): el zip
        // copiaba display y número de cada
        // par juzgado por fila y tecla.
        for indice in versiones.indices
        where indice < versionesNumero.count
            && Int(versionesNumero[indice]) == numero {
            let display = versiones[indice]
            if !display.isEmpty { return display }
            if numero == 0 { return "" }
            return numero % 65536 == 0
                ? "v\(numero / 65536)" : "v\(numero)"
        }
        return nil
    }

    /// Actualizaciones que construye, más antigua
    /// primero (GameCatalog.Entry.updates).
    var actualizacionesPantalla: [String] {
        // Primer display por número en una pasada
        // (r149-07.6): cada display vacío llamaba a
        // versionPantalla, que reescaneaba desde el
        // principio (O(n²) con n≤64, en detalle y
        // motivo). Manda el primer par de cada
        // número, como versionPantalla: si trae
        // display se usa ese, si no el calculado.
        // Pares parseados una vez
        // (r192-07.8): el zip y el Int(n)
        // se rehacían en la pasada de
        // vuelta. Mismos displays y orden.
        var pares: [(display: String, numero: Int)] = []
        pares.reserveCapacity(
            min(versiones.count,
                versionesNumero.count))
        var primero: [Int: String] = [:]
        for (display, n) in zip(versiones, versionesNumero) {
            guard let numero = Int(n) else { continue }
            pares.append((display, numero))
            guard primero[numero] == nil else { continue }
            primero[numero] = !display.isEmpty
                ? display
                : numero == 0 ? ""
                : numero % 65536 == 0
                    ? "v\(numero / 65536)" : "v\(numero)"
        }
        return pares.reversed()
            .compactMap { par in
                guard par.numero > 0
                else { return nil }
                return par.display.isEmpty
                    ? primero[par.numero]
                    : par.display
            }
    }

    /// ¿Construye también el juego base solo, sin
    /// actualización? (baseAlone del original).
    var construyeBaseSolo: Bool {
        versionesNumero.contains("0")
    }

    /// Por qué la búsqueda encontró este juego cuando
    /// su nombre no lo dice (AboutPage.why del
    /// original), en español; nil si fue por el nombre.
    // Rango ya calculado por quien
    // busca (r182-07.3): recalcularlo
    // aquí repetía split del nombre,
    // cortos y aka por fila pintada.
    // Solo con rango 3 se juzga el
    // aka para el texto; nil es «no
    // encontrado» (parecidos), que
    // nunca era rango 3. Mismo motivo.
    func motivoBusquedaCatalogo(
        consulta: String, rango: Int?) -> String? {
        let datos = Self.consultaCatalogo(consulta)
        let q = datos.q
        guard !q.isEmpty else { return nil }
        let compacta = datos.compacta
        if datos.hayID,
           let buscado = datos.buscado,
           let propio = UInt64(titleID, radix: 16) {
            let esDLC = Self.esDLC(buscado: buscado, de: propio)
            // Versión del archivo [v<número>], como
            // GameSearch: manda sobre el title ID salvo
            // que sea un DLC.
            if !esDLC,
               let numero = datos.numeroVersion {
                let pantalla = versionPantalla(numero: numero)
                if numero == 0 {
                    // Actualizaciones solo si
                    // hacen falta y una vez
                    // (r182-07.8).
                    if pantalla != nil {
                        return "Este archivo es el "
                            + "juego base. Esta app "
                            + "lo construye."
                    }
                    return actualizacionesPantalla
                        .isEmpty
                        ? "Este archivo es el juego base. "
                            + "Esta app lo construye."
                        : "Este archivo es el juego base."
                }
                if let pantalla, !pantalla.isEmpty {
                    return "Este archivo es la actualización "
                        + "\(pantalla). Esta app la construye."
                }
                let cuales = actualizacionesPantalla
                let texto = cuales.count <= 1
                    ? (cuales.first ?? "una con perfil")
                    : cuales.dropLast().joined(separator: ", ")
                        + " o " + (cuales.last ?? "")
                return "Este archivo es una actualización que "
                    + "esta app no construye. Vuelca la "
                    + "actualización \(texto)."
            }
            if buscado == propio {
                return "Encontrado por su title ID"
            }
            if buscado == (propio | 0x800) {
                return "Este title ID es su actualización"
            }
            if esDLC {
                return "Este title ID es un DLC suyo"
            }
            return nil
        }
        if datos.prefijoID,
           Self.titleIDTienePrefijo(titleID, compacta) {
            return "Encontrado por su title ID"
        }
        // Nombre corto o aka solo si el nombre no lo
        // encontraba ya (rangos 1, 2 y 4 del original
        // son «por el nombre», sin porqué).
        guard rango == 3
        else { return nil }
        let compactaLarga = datos.compactaLarga
        // Palabras una vez, no por aka
        // (r148-07.3, gemelo del rango). Únicas,
        // como el rango (r149-07.2), ya en la
        // consulta cacheada (r150-07.1).
        let palabras = datos.palabrasUnicas
        // Por índices (r196-07.8): el
        // for copiaba cada aka por juego
        // y tecla para plegarlo.
        for indiceAka in aka.indices {
            let plano = Self.textoBusquedaPlano(
                aka[indiceAka])
            // Sin espacio no se copia
            // (r167-07.4): replacingOccurrences
            // copiaba el aka plano de cada
            // juego por tecla aunque fuera una
            // sola palabra, que es lo normal.
            // Espacio por byte (r193-07.3):
            // contains(" ") buscaba por
            // grafemas en el aka, el nombre
            // plano, los cortos y los
            // parecidos, por juego y tecla;
            // el byte 32 solo es U+0020.
            // Sin split ni compacto copiado
            // por aka (r197-07.2/07.3): el
            // motivo partía el aka plano y
            // copiaba su compacto por fila
            // pintada, como el rango antes
            // de r184/r197. Mismo motivo.
            if Self.compactoCoincide(
                    plano, con: compacta,
                    larga: compactaLarga)
                || plano.hasPrefix(q)
                || Self.cadaPalabraEmpieza(
                    palabras, en: plano) {
                return "También conocido como \(aka[indiceAka])"
            }
        }
        return "Encontrado por su nombre corto"
    }

    /// ¿La consulta trae un title ID que ningún juego
    /// del catálogo tiene? (idUnknown del original: el
    /// mensaje vacío no es el de «no se llama así»).
    static func consultaEsTitleIDDesconocido(
        _ consulta: String,
        en catalogo: [JuegoCatalogo]) -> Bool {
        let datos = consultaCatalogo(consulta)
        guard datos.hayID,
              let buscado = datos.buscado
        else { return false }
        // Por índices (r198-07.3): el
        // contains copiaba cada
        // JuegoCatalogo del catálogo por
        // tecla con title ID para leer
        // solo su titleID.
        for indice in catalogo.indices {
            guard let propio = UInt64(
                    catalogo[indice].titleID, radix: 16)
            else { continue }
            if buscado == propio
                || buscado == (propio | 0x800)
                || esDLC(buscado: buscado, de: propio) {
                return false
            }
        }
        return true
    }

    /// «Parecidos» por errata (GameSearch.close): solo
    /// cuando nada coincide; distancia con vecinos
    /// cambiados como una edición, hasta 5.
    static func parecidosCatalogo(
        _ catalogo: [JuegoCatalogo],
        consulta: String) -> [JuegoCatalogo] {
        let palabras =
            consultaCatalogo(consulta).palabras
        guard !palabras.isEmpty else { return [] }
        func distancia(_ a: String, _ b: String) -> Int {
            // Igualdad y longitud antes de montar
            // los arrays (r149-07.1): el plano es
            // ASCII y count no asigna.
            if a == b { return 0 }
            // Por bytes (r197-07.5): count
            // por grafemas y Array de
            // Character por par palabra ×
            // candidata × juego y tecla sin
            // resultados; palabra y
            // candidata son plano ASCII, así
            // que byte y grafema coinciden.
            if abs(a.utf8.count - b.utf8.count) > 2 {
                return 3
            }
            let x = Array(a.utf8), y = Array(b.utf8)
            // Lo permitido es como mucho 2: con más de 2
            // de diferencia de longitud la distancia ya
            // pasa, y montar la matriz entera (consulta
            // de 256 contra nombres de 256, por juego y
            // candidata, en cada tecla) colgaba la
            // búsqueda. 3 vale como «más de lo permitido»
            // y no cambia vale/puntos: solo se suman
            // distancias <= 2, que se calculan exactas.
            if abs(x.count - y.count) > 2 { return 3 }
            // Banda |i-j| ≤ 2 con tope 3
            // (r147-07.5): solo se suman distancias
            // ≤2 y un camino de ≤2 ediciones nunca
            // sale de la banda (cada inserción/
            // borrado mueve i-j en 1 y cuesta 1; la
            // transposición no lo mueve), así que
            // fuera de la banda el valor real ya es
            // ≥3 y el 3 de «más de lo permitido»
            // dice lo mismo. La matriz entera era
            // 256×256 celdas por juego y candidata
            // de longitud parecida en cada tecla
            // sin resultados.
            // Banda plana (r197-07.5): el
            // array de filas asignaba un
            // [Int] por i además del
            // exterior, por par juzgado.
            var d = [Int](
                repeating: 3,
                count: (x.count + 1) * 5)
            func valor(_ i: Int, _ j: Int) -> Int {
                if i < 0 || j < 0 || abs(i - j) > 2 {
                    return 3
                }
                return d[i * 5 + j - i + 2]
            }
            for i in 0...x.count {
                let desde = max(0, i - 2)
                let hasta = min(y.count, i + 2)
                if desde > hasta { continue }
                for j in desde...hasta {
                    if i == 0 {
                        d[i * 5 + j - i + 2] = min(j, 3)
                    } else if j == 0 {
                        d[i * 5 + j - i + 2] = min(i, 3)
                    } else {
                        let coste =
                            x[i - 1] == y[j - 1] ? 0 : 1
                        var mejor = min(
                            valor(i - 1, j) + 1,
                            valor(i, j - 1) + 1,
                            valor(i - 1, j - 1) + coste)
                        if i > 1, j > 1,
                           x[i - 1] == y[j - 2],
                           x[i - 2] == y[j - 1] {
                            mejor = min(
                                mejor,
                                valor(i - 2, j - 2) + 1)
                        }
                        d[i * 5 + j - i + 2] = min(mejor, 3)
                    }
                }
            }
            return valor(x.count, y.count)
        }
        // Palabras únicas con su multiplicidad y
        // distancia memoizada por par (r149-07.1):
        // «a a a…» sin resultados calculaba la
        // distancia por palabra repetida ×
        // candidata × juego en cada tecla (~128 ×
        // ~20 × 282 llamadas con matriz). Puntos,
        // vale y errata salen igual: el mejor de
        // una palabra repetida es el mismo y suma
        // tantas veces como aparece.
        var unicas: [(palabra: String, veces: Int)] = []
        var indiceUnica: [String: Int] = [:]
        // Por índices (r202-07.7): el for
        // copiaba cada palabra de la
        // consulta para contar sus veces.
        for indice in palabras.indices {
            if let i = indiceUnica[palabras[indice]] {
                unicas[i].veces += 1
            } else {
                indiceUnica[palabras[indice]] =
                    unicas.count
                unicas.append((palabras[indice], 1))
            }
        }
        // Memo anidado (r187-07.10): la clave
        // [a, b] asignaba un array y hasheaba
        // las dos palabras en cada llamada
        // (palabra × candidata × juego por
        // tecla). Mismo valor memoizado.
        var memoDistancia: [String: [String: Int]] = [:]
        func distanciaMemo(_ a: String,
                           _ b: String) -> Int {
            if let guardada = memoDistancia[a]?[b] {
                return guardada
            }
            let valor = distancia(a, b)
            memoDistancia[a, default: [:]][b] = valor
            return valor
        }
        // Sin materializar contra ni
        // copiar el juego (r191-07.2 y
        // 07.3): por juego y tecla se
        // montaba el array de candidatas
        // (split+map del nombre, dos
        // copias al anexar cortos y aka,
        // y replacingOccurrences del aka
        // aunque no llevara espacio),
        // cada puntuado copiaba el
        // JuegoCatalogo entero y se
        // ordenaban todos para quedarse
        // con 5. Se juzgan las tres
        // fuentes en su sitio, en el
        // mismo orden y parando en 0, y
        // solo entran los 5 mejores por
        // (puntos, índice), como el
        // sorted+prefix de antes. El
        // largo de la palabra se cuenta
        // una vez, no por candidata.
        var mejores: [(puntos: Int, indice: Int)] = []
        // Por índices (r197-07.6):
        // enumerated copiaba cada
        // JuegoCatalogo por tecla sin
        // resultados y los for de cortos
        // y aka copiaban cada cadena;
        // candidata por bytes, como la
        // distancia (plano ASCII).
        for indice in catalogo.indices {
            var puntos = 0, vale = true, errata = false
            // Fuentes una vez por juego
            // (r198-07.1/07.2): el plano del
            // nombre se partía con split y
            // cada aka se replegaba y se
            // filtraba sin espacios por
            // palabra de la consulta, juego
            // y tecla sin resultados. Los
            // trozos del nombre salen una
            // vez y cortos/aka solo si la
            // primera palabra que los
            // necesita llega, como antes.
            var trozosNombre: [String]? = nil
            var cortosJuego: [String]? = nil
            var akasJuego: [String]? = nil
            // Por índices (r202-07.7): el for
            // copiaba cada tupla palabra/veces
            // por juego y tecla sin resultados.
            for indiceUnica in unicas.indices {
                let palabra = unicas[indiceUnica].palabra
                let veces = unicas[indiceUnica].veces
                let largoPalabra = palabra.utf8.count
                var mejor = Int.max
                func juzgar(_ candidata: String) {
                    if mejor == 0 { return }
                    mejor = min(mejor, distanciaMemo(
                        palabra, candidata))
                    if candidata.utf8.count
                        > largoPalabra {
                        mejor = min(mejor, distanciaMemo(
                            palabra,
                            String(decoding: candidata
                                .utf8.prefix(
                                    largoPalabra),
                                   as: UTF8.self)))
                    }
                }
                if trozosNombre == nil {
                    trozosNombre = textoBusquedaPlano(
                        catalogo[indice]
                            .nombreParaCatalogo)
                        .split(separator: " ")
                        .map(String.init)
                }
                // Por índices (r202-07.8): el for
                // copiaba cada trozo del nombre
                // por palabra, juego y tecla.
                if let trozos = trozosNombre {
                    for indiceTrozo in trozos.indices {
                        juzgar(trozos[indiceTrozo])
                        if mejor == 0 { break }
                    }
                }
                if mejor != 0 {
                    if cortosJuego == nil {
                        cortosJuego = catalogo[indice]
                            .nombresCortosPlanos
                    }
                    let cortos = cortosJuego ?? []
                    for i in cortos.indices {
                        juzgar(cortos[i])
                        if mejor == 0 { break }
                    }
                }
                if mejor != 0 {
                    if akasJuego == nil {
                        var akas: [String] = []
                        for i in catalogo[indice]
                            .aka.indices {
                            let plano =
                                textoBusquedaPlano(
                                    catalogo[indice].aka[i])
                            akas.append(
                                plano.utf8.contains(32)
                                ? String(decoding: plano
                                    .utf8.filter {
                                        $0 != 32
                                    }, as: UTF8.self)
                                : plano)
                        }
                        akasJuego = akas
                    }
                    let akas = akasJuego ?? []
                    for i in akas.indices {
                        juzgar(akas[i])
                        if mejor == 0 { break }
                    }
                }
                let permitido = largoPalabra < 3 ? 0
                    : largoPalabra <= 4 ? 1 : 2
                if mejor > permitido { vale = false; break }
                if mejor > 0 { errata = true }
                puntos += mejor * veces
            }
            if vale && errata {
                let sitio = mejores.firstIndex {
                    (puntos, indice)
                        < ($0.puntos, $0.indice)
                } ?? mejores.count
                if sitio < 5 {
                    mejores.insert(
                        (puntos, indice), at: sitio)
                    if mejores.count > 5 {
                        mejores.removeLast()
                    }
                }
            }
        }
        return mejores.map { catalogo[$0.indice] }
    }
}

/// Estado de un juego en la biblioteca del iPhone, como el original:
/// listo (marca verde), falta construir, versión no probada o construyendo.
enum EstadoJuego: String, Codable, CaseIterable {
    case sinImportar = "Sin importar"
    case importado = "Importado"
    case versionNoProbada = "Versión no probada"
    case construyendo = "Construyendo"
    case listo = "Listo para jugar"
    case error = "Error"
}

/// Tipo de archivo encontrado en la carpeta de juegos.
enum TipoArchivoJuego: String, Codable, CaseIterable {
    case base = "Base"
    case actualizacion = "Actualización"
    case dlc = "DLC"
    case construido = "Construido"
    case carpeta = "Carpeta"
    /// Un tipo guardado que esta versión no conoce: se lista
    /// como tal y no se finge que es la base al construir.
    case desconocido = "Desconocido"
}

/// Un archivo (o carpeta) real encontrado al escanear la carpeta de juegos.
/// Solo se guarda la ruta relativa a esa carpeta: nada sale del dispositivo.
struct ArchivoJuego: Codable, Equatable, Identifiable {
    var nombre: String
    var rutaRelativa: String
    var formato: String            // NSP, XCI, NSZ, XCZ, NUP o carpeta
    var tipo: TipoArchivoJuego
    var versionDetectada: String?  // del nombre, p. ej. [v1.2.0]
    var id: String { rutaRelativa }

    init(nombre: String, rutaRelativa: String, formato: String,
         tipo: TipoArchivoJuego, versionDetectada: String?) {
        self.nombre = nombre
        self.rutaRelativa = rutaRelativa
        self.formato = formato
        self.tipo = tipo
        self.versionDetectada = versionDetectada
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nombre = textoAcotado(
            c.decodeTolerante(String.self, forKey: .nombre) ?? "",
            maximo: 512)
        // Una ruta guardada con «..», absoluta o con
        // controles apuntaba fuera de la carpeta de juegos
        // al construir/arrancar: queda vacía, sin inventar
        // archivo (el escaneo la vuelve a encontrar).
        let rutaCruda = c.decodeTolerante(String.self,
                                          forKey: .rutaRelativa)
            ?? ""
        rutaRelativa = rutaCruda.utf8.prefix(4097).count <= 4096
            ? rutaRelativaSegura(rutaCruda) : ""
        formato = textoSeguroAcotado(
            c.decodeTolerante(String.self, forKey: .formato) ?? "",
            maximo: 64)
        tipo = enumValido(
            c.decodeTolerante(String.self, forKey: .tipo))
            ?? .desconocido
        // Vacía es no detectada (r227-07.1): un «»
        // guardado (o solo controles) salía «Versión »
        // y pedía construir igualmente como versión
        // no probada, en vez de desconocida.
        versionDetectada = c.decodeTolerante(
            String.self, forKey: .versionDetectada)
            .map { textoSeguroAcotado($0, maximo: 64) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Reescalador. En Android: Nearest/Bilinear/FSR 1/SGSR 1/Native…; en iOS el
/// equivalente fiel es MetalFX, sin fingir SGSR/FSR ni drivers Turnip.
enum Reescalador: String, Codable, CaseIterable {
    case metalFX = "MetalFX"
    case nativo = "Nativo"
    case bilineal = "Bilineal"
    case vecino = "Vecino más cercano"
}

/// Pasos exactos de la escala de resolución del original
/// (`ResScale.QUARTERS`: 0,5 / 0,75 / 1 / 1,25 / 1,5 / 2; no hay
/// 1,75). Un valor guardado fuera de los pasos (el deslizador
/// antiguo daba 1,75) se acerca al paso más cercano al leerlo.
enum EscalaResolucion {
    static let pasos: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static func ajustada(_ valor: Double) -> Double {
        // ResScale.index: un valor fuera de la lista es
        // 1×, no el paso más cercano (1,4 guardado salía
        // 1,5× aquí y 1× allí, r61).
        pasos.contains(valor) ? valor : 1.0
    }
    static func texto(_ valor: Double) -> String {
        // %.2g son dos cifras significativas: el paso 1,25
        // salía «1,2x» y el SHORT del original es «1.25x»
        // (r59). Dos decimales sin ceros de cola, con coma.
        // Texto por paso (r186-07.4): solo hay
        // seis pasos y formatoJava (decimal,
        // redondeo y recorte) se pagaba por
        // fila del picker y por render del
        // subtítulo de Gráficos. Mismo texto
        // para cada paso y para el 1x de
        // fuera de lista.
        switch ajustada(valor) {
        case 0.5: return "0,5x"
        case 0.75: return "0,75x"
        case 1.25: return "1,25x"
        case 1.5: return "1,5x"
        case 2.0: return "2x"
        default: return "1x"
        }
    }
}

/// Filtro CRT del original (`CrtFilter.MODES`, en su orden; el
/// índice es el valor de DM_VK_CRT): 6 modos, no un interruptor.
/// El present de iOS (Metal) aún no tiene lector de DM_VK_CRT: el
/// modo se guarda, viaja en el env como en Android y la pantalla
/// lo declara, sin fingir el efecto.
enum FiltroCRT {
    static let modos: [String] = [
        "Apagado",
        "Líneas de escaneo",
        "CRT (líneas, máscara y viñeta)",
        "CRT curvo (como CRT, con pantalla curva)",
        "Matriz de puntos (puntos de una LCD portátil)",
        "LCD3x (subpíxeles RGB de una LCD)",
    ]
    static func valido(_ indice: Int) -> Int {
        indice >= 0 && indice < modos.count ? indice : 0
    }
    static func texto(_ indice: Int) -> String { modos[valido(indice)] }
}

/// Resolución dinámica por rango, como el original
/// (`Prefs.DRS`/`DRS_NAMES`): el tamaño de render más bajo, en %
/// de la ventana, siempre hasta el 100 %. El índice 0 es
/// apagada (tamaño nativo) y el defecto global es el 5
/// (40 % a 100 %, `Prefs.DRS_DEFAULT`). Viaja como
/// DM_DRS=<mín>,100; el lector (probe.c) solo actúa en juegos
/// con filas drs_ctl, igual que en Android.
enum ResolucionDinamica {
    static let minimos: [Int] = [100, 80, 70, 60, 50, 40, 30]
    static let indicePorDefecto: Int = 5
    static func valido(_ indice: Int) -> Int {
        indice >= 0 && indice < minimos.count
            ? indice : indicePorDefecto
    }
    // Textos por índice una vez
    // (r186-07.5): la interpolación se
    // montaba por fila del picker y
    // render. Mismos textos.
    private static let textos: [String] = [
        "Apagada (tamaño nativo)", "80 % a 100 %",
        "70 % a 100 %", "60 % a 100 %",
        "50 % a 100 %", "40 % a 100 %",
        "30 % a 100 %",
    ]
    private static let textosCortos: [String] = [
        "Apagada", "80 %", "70 %", "60 %",
        "50 %", "40 %", "30 %",
    ]

    /// «Apagada (tamaño nativo)» o «40 % a 100 %»
    /// (`DrsSlider.title`, sin el título).
    static func texto(_ indice: Int) -> String {
        textos[valido(indice)]
    }
    static func textoCorto(_ indice: Int) -> String {
        textosCortos[valido(indice)]
    }
}

/// Hora del día de la consola, como el original (`TimeOfDay`):
/// una fecha y hora concretas en formato DM_TIME
/// (yyyy-MM-ddTHH:mm) o el reloj del teléfono. No hay presets
/// (Mañana/Noche eran de esta traducción) ni hora por juego:
/// es un ajuste global y el reloj del juego corre desde ahí.
enum HoraConsola {
    static let relojTelefono: String = "Hora real"

    /// ¿Es una fecha y hora concretas y reales? (2026-02-30 no.)
    static func esConcreta(_ valor: String) -> Bool {
        fecha(de: valor) != nil
    }

    /// Componentes de un DM_TIME válido, como
    /// TimeOfDay.valid: forma exacta (con segundos
    /// también, r31) y fecha que existe. Por componentes
    /// y no por ida-y-vuelta con DateFormatter: una hora
    /// en el hueco del cambio de hora (02:30 del último
    /// domingo de marzo) el SimpleDateFormat del original
    /// la acepta y la corre a las 03:30, y aquí el
    /// ida-y-vuelta no casaba y al decodificar se perdía
    /// la hora elegida y volvía el reloj del teléfono
    /// (r59). Calendario gregoriano siempre (r58).
    private static let diasPorMes =
        [31, 28, 31, 30, 31, 30,
         31, 31, 30, 31, 30, 31]

    private static func componentes(
        _ valor: String) -> DateComponents? {
        // Tope antes de copiar (r148-07.5): una
        // hora guardada de megas se copiaba a
        // [UInt8] entera para rechazarla por
        // longitud al decodificar.
        // Bytes una vez y por prefijo
        // (r175-07.3): utf8.count recorría dos
        // veces una hora guardada de megas en
        // cada etiqueta/render y al decodificar.
        let bytesValor = valor.utf8.prefix(20).count
        guard bytesValor == 16 || bytesValor == 19
        else { return nil }
        let c = Array(valor.utf8)
        guard c.count == 16 || c.count == 19,
              c[4] == 45, c[7] == 45, c[10] == 84, c[13] == 58,
              c.count == 16 || c[16] == 58 else { return nil }
        func numero(_ desde: Int, _ cifras: Int) -> Int? {
            var n = 0
            for i in desde..<(desde + cifras) {
                guard (48...57).contains(c[i]) else { return nil }
                n = n * 10 + Int(c[i]) - 48
            }
            return n
        }
        guard let ano = numero(0, 4), let mes = numero(5, 2),
              let dia = numero(8, 2), let hora = numero(11, 2),
              let minuto = numero(14, 2),
              let segundo = c.count == 19 ? numero(17, 2) : 0,
              // El lector de DM_TIME exige
              // 1900–9999 (r259-07.3): un año
              // anterior guardado se enseñaba
              // como hora concreta y al
              // arrancar corría el reloj del
              // teléfono, sin decirlo.
              ano >= 1900,
              (1...12).contains(mes), hora <= 23,
              minuto <= 59, segundo <= 59 else { return nil }
        let bisiesto = ano % 4 == 0
            && (ano % 100 != 0 || ano % 400 == 0)
        // Días por mes sin array literal
        // (r193-07.6): se construía en
        // cada componentes() (etiqueta
        // por render y al decodificar).
        // Febrero manda con bisiesto,
        // como antes.
        let diasMes = mes == 2
            ? (bisiesto ? 29 : 28)
            : Self.diasPorMes[mes - 1]
        guard (1...diasMes).contains(dia) else { return nil }
        var componentes = DateComponents()
        componentes.year = ano
        componentes.month = mes
        componentes.day = dia
        componentes.hour = hora
        componentes.minute = minuto
        componentes.second = segundo
        return componentes
    }

    // Gregoriano una vez (r186-07.3):
    // Calendar(identifier:) se construía
    // en cada get del DatePicker, en cada
    // esConcreta del render y al buscar.
    // La copia lleva la zona actual de
    // cada llamada, como el calendario
    // recién creado. Misma fecha.
    private static let calendarioGregoriano =
        Calendar(identifier: .gregorian)

    static func fecha(de valor: String) -> Date? {
        guard let componentes = componentes(valor) else {
            return nil
        }
        var calendario = calendarioGregoriano
        calendario.timeZone = TimeZone.current
        return calendario.date(from: componentes)
    }

    // Formateador compartido con cerrojo
    // (r148-07.5): crear un DateFormatter por
    // llamada es de lo más caro de Foundation
    // y etiqueta/texto se piden por render.
    private static let cerrojoFormato = NSLock()
    private static let formatoEtiqueta: DateFormatter = {
        var calendario = Calendar(identifier: .gregorian)
        calendario.timeZone = TimeZone(secondsFromGMT: 0)!
        let formato = DateFormatter()
        formato.calendar = calendario
        formato.timeZone = calendario.timeZone
        formato.locale = Locale(identifier: "es_ES")
        formato.dateStyle = .medium
        formato.timeStyle = .short
        return formato
    }()
    private static let formatoEtiquetaSegundos:
        DateFormatter = {
        var calendario = Calendar(identifier: .gregorian)
        calendario.timeZone = TimeZone(secondsFromGMT: 0)!
        let formato = DateFormatter()
        formato.calendar = calendario
        formato.timeZone = calendario.timeZone
        formato.locale = Locale(identifier: "es_ES")
        formato.dateStyle = .medium
        formato.timeStyle = .medium
        return formato
    }()
    private static let formatoTexto: DateFormatter = {
        let formato = DateFormatter()
        formato.calendar =
            Calendar(identifier: .gregorian)
        formato.locale = Locale(identifier: "en_US_POSIX")
        // r230 (07-1): sin zona autoactualizable, viajar
        // con la app viva guardaba la hora concreta en
        // la zona de cuando nació el formateador, como
        // los de Partidas antes de r195/r207.
        formato.timeZone = TimeZone.autoupdatingCurrent
        formato.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return formato
    }()

    static func texto(de fecha: Date) -> String {
        // El DatePicker no acota el año
        // (r259-07.3): bajar de 1900 (o
        // pasar de 9999) guardaba una hora
        // que componentes ya no lee y la
        // fila volvía sola al reloj del
        // teléfono. Se acota al año que
        // DM_TIME sí lee, mismo mes/día.
        var calendario = calendarioGregoriano
        calendario.timeZone = TimeZone.current
        var partes = calendario.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: fecha)
        if let ano = partes.year,
           ano < 1900 || ano > 9999 {
            partes.year = min(9999, max(1900, ano))
            // 29 de febrero al acotar a un
            // año no bisiesto: el 28, que
            // existe en los dos extremos.
            if partes.month == 2, partes.day == 29 {
                partes.day = 28
            }
            if let acotada = calendario.date(
                from: partes) {
                cerrojoFormato.lock()
                defer { cerrojoFormato.unlock() }
                return formatoTexto.string(
                    from: acotada)
            }
        }
        cerrojoFormato.lock()
        defer { cerrojoFormato.unlock() }
        return formatoTexto.string(from: fecha)
    }

    /// Como `texto(de:)`, conservando los segundos que
    /// trajera el valor guardado (r108-07.5): la forma
    /// con segundos es válida (r31) pero el DatePicker
    /// no los enseña, y tocarlo reescribía HH:mm y los
    /// perdía sin decirlo.
    static func texto(de fecha: Date,
                      conservandoSegundosDe anterior: String)
        -> String {
        let base = texto(de: fecha)
        guard let segundo = componentes(anterior)?.second,
              segundo > 0 else { return base }
        return base + String(format: ":%02d",
                             Int32(segundo))  // r226 (01-2): %d lee Int32, segundo es Int
    }

    private static let calendarioUTC: Calendar = {
        var calendario = Calendar(identifier: .gregorian)
        calendario.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendario
    }()

    /// Lo que muestra la fila: la fecha y hora elegidas o
    /// «El reloj del teléfono» (`TimeOfDay.label`).
    static func etiqueta(_ valor: String) -> String {
        // La hora de pared guardada, como el label del
        // original (el texto tal cual): en UTC para que
        // una hora del hueco DST no se enseñe corrida a
        // las 03:30 cuando lo guardado dice 02:30 (r59).
        guard let componentes = componentes(valor) else {
            return "El reloj del teléfono"
        }
        // Calendario UTC una vez
        // (r185-07.10): se construía un
        // Calendar y su TimeZone en cada
        // render de la fila. Misma fecha.
        guard let fecha = calendarioUTC.date(from: componentes)
        else { return "El reloj del teléfono" }
        // Con segundos guardados se enseñan (r108-07.5):
        // la hora corta los escondía y la fila decía
        // otra hora que la que corre al arrancar.
        // Formateadores compartidos (r148-07.5),
        // uno por estilo, con el mismo cerrojo.
        cerrojoFormato.lock()
        defer { cerrojoFormato.unlock() }
        let formato = (componentes.second ?? 0) > 0
            ? formatoEtiquetaSegundos
            : formatoEtiqueta
        return formato.string(from: fecha)
    }
}

/// Idiomas de consola del original (`GameLanguage.CODES`, en su
/// orden) con su nombre en español: la misma lista en Ajustes
/// globales y en la página de cada juego (antes el juego solo
/// ofrecía cuatro).
enum IdiomasConsola {
    static let lista: [(String, String)] = [
        ("en-US", "Inglés (EE. UU.)"), ("en-GB", "Inglés (Reino Unido)"),
        ("ja", "Japonés"), ("fr", "Francés"),
        ("fr-CA", "Francés (Canadá)"), ("de", "Alemán"),
        ("it", "Italiano"), ("es", "Español (España)"),
        ("es-419", "Español (Latinoamérica)"), ("nl", "Neerlandés"),
        ("pt", "Portugués"), ("pt-BR", "Portugués (Brasil)"),
        ("ru", "Ruso"), ("ko", "Coreano"),
        ("zh-Hans", "Chino (simplificado)"),
        ("zh-Hant", "Chino (tradicional)"), ("pl", "Polaco"),
        ("th", "Tailandés"),
    ]
    // Por código en diccionario
    // (r186-07.6): nombre recorría los
    // 18 códigos por render del
    // subtítulo/fila y codigo montaba su
    // diccionario en cada decodificación
    // y recorría la lista. El primero
    // gana, como first. Mismo nombre y
    // mismo código.
    /// Códigos con «Idioma del
    /// teléfono» delante, una vez
    /// (r191-07.8): la suma y el map
    /// se remontaban al decodificar
    /// los ajustes. Mismas opciones.
    static let codigosConTelefono: [String] =
        ["Idioma del teléfono"] + lista.map { $0.0 }
    private static let nombrePorCodigo:
        [String: String] = {
        var salida: [String: String] = [:]
        for (codigo, nombre) in lista
        where salida[codigo] == nil {
            salida[codigo] = nombre
        }
        return salida
    }()
    private static let codigoPorNombreGuardado:
        [String: String] = [
            "Español": "es",
            "Español (Latinoamérica)": "es-419",
            "Inglés": "en-US", "Francés": "fr",
            "Alemán": "de", "Italiano": "it",
            "Portugués": "pt", "Japonés": "ja",
        ]

    static func nombre(_ codigo: String) -> String {
        // Tope antes de hashear
        // (r191-07.10): un código
        // guardado de megas se hasheaba
        // entero por render del
        // subtítulo/fila; el código más
        // largo mide 7 bytes y fuera de
        // la lista sale tal cual, como
        // antes. Mismo nombre.
        guard codigo.utf8.prefix(8).count <= 7
        else { return codigo }
        // Forma de Locale (r263-07.2): con
        // guión bajo es el mismo código que
        // con guión, como ya lee el teléfono.
        let conGuion = codigo.utf8.contains(95)
            ? codigo.replacingOccurrences(
                of: "_", with: "-") : codigo
        return nombrePorCodigo[conGuion] ?? codigo
    }
    /// Nombre guardado por la versión anterior -> código.
    static func codigo(deGuardado guardado: String?) -> String? {
        // Tope antes de hashear
        // (r191-07.10), como nombre: la
        // clave válida más larga mide
        // 24 bytes. Mismo código.
        guard let crudo = guardado,
              crudo.utf8.prefix(65).count <= 64
        else { return nil }
        // Con blanco en los bordes igual
        // (r260-07.1), como el idioma global
        // en r259-07.2: « es »/« español »
        // por juego caía a nil y mandaba el
        // global.
        let recortado = recorteBlancoC(crudo)
        // Con guión bajo igual (r263-07.2),
        // la forma de Locale: sin espacios
        // no es un nombre guardado.
        let guardado = recortado.utf8.contains(95)
            && !recortado.utf8.contains(32)
            ? recortado.replacingOccurrences(
                of: "_", with: "-") : recortado
        if nombrePorCodigo[guardado] != nil {
            return guardado
        }
        if let codigo = codigoPorNombreGuardado[guardado] {
            return codigo
        }
        // Otra caja o el nombre actual (r257-07.1):
        // por juego «ES», «español» o «Español
        // (España)» caía a nil y mandaba el global,
        // mientras el global sí canonizaba su caja
        // (r226-07.6). Solo caja ASCII, como allí.
        let bajo = minusculasASCII(guardado)
        for (codigo, nombre) in lista
        where minusculasASCII(codigo) == bajo
            || minusculasASCII(nombre) == bajo {
            return codigo
        }
        for (nombre, codigo) in codigoPorNombreGuardado
        where minusculasASCII(nombre) == bajo {
            return codigo
        }
        return nil
    }
}

/// Nitidez del reescalador del original (`GameUpscaler.SHARPS`):
/// pasos con nombre, no un deslizador libre 0...1 (0,25 es
/// «Predeterminada», 0 la máxima y -1 apagada).
enum Nitidez {
    static let pasos: [(valor: Double, nombre: String)] = [
        (-1, "Apagada"), (1, "Más suave"), (0.5, "Suave"),
        (0.25, "Predeterminada"), (0, "Máxima"),
    ]
    static func ajustada(_ valor: Double) -> Double {
        // GameUpscaler.sharpIndex: fuera de la lista
        // lee como el primero (Apagada), no el más
        // cercano (0,3 salía Predeterminada, r61).
        // NaN a Predeterminada, no a Apagada
        // (r225-07.6): fuera de lista finito sigue
        // siendo el primero, como el original.
        valor.isNaN ? 0.25
            : pasos.contains { $0.valor == valor } ? valor : -1
    }
}

/// Sensibilidad de movimiento del original (`Prefs.MOTION_PCT`):
/// pasos de porcentaje, 50 % por defecto, no un deslizador libre.
enum SensibilidadMovimiento {
    static let pasos: [Double] = [0.10, 0.20, 0.30, 0.40, 0.50,
                                  0.60, 0.75, 1.00, 1.25, 1.50]
    // Textos por paso una vez
    // (r186-07.7): texto interpolaba el
    // porcentaje por fila del picker y
    // render. Mismos textos.
    private static let textos: [String] = [
        "10 %", "20 %", "30 %", "40 %", "50 %",
        "60 %", "75 %", "100 %", "125 %", "150 %",
    ]

    private static func indiceAjustado(
        _ valor: Double) -> Int {
        // Infinito guardado (r150-07.8): las
        // distancias a todos los pasos eran
        // infinitas y mandaba el defecto (50 %)
        // en vez del paso extremo más cercano;
        // NaN sí queda en el defecto.
        if valor == .infinity {
            return pasos.count - 1
        }
        if valor == -.infinity { return 0 }
        // Como Prefs.motionSens: el mejor nace en el
        // defecto (50 %) y solo lo desbanca un paso
        // estrictamente más cerca; en el empate 45 %
        // el min de Swift daba 40 y allí 50 (r60).
        var mejor = 4
        for i in pasos.indices
        where abs(pasos[i] - valor) < abs(pasos[mejor] - valor) {
            mejor = i
        }
        return mejor
    }

    static func ajustada(_ valor: Double) -> Double {
        pasos[indiceAjustado(valor)]
    }
    static func texto(_ valor: Double) -> String {
        textos[indiceAjustado(valor)]
    }
}

/// Asignación de botones del mando por juego (Button mapping
/// del original): reasigna los 16 botones estándar y los
/// traseros GL/GR de Switch 2. Viaja como DM_PAD_MAP
/// (engine/apple/host/input_map.h: «A=B,GL=Plus», «none»
/// desasigna; lo no nombrado queda como viene). Las claves
/// son las de `im_names` más GL/GR; en pantalla, en español.
enum AsignacionBotones {
    /// (clave DM_PAD_MAP, etiqueta en español), en el orden
    /// de im_names con GL/GR al final.
    static let fuentes: [(String, String)] = [
        ("A", "A"), ("B", "B"), ("X", "X"), ("Y", "Y"),
        ("LS", "LS (stick izquierdo)"),
        ("RS", "RS (stick derecho)"),
        ("L", "L"), ("R", "R"), ("ZL", "ZL"), ("ZR", "ZR"),
        ("Plus", "+"), ("Minus", "−"),
        ("Left", "Izquierda"), ("Up", "Arriba"),
        ("Right", "Derecha"), ("Down", "Abajo"),
        ("GL", "GL (trasero)"), ("GR", "GR (trasero)"),
    ]
    /// Destinos válidos: los 16 estándar (GL/GR son solo
    /// origen en input_map.h, nunca destino).
    static var destinos: [(String, String)] {
        Array(fuentes.prefix(16))
    }
    // Lista para canonizar el destino
    // (r259-07.1), una vez, como el
    // conjunto de r200-07.10: montarla
    // por fuente y llamada eran 18
    // listas por valida.
    private static let destinosCanon: [String] =
        fuentes.prefix(16).map { $0.0 } + ["none"]
    /// Solo pares que el lector acepta enteros: origen y
    /// destino conocidos (o «none») y sin identidad (A=A es
    /// el predeterminado y no se guarda ni se emite).
    static func valida(_ dict: [String: String])
        -> [String: String] {
        // Solo las 18 fuentes conocidas se buscan
        // en el diccionario (r149-07.7): filtrarlo
        // entero recorría un estado artesanal de
        // hasta 64 MiB con millones de claves en
        // el decode. El resultado es el mismo
        // diccionario: origen conocido, destino
        // válido o «none», sin identidad.
        var limpio: [String: String] = [:]
        // Fuente con blanco en los bordes
        // (r260-07.3): el destino « B » ya
        // canonizaba (r259-07.1) y la clave
        // « A »/« a » se perdía. Sin recorrer
        // un diccionario artesanal enorme
        // (r149-07.7): solo si es corto, y
        // entre gemelas manda la clave
        // menor, siempre igual.
        var conBlanco: [String: (String, String)] = [:]
        if dict.count <= 128 {
            for (clave, valor) in dict {
                let recortada = recorteBlancoC(clave)
                guard recortada != clave else { continue }
                let canonica = minusculasASCII(recortada)
                if let previa = conBlanco[canonica],
                   !antesUTF16(clave, previa.0) {
                    continue
                }
                conBlanco[canonica] = (clave, valor)
            }
        }
        // Por índices (r200-07.10): el for copiaba
        // cada tupla fuente/destino por llamada.
        for indice in fuentes.indices {
            // En otra caja ASCII es el mismo par
            // (r259-07.1): im_name/im_pad_source
            // casan con strncasecmp y «a»: «b» o
            // «gl»: «plus» guardados se perdían
            // aquí aunque DM_PAD_MAP los aplica.
            // Sin recorrer el diccionario: la
            // exacta manda y luego se prueban
            // las variantes de caja ASCII de
            // la fuente («Ls», «pLuS» también
            // casan en el lector); son como
            // mucho 32 por fuente.
            let fuente = fuentes[indice].0
            var destinoCrudo = dict[fuente]
            if destinoCrudo == nil {
                let letras = Array(fuente.utf8)
                for mascara in 0..<(1 << letras.count) {
                    var variante = letras
                    for posicion in letras.indices
                    where mascara
                        & (1 << posicion) != 0 {
                        variante[posicion] =
                            letras[posicion] >= 65
                                && letras[posicion] <= 90
                            ? letras[posicion] + 32
                            : letras[posicion] - 32
                    }
                    if let valor = dict[
                        String(decoding: variante,
                               as: UTF8.self)] {
                        destinoCrudo = valor
                        break
                    }
                }
            }
            if destinoCrudo == nil {
                destinoCrudo = conBlanco[
                    minusculasASCII(fuente)]?.1
            }
            guard let destinoCrudo else { continue }
            // Destino igual: otra caja y el
            // blanco que im_parse recorta
            // (« NONE », « B ») canonizan a la
            // forma de la lista; GL/GR siguen
            // sin ser destino.
            let destino = opcionValida(
                destinoCrudo,
                en: destinosCanon,
                defecto: "")
            guard !destino.isEmpty,
                  destino != fuente
            else { continue }
            limpio[fuente] = destino
        }
        return limpio
    }
    /// Valor DM_PAD_MAP en orden canónico, o nil si no hay
    /// ninguna reasignación (sin línea, como el original).
    static func valor(_ dict: [String: String]) -> String? {
        let limpio = valida(dict)
        guard !limpio.isEmpty else { return nil }
        // Unido en el sitio (r200-07.10):
        // compactMap+joined copiaba cada tupla y
        // montaba una cadena por par. Mismo texto.
        var salida = ""
        for indice in fuentes.indices {
            guard let destino = limpio[fuentes[indice].0]
            else { continue }
            if !salida.isEmpty { salida += "," }
            salida += fuentes[indice].0 + "=" + destino
        }
        return salida
    }
}

/// Orden y condicionalidad de las pestañas del menú rápido en
/// el juego, como el original (`ModsPanel.opening`): Peanuts
/// primero, Rendimiento y Pantalla después; Trucos y Mods solo
/// cuando hay algo que mostrar (y sin que Ajustes › Pestaña de
/// mods ni el «mostrar en el juego» del juego los escondan);
/// amiibo solo en juegos que lo usan; Jugadores mientras la
/// partida tiene sala local u online ofrecido; Controles y
/// Ajustes del menú (General) al final. Lo aplica EnJuego.swift
/// (otro frente); aquí queda la regla pura, en un solo sitio.
enum PestanasEnJuego {
    static func orden(trucos: Bool, mods: Bool, amiibo: Bool,
                      jugadores: Bool) -> [String] {
        var nombres: [String] = ["Peanuts", "Rendimiento", "Pantalla"]
        if trucos { nombres.append("Trucos") }
        if mods { nombres.append("Mods") }
        if amiibo { nombres.append("amiibo") }
        if jugadores { nombres.append("Jugadores") }
        nombres.append("Controles")
        nombres.append("Ajustes del menú")
        return nombres
    }
}

/// Líneas de arranque de estos ajustes, en el orden de
/// `GameActivity.settingsEnv`: van antes de las líneas del
/// jugador (catálogo, env.txt, entorno extra), que ganan si
/// repiten clave. Las antepone PaginaJuego al env que pasa a
/// ArranqueJuego; la vía de la biblioteca (Vistas.swift, otro
/// frente) debe anteponer las mismas.
enum LineasArranqueParidad {
    static func lineas(juego: AjustesJuego,
                       global: AjustesApp) -> [String] {
        var lineas: [String] = []
        // Hora concreta global (DM_TIME); con el reloj del
        // teléfono no se escribe nada, como el original.
        if HoraConsola.esConcreta(global.horaDelDiaGlobal) {
            lineas.append("DM_TIME=\(global.horaDelDiaGlobal)")
        }
        // CRT: la elección del juego, si no la global
        // (CrtFilter.line; sin lector en el present Metal).
        let crt: Int = FiltroCRT.valido(
            juego.filtroCRTModo ?? global.filtroCRTModo)
        lineas.append("DM_VK_CRT=\(crt)")
        // DRS por rango: la elección del juego, si no la
        // global; apagada es 100,100 (Prefs.DRS[0]).
        let drs: Int = ResolucionDinamica.valido(
            juego.resolucionDinamicaIndice
                ?? global.resolucionDinamicaIndiceGlobal)
        lineas.append(
            "DM_DRS=\(ResolucionDinamica.minimos[drs]),100")
        // Asignación de botones de este juego
        // (DM_PAD_MAP, input_map.h): sin reasignaciones
        // no se escribe nada; una línea DM_PAD_MAP del
        // jugador va después y gana.
        if let mapa = AsignacionBotones.valor(
            juego.asignacionBotones) {
            lineas.append("DM_PAD_MAP=\(mapa)")
        }
        return lineas
    }
}

/// Ajustes por juego, espejo de la página de juego de Peanuts Native.
/// Calidad original/máxima por defecto; todo cambiable en el launcher.
/// Un valor `nil` significa «Predeterminado»: sigue a Ajustes globales
/// (herencia juego > recomendación del perfil > global, como el original),
/// y en los diálogos la opción «Predeterminado (…)» va primera.
struct AjustesJuego: Codable, Equatable {
    // Gráficos
    var modoConsola: ModoConsola? = nil
    var escalaResolucion: Double? = nil       // 0.5x ... 2x
    var reescalador: Reescalador? = nil
    /// Nitidez tri-estado, como `GameUpscaler.sharp(c, id)`:
    /// la elección de este juego o nil = la global.
    var nitidezEleccion: Double? = nil
    var relacionAspecto: String? = nil        // nil = la del juego
    var limiteFps: Int? = nil                 // nil = predeterminado, 0 = el del juego
    /// Escena 3D elegida (`Prefs.sceneRes` del original): el
    /// nombre de una fila `scene_res` del pack, cuyo overlay
    /// de RomFS entra en DM_ROMFS_OVERLAY al arrancar; nil =
    /// la paleta del juego. La fila solo sale en la página
    /// si el pack trae filas `scene_res` (sin perfil en el
    /// catálogo iOS, los nombres salen del propio pack).
    var escenaResolucion: String? = nil
    var mantener60: Bool = false
    var velocidadCompleta: Bool = true
    /// Resolución dinámica por rango (ResolucionDinamica): la
    /// elección de este juego o nil = la global. El interruptor
    /// viejo (`resolucionDinamica` Bool) queda como acceso
    /// compatible para las pantallas que ya lo leen/escriben:
    /// encendido = 40 % a 100 % (el defecto del original) y
    /// apagado = índice 0. Una elección Bool guardada por la
    /// versión anterior no se migra: pasa a seguir a la global,
    /// como ya pasó con modo consola y frame generation.
    var resolucionDinamicaIndice: Int? = nil
    var resolucionDinamica: Bool? {
        get { resolucionDinamicaIndice.map { $0 != 0 } }
        set {
            // Reaplicar «encendido» no pisa el rango
            // elegido (r234-07.3), como filtroCRT:
            // solo nace el defecto si estaba apagado
            // o sin elección.
            switch newValue {
            case nil: resolucionDinamicaIndice = nil
            case false: resolucionDinamicaIndice = 0
            case true:
                if !(resolucionDinamicaIndice
                        .map { $0 != 0 } ?? false) {
                    resolucionDinamicaIndice =
                        ResolucionDinamica.indicePorDefecto
                }
            }
        }
    }
    /// Filtro CRT de este juego (FiltroCRT, 0...5) o nil = el
    /// global, como `CrtFilter.mode(context, titleId)`.
    var filtroCRTModo: Int? = nil
    /// Generación de fotogramas tri-estado, como el original: la
    /// elección de este juego manda (un apagado expreso gana al
    /// global encendido) y sin elección (nil) manda el global.
    /// `generacionFotogramas` queda como acceso Bool compatible
    /// para los interruptores que ya lo leen/escriben tal cual:
    /// escribirlo fija la elección; leerlo da la elección o
    /// apagado (el efectivo con global lo calcula la emisión).
    var generacionFotogramasEleccion: Bool? = nil
    var generacionFotogramas: Bool {
        get { generacionFotogramasEleccion ?? false }
        set { generacionFotogramasEleccion = newValue }
    }
    // Companion (panel en una pantalla)
    var panelCompanion: Bool = true
    var companionMuestra: String = "Automático"
    var companionPaquete: String? = nil
    var companionBookmark: Data? = nil
    var panelTamano: Double = 0.38
    var panelTransparencia: Double = 0.92
    // Controles
    var controlesTactiles: Bool = true
    /// Opacidad propia de este juego (TouchPage por juego
    /// del original): sustituye a la de la disposición,
    /// no la multiplica; nil = la de la disposición.
    /// Antes era un multiplicador con defecto 45 % sobre
    /// una disposición al 85 % (r63).
    var opacidadControles: Double? = nil
    var opacidadControlesFijada: Bool = true
    var vibracion: Bool = true
    var sensibilidadMovimiento: Double = 0.5
    var etiquetasXbox: Bool = false
    /// Asignación de botones del mando de este juego
    /// (AsignacionBotones): origen → destino o «none»;
    /// ausente = el botón de siempre. Vacío = sin línea
    /// DM_PAD_MAP al arrancar.
    var asignacionBotones: [String: String] = [:]
    // Opciones del juego
    var trucosActivados: Bool = false
    /// «Show in the game» del original (PeanutsPrefs.modsTab
    /// por título, encendido por defecto): con el global
    /// «Pestaña de mods», manda si las pestañas Trucos y
    /// Mods salen en el menú rápido de este juego. Apagado
    /// las esconde; los trucos encendidos siguen corriendo.
    var mostrarTrucosModsEnJuego: Bool = true
    /// amiibo tri-estado, como `AmiiboSwitch` del original: la
    /// elección de este juego manda y, si no hay elección (nil),
    /// manda el interruptor global.
    var amiiboEleccion: Bool? = nil

    /// PN_AMIIBO efectivo de este juego (AmiiboSwitch.on).
    func amiiboEfectivo(global: Bool) -> Bool {
        amiiboEleccion ?? global
    }
    var linkPlay: Bool = false
    var idiomaJuego: String? = nil            // nil = el de la consola
    /// Solo para estados guardados viejos: el original no tiene
    /// hora por juego (es global, HoraConsola) y al leer se
    /// descarta; ningún preset guardado llega al arranque.
    var horaDelDia: String? = nil
    /// Nota de la pestaña Peanuts en el juego, por juego, como
    /// el original (`note_<titleId>` de InGamePeanuts).
    var notaPeanuts: String = ""
    /// Display por juego, como el original (`Prefs.stretch`,
    /// `picture_size` y la posición del panel): la elección
    /// de este juego o nil = el Predeterminado de Ajustes ›
    /// Pantallas. Antes solo existía el global y cambiar el
    /// tamaño en el menú de un juego lo cambiaba en todos.
    var formaPantallaEleccion: String? = nil
    var tamanoPantallaEleccion: Double? = nil
    var posicionPantallaEleccion: String? = nil
    // Avanzado
    var ahorroRAM: Bool = false               // RAM saver
    /// Núcleos rápidos tri-estado, como `Prefs.pinThreads(c,
    /// id)`: la elección de este juego o nil = la global.
    var nucleosRapidosEleccion: Bool? = nil
    /// Temporización de GPU tri-estado, como `Prefs.gpuTs`:
    /// "segment", "submission" o nil = el defecto del juego
    /// (su perfil). El Bool viejo solo podía decir segmento
    /// o nada, y nada también era segmento en el motor iOS:
    /// «por envío» no existía y apagado mentía.
    var temporizacionGPUEleccion: String? = nil
    var dibujosInstanciados: Bool = false
    var pasadasClasicas: Bool = false
    var pipelinesFondo: Bool = true
    var pausaAlVolver: Bool = true
    var entornoExtra: String = "" {
        didSet {
            if entornoExtra.utf8.contains(13) {
                entornoExtra = Self.normalizarSaltos(entornoExtra)
            }
        }
    }

    // Swift trata CRLF como un solo Character, distinto de LF.
    // Tanto la sincronización de ajustes como el motor deben ver
    // las mismas líneas al pegar un texto de otro sistema.
    private static func normalizarSaltos(_ texto: String) -> String {
        // Una pasada (r177-07.6): dos
        // replacingOccurrences copiaban el entorno
        // entero (hasta 1 MiB guardado) dos veces.
        // CRLF y CR suelto dan LF, el resto tal cual:
        // mismo texto.
        var salida = ""
        var trasCR = false
        for escalar in texto.unicodeScalars {
            if trasCR {
                trasCR = false
                if escalar == "\n" { continue }
            }
            if escalar == "\r" {
                salida.unicodeScalars.append("\n")
                trasCR = true
            } else {
                salida.unicodeScalars.append(escalar)
            }
        }
        return salida
    }
    /// Interruptores avanzados fijados para este juego (clave DM_* → valor).
    /// Ausente = «Auto»: no se escribe en env.txt, decide app/perfil.
    var interruptores: [String: String] = [:]
    // Mods, trucos y amiibo importados por el jugador (solo nombres)
    var mods: [String] = []
    var amiiboVirtual: String? = nil
    var informeFuncionamiento: String? = nil

    enum ModoConsola: String, Codable, CaseIterable {
        case sobremesa = "Sobremesa"
        case portatil = "Portátil"
    }

    init() {}

    // Claves de solo lectura para migrar el estado anterior. Si
    // se guardan otra vez, al elegir «Predeterminado» el encoder
    // omite la elección nil y al reabrir resucita el valor viejo.
    private enum ClavesAnteriores: String, CodingKey {
        case nitidez, amiiboActivado, nucleosRapidos, temporizacionGPU
        case generacionFotogramas
    }

    // Decodificación tolerante: un estado guardado por una versión anterior
    // de la app no debe perderse al añadir ajustes nuevos.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let anteriores = try decoder.container(keyedBy: ClavesAnteriores.self)
        modoConsola = enumValido(
            c.decodeTolerante(String.self, forKey: .modoConsola))
        // Elección NaN como no guardada (r225-07.7):
        // se volvía expresa al defecto y dejaba de
        // seguir a la global.
        escalaResolucion = c.decodeTolerante(Double.self, forKey: .escalaResolucion)
            .flatMap { $0.isNaN ? nil
                : EscalaResolucion.ajustada($0) }
        reescalador = enumValido(
            c.decodeTolerante(String.self, forKey: .reescalador))
        // Sin elección guardada, un valor distinto del
        // defecto era una elección de este juego; el defecto
        // pasa a seguir a la global, como el original.
        if c.contains(.nitidezEleccion) {
            nitidezEleccion = c.decodeTolerante(
                Double.self, forKey: .nitidezEleccion)
                .flatMap { $0.isNaN ? nil
                    : Nitidez.ajustada($0) }
        } else {
            let nitidez = Nitidez.ajustada(anteriores.decodeTolerante(
                Double.self, forKey: .nitidez) ?? 0.25)
            nitidezEleccion = nitidez == 0.25 ? nil : nitidez
        }
        let aspectoGuardado = c.decodeTolerante(
            String.self, forKey: .relacionAspecto)
        relacionAspecto = aspectoGuardado.flatMap {
            // Sin el blanco de los bordes
            // (r259-07.5), como las opciones de
            // opcionValida: « screen »/« 16:9 »
            // restaurados se perdían y volvía
            // «la del juego».
            let texto = recorteBlancoC($0)
            // «Screen»/«SCREEN» restaurado es la misma
            // elección (r226-07.2): el switch exacto la
            // perdía y volvía a «la del juego», como las
            // opciones globales ya canonizaban (r224).
            if texto.utf8.prefix(7).count == 6,
               minusculasASCII(texto) == "screen" {
                return "screen"
            }
            // «screen» es la Forma de la pantalla (r62).
            // Por bytes (r150-07.7, r151-07.7):
            // lo válido más largo es «999:999» (7)
            // y una cadena guardada de megas no
            // entra a ningún motor en el decode.
            return JuegoCatalogo.esAspecto(texto)
                ? texto : nil
        }
        // Solo los pasos del original; otro valor guardado pasa
        // a «Predeterminado» en vez de llegar crudo a DM_FPS_LIMIT.
        limiteFps = c.decodeTolerante(Int.self, forKey: .limiteFps)
            .flatMap {
                // Sin literal (r190-07.9), como
                // fps del catálogo. Mismo válido.
                switch $0 {
                case 0, 15, 20, 30, 40, 45, 60, 90, 120:
                    return $0
                default: return nil
                }
            }
        // Nombre de preset de escena: el mismo alfabeto que
        // SceneRes.parse del original; otro valor guardado
        // pasa a la paleta del juego, no a una carpeta.
        escenaResolucion = c.decodeTolerante(
            String.self, forKey: .escenaResolucion).flatMap {
            // Recortado como la relación de
            // arriba (r259-07.5): « preset »
            // restaurado no casaba con el
            // alfabeto y caía a la paleta.
            let texto = recorteBlancoC($0)
            return !texto.isEmpty
                && texto.utf8.prefix(65).count <= 64
                && texto.utf8.allSatisfy({
                (65...90).contains($0)
                    || (97...122).contains($0)
                    || (48...57).contains($0)
                    || $0 == 95 || $0 == 45
            }) ? texto : nil
        }
        mantener60 = c.decodeTolerante(Bool.self, forKey: .mantener60) ?? false
        velocidadCompleta = c.decodeTolerante(Bool.self, forKey: .velocidadCompleta) ?? true
        // Fuera de rango = Predeterminado (nil), como
        // limiteFps: valido() lo convertía en elección
        // expresa (CRT 99 apagaba el global, DRS 99 lo
        // pisaba con 40 %) (r75).
        resolucionDinamicaIndice = c.decodeTolerante(
            Int.self, forKey: .resolucionDinamicaIndice)
            .flatMap { ResolucionDinamica.minimos.indices
                .contains($0) ? $0 : nil }
        filtroCRTModo = c.decodeTolerante(
            Int.self, forKey: .filtroCRTModo)
            .flatMap { FiltroCRT.modos.indices
                .contains($0) ? $0 : nil }
        // Migración del Bool viejo (r249-07.1): un true
        // guardado era la desviación expresa de este
        // juego y se perdía al no leer la clave vieja;
        // false era el defecto y pasa a seguir a la
        // global, como nucleosRapidos. La clave nueva
        // manda si está, aunque valga null.
        if c.contains(.generacionFotogramasEleccion) {
            generacionFotogramasEleccion = c.decodeTolerante(
                Bool.self,
                forKey: .generacionFotogramasEleccion)
        } else {
            generacionFotogramasEleccion =
                anteriores.decodeTolerante(
                    Bool.self,
                    forKey: .generacionFotogramas) == true
                ? true : nil
        }
        panelCompanion = c.decodeTolerante(Bool.self, forKey: .panelCompanion) ?? true
        companionMuestra = textoAcotado(
            c.decodeTolerante(String.self, forKey: .companionMuestra)
                ?? "Automático", maximo: 64)
        // Vacío es sin paquete (r227-07.2): un «»
        // guardado enseñaba «el registro decía «»» y
        // ofrecía quitar un companion que no hay.
        // Solo espacios, igual (r259-07.4): el
        // saneado los conserva y la fila decía
        // «el registro decía «   »».
        companionPaquete = c.decodeTolerante(
            String.self, forKey: .companionPaquete)
            .map { textoSeguroAcotado($0, maximo: 512) }
            .flatMap {
                // r265 (05-3): U+2800/U+FFFC se
                // pintan en blanco sin ser blanco
                // (KitsPnk r120): solo eso tambien
                // es sin paquete.
                $0.unicodeScalars.allSatisfy({
                    CharacterSet
                        .whitespacesAndNewlines
                        .contains($0)
                        || $0.value == 0x2800
                        || $0.value == 0xFFFC
                }) ? nil : $0
            }
        companionBookmark = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .companionBookmark))
        // NaN guardado al defecto, no al mínimo
        // (r151-07.5): max(0.25, NaN) da 0.25 en
        // Swift y el panel salía al tamaño/
        // transparencia mínimos en vez del
        // defecto; ±∞ sigue al extremo cercano.
        let tamanoPanelGuardado = c.decodeTolerante(
            Double.self, forKey: .panelTamano) ?? 0.38
        // Al paso del deslizador (r228-07.2): un
        // 0,385 guardado enseñaba 39 % y el paso de
        // 0,01 no lo podía representar; la
        // transparencia, de 0,02, igual con 0,93.
        panelTamano = tamanoPanelGuardado.isNaN
            ? 0.38
            : min(0.7, max(0.25,
                (tamanoPanelGuardado * 100).rounded()
                    / 100))
        let transparenciaGuardada = c.decodeTolerante(
            Double.self, forKey: .panelTransparencia)
            ?? 0.92
        panelTransparencia = transparenciaGuardada.isNaN
            ? 0.92
            : min(1, max(0.4, 0.4
                + ((transparenciaGuardada - 0.4) / 0.02)
                    .rounded() * 0.02))
        controlesTactiles = c.decodeTolerante(Bool.self, forKey: .controlesTactiles) ?? true
        let opacidadFijadaGuardada = c.decodeTolerante(
            Bool.self, forKey: .opacidadControlesFijada) ?? false
        // La migración de abajo es de una vez
        // (r220-07.1): la marca quedaba en false al
        // re-codificar y cada carga volvía a
        // multiplicar por 0,85 la opacidad ya
        // migrada, hasta el suelo, si el jugador no
        // tocaba el deslizador. Ya migrada, fijada.
        opacidadControlesFijada = true
        let opacidadGuardada = c.decodeTolerante(
            Double.self, forKey: .opacidadControles)
            // NaN como no guardada (r151-07.5):
            // caía a 0.1, casi invisible.
            .flatMap { $0.isNaN ? nil
                : min(1, max(0.1, $0)) }
        // Migración r63: sin marca era el multiplicador
        // viejo; su defecto (45 %) pasa a seguir a la
        // disposición y otro valor conserva lo visto con
        // la disposición por defecto de entonces (85 %).
        // Al paso de 5 % de su deslizador (r239-07.3),
        // como el panel de r228: una guardada al 47 %
        // se enseñaba 47, se aplicaba 47 y el primer
        // toque saltaba a 45/50. La migración de
        // arriba también cae en la rejilla.
        opacidadControles = (opacidadFijadaGuardada
            ? opacidadGuardada
            : opacidadGuardada.flatMap {
                $0 == 0.45 ? nil : min(1, $0 * 0.85)
            }).map {
                alPasoEditor($0, minimo: 0.1,
                             maximo: 1, paso: 0.05)
            }
        vibracion = c.decodeTolerante(Bool.self, forKey: .vibracion) ?? true
        sensibilidadMovimiento = SensibilidadMovimiento.ajustada(c.decodeTolerante(Double.self, forKey: .sensibilidadMovimiento) ?? 0.5)
        etiquetasXbox = c.decodeTolerante(Bool.self, forKey: .etiquetasXbox) ?? false
        // Solo pares que DM_PAD_MAP acepta: un origen o
        // destino guardado desconocido no llega al motor.
        asignacionBotones = AsignacionBotones.valida(
            c.decodeDiccionarioTolerante(
                forKey: .asignacionBotones))
        trucosActivados = c.decodeTolerante(Bool.self, forKey: .trucosActivados) ?? false
        mostrarTrucosModsEnJuego = c.decodeTolerante(Bool.self, forKey: .mostrarTrucosModsEnJuego) ?? true
        // Migración del interruptor viejo (global Y juego, juego
        // encendido por defecto): un false guardado era un apagado
        // expreso y sigue mandando; un true era el defecto (o un
        // encendido que solo valía con el global) y pasa a «sigue
        // al global», con el mismo resultado efectivo de antes.
        // La elección nueva se guarda en su propia clave, así un
        // true expreso de ahora no se confunde al releer.
        if c.contains(.amiiboEleccion) {
            amiiboEleccion = c.decodeTolerante(Bool.self,
                                                   forKey: .amiiboEleccion)
        } else {
            let amiiboActivado = anteriores.decodeTolerante(
                Bool.self, forKey: .amiiboActivado) ?? true
            amiiboEleccion = amiiboActivado ? nil : false
        }
        linkPlay = c.decodeTolerante(Bool.self, forKey: .linkPlay) ?? false
        idiomaJuego = IdiomasConsola.codigo(deGuardado: c.decodeTolerante(String.self, forKey: .idiomaJuego))
        // Hora por juego: no existe en el original; se descarta.
        horaDelDia = nil
        notaPeanuts = textoAcotado(
            c.decodeTolerante(String.self, forKey: .notaPeanuts)
                ?? "", maximo: 65_536)
        // En otra caja ASCII es la misma elección
        // (r226-07.1), como la forma global (r224):
        // «estirar» restaurado caía a Predeterminado.
        formaPantallaEleccion = c.decodeTolerante(
            String.self, forKey: .formaPantallaEleccion)
            .flatMap {
                let canonica = opcionValida(
                    $0, en: ["Ajustar", "Estirar", "Rellenar"],
                    defecto: "")
                return canonica.isEmpty ? nil : canonica
            }
        // 0 o más de 100 es sin fijar en PictureFit
        // (r227-07.3): normalizado lo volvía elección
        // expresa al 100 % y dejaba de seguir a la
        // global, como el NaN de r225-07.7.
        tamanoPantallaEleccion = c.decodeTolerante(
            Double.self, forKey: .tamanoPantallaEleccion)
            .flatMap { $0.isNaN || $0 <= 0
                || $0 > TamanoImagen.maximo ? nil
                : TamanoImagen.normalizado($0) }
        posicionPantallaEleccion = c.decodeTolerante(
            String.self, forKey: .posicionPantallaEleccion)
            .flatMap {
                let canonica = opcionValida(
                    $0, en: ["Centro", "Arriba", "Abajo"],
                    defecto: "")
                return canonica.isEmpty ? nil : canonica
            }
        ahorroRAM = c.decodeTolerante(Bool.self, forKey: .ahorroRAM) ?? false
        // Sin elección guardada, encendido era elección de
        // este juego y apagado era el defecto: pasa a seguir
        // a la global (la fila enseñaba apagado aunque la
        // global estuviera encendida).
        if c.contains(.nucleosRapidosEleccion) {
            nucleosRapidosEleccion = c.decodeTolerante(
                Bool.self, forKey: .nucleosRapidosEleccion)
        } else {
            let nucleosRapidos = anteriores.decodeTolerante(
                Bool.self, forKey: .nucleosRapidos) ?? false
            nucleosRapidosEleccion = nucleosRapidos ? true : nil
        }
        if c.contains(.temporizacionGPUEleccion) {
            temporizacionGPUEleccion = c.decodeTolerante(
                String.self, forKey: .temporizacionGPUEleccion)
                .flatMap {
                    // «Segment» restaurado, misma
                    // elección (r226-07.2).
                    let canonica = opcionValida(
                        $0, en: ["segment", "submission"],
                        defecto: "")
                    return canonica.isEmpty ? nil : canonica
                }
        } else {
            let temporizacionGPU = anteriores.decodeTolerante(
                Bool.self, forKey: .temporizacionGPU) ?? false
            temporizacionGPUEleccion = temporizacionGPU
                ? "segment" : nil
        }
        dibujosInstanciados = c.decodeTolerante(Bool.self, forKey: .dibujosInstanciados) ?? false
        pasadasClasicas = c.decodeTolerante(Bool.self, forKey: .pasadasClasicas) ?? false
        pipelinesFondo = c.decodeTolerante(Bool.self, forKey: .pipelinesFondo) ?? true
        pausaAlVolver = c.decodeTolerante(Bool.self, forKey: .pausaAlVolver) ?? true
        // Entorno manual con tope amplio: env.txt ya capa
        // líneas y valores al emitir; megas de texto solo
        // inflaban el estado y cada escaneo de variante.
        entornoExtra = Self.normalizarSaltos(textoAcotado(
            c.decodeTolerante(String.self, forKey: .entornoExtra)
                ?? "", maximo: 1 << 20))
        interruptores = diccionarioAcotado(
            c.decodeDiccionarioTolerante(forKey: .interruptores),
            prioritarias: CatalogoInterruptores.nombres)
        // Dedup y vacíos antes de recortar: mil filas
        // repetidas o vacías empujaban los mods reales
        // fuera del tope (r32, como envTxt en r31).
        // Parando al tope (r148-07.4): map/filter/
        // dedup recorrían las 100 000 filas
        // guardadas para quedarse con 1 000.
        mods = primerosUnicos(
            c.decodeListaTolerante(String.self, forKey: .mods),
            maximo: 1000) {
                let valor = textoAcotado($0, maximo: 256)
                // Solo espacios es ninguno
                // (r260-08.2), como el companion
                // de r259-07.4: migraba una fila
                // de mod en blanco.
                return valor.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                    .isEmpty ? nil : valor
            }
        // Vacío es ninguno (r227-07.2), como el
        // companion de arriba; solo espacios
        // también (r259-07.4).
        amiiboVirtual = textoAcotado(
            c.decodeTolerante(String.self, forKey: .amiiboVirtual),
            maximo: 256)
            .flatMap {
                $0.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                    .isEmpty ? nil : $0
            }
        // Solo las opciones del picker: otro valor guardado
        // lo dejaba en blanco sin fila elegida (r28).
        informeFuncionamiento = c.decodeTolerante(
            String.self, forKey: .informeFuncionamiento)
            .flatMap {
                // En otra caja ASCII, mismo informe
                // (r226-07.3): «bien» quedaba sin
                // informar en la página y en el envío.
                let canonico = opcionValida(
                    $0, en: ["Perfecto", "Bien", "Con fallos",
                             "No arranca"],
                    defecto: "")
                return canonico.isEmpty ? nil : canonico
            }
    }
}

/// Ajustes generales de la app (Ajustes de Peanuts Native, traducidos).
/// Son los valores «Predeterminado» que hereda cada juego sin fijar.
struct AjustesApp: Codable, Equatable {
    /// Modo consola global opcional, como `ScreenMode.global`
    /// del original: nil = el de cada juego (su perfil decide),
    /// que es el defecto. `modoConsolaGlobal` queda como acceso
    /// no opcional compatible para las pantallas que ya lo leen
    /// (subtítulo y menú en el juego): sin elección da Sobremesa
    /// solo para mostrar; la emisión usa la elección y sin ella
    /// no escribe DM_OPMODE.
    var modoConsolaGlobalEleccion: AjustesJuego.ModoConsola? = nil
    var modoConsolaGlobal: AjustesJuego.ModoConsola {
        get { modoConsolaGlobalEleccion ?? .sobremesa }
        set { modoConsolaGlobalEleccion = newValue }
    }
    var escalaResolucionGlobal: Double = 1.0
    var reescaladorGlobal: Reescalador = .metalFX
    /// Límite de fps global, como `Prefs.fpsCap`: nil =
    /// Predeterminado (cada juego, su perfil o su
    /// recomendación; el defecto del original), 0 = el del
    /// juego y 60/30/20/15 los únicos valores globales que
    /// ofrece el original (`Prefs.FPS_CAPS`). Antes el
    /// defecto era 60 forzado para todos y la fila ofrecía
    /// 40/45/90/120 globales, que el original solo permite
    /// por juego y según su perfil.
    var limiteFpsGlobal: Int? = nil
    /// true si el valor lo fijó el jugador con esta
    /// versión: un 60 explícito se distingue así del 60
    /// forzado que guardaba la anterior.
    var limiteFpsGlobalFijado: Bool = false
    /// Resolución dinámica global por rango
    /// (ResolucionDinamica; defecto 40 % a 100 %). El Bool
    /// viejo queda como acceso compatible; una elección Bool
    /// guardada se migra al leer (r249-07.2).
    var resolucionDinamicaIndiceGlobal: Int =
        ResolucionDinamica.indicePorDefecto
    var resolucionDinamicaGlobal: Bool {
        get { resolucionDinamicaIndiceGlobal != 0 }
        set {
            // Reaplicar «encendido» no pisa el rango
            // elegido (r234-07.3), como filtroCRT.
            if newValue {
                if resolucionDinamicaIndiceGlobal == 0 {
                    resolucionDinamicaIndiceGlobal =
                        ResolucionDinamica.indicePorDefecto
                }
            } else {
                resolucionDinamicaIndiceGlobal = 0
            }
        }
    }
    var movimientoReducido: Bool = false
    var mostrarFps: Bool = true
    var carpetaSavesPropia: Bool = false
    var tema: String = "Clásico"   // Ajustes › App › Aspecto › Tema
    var kitsImportados: [String] = []

    /// Registra un kit con el mismo tope que el decode
    /// (1000): en sesión la lista crecía sin tope con
    /// cada importación y solo se recortaba al releer
    /// el estado (r38 nombrado). Fuera los más viejos.
    mutating func registrarKitImportado(_ ruta: String) {
        // Por índices (r201-07.5): contains
        // copiaba cada ruta registrada
        // (hasta 1 000) por importación
        // para compararla en el sitio.
        // Re-registrar refresca su sitio (r234-08.1):
        // sin moverlo, un kit reinstalado/reimportado
        // que era el más viejo salía por el tope al
        // registrar el siguiente, con su archivo en
        // kits/ y el aviso ya dado por bueno. La
        // importación manual ya lo movía al final
        // (removeAll + registrar); el feed no.
        // Gemela APFS también (r253-08.1):
        // registrar «kit.pnk» del feed con
        // un «Kit.pnk» manual ya en la lista
        // dejaba dos filas del mismo archivo
        // hasta el siguiente arranque.
        // La misma referencia pelada y en
        // kits/ (r256-08.3): el estado viejo
        // guarda «Kit.pnk», el feed y la
        // importación registran la ruta de
        // kits/kit.pnk y el plegado entero
        // no casaba: dos filas del mismo
        // archivo y conteo doble hasta el
        // siguiente arranque, que es cuando
        // el decode las funde. Una ruta de
        // fuera de kits/ sigue siendo otro
        // archivo aunque se llame igual.
        func claveRegistro(_ referencia: String)
            -> String {
            let componentes = referencia.split(
                separator: "/",
                omittingEmptySubsequences: true)
                .filter { $0 != "." }
            if !referencia.contains("/") {
                return plegadoAPFS(referencia)
            }
            if componentes.count >= 2,
               plegadoAPFS(String(
                   componentes[componentes.count - 2]))
                   == "kits" {
                return plegadoAPFS(String(
                    componentes[componentes.count - 1]))
            }
            return plegadoAPFS(referencia)
        }
        let plegada = claveRegistro(ruta)
        kitsImportados.removeAll {
            claveRegistro($0) == plegada
        }
        kitsImportados.append(ruta)
        if kitsImportados.count > 1000 {
            kitsImportados.removeFirst(
                kitsImportados.count - 1000)
        }
    }
    // Biblioteca
    var soloCargando: Bool = false
    var construirNocturno: Bool = false
    var ignorarPCs: Bool = false
    var directoNSP: Bool = false
    var columnasBiblioteca: Int = 3
    // Consola
    /// «Idioma del teléfono» (defecto del original) o un código
    /// de consola de `GameLanguage.CODES` (en-US, es, ja…).
    var idiomaConsola: String = "Idioma del teléfono"
    /// Fecha y hora concretas (yyyy-MM-ddTHH:mm) o «Hora real»
    /// = el reloj del teléfono (HoraConsola, TimeOfDay).
    var horaDelDiaGlobal: String = HoraConsola.relojTelefono
    // Gráficos
    var nitidezGlobal: Double = 0.25
    /// Filtro CRT global, 6 modos (FiltroCRT; defecto
    /// apagado). El Bool viejo queda como acceso compatible
    /// para el menú en el juego: encendido = modo CRT (2) si
    /// estaba apagado, apagado = 0. Una elección Bool guardada
    /// encendida se migra al leer (r249-07.1).
    var filtroCRTModo: Int = 0
    var filtroCRT: Bool {
        get { filtroCRTModo != 0 }
        set {
            if newValue {
                if filtroCRTModo == 0 { filtroCRTModo = 2 }
            } else {
                filtroCRTModo = 0
            }
        }
    }
    var filtroCRTCompanion: Bool = false
    var generacionFotogramasGlobal: Bool = false
    var nucleosRapidosGlobal: Bool = false
    var aprenderShaders: Bool = true
    var overlay: String = "Completo"
    /// Líneas de la píldora Personalizado (r72: no
    /// tenía interruptores y enseñaba lo de Completo).
    var overlayGrafico: Bool = true
    var overlayBajo1: Bool = true
    var overlayTermico: Bool = true
    var overlayBateria: Bool = true
    var overlayRAM: Bool = true
    var lineasOverlayPersonalizadas: [Bool] {
        [overlayGrafico, overlayBajo1, overlayTermico,
         overlayBateria, overlayRAM]
    }
    // Controles
    var panelEnJuego: Bool = true
    var botonMenuRapido: String = "Ambos (como el original)"
    // Pantallas
    var companionJuntoAlJuego: Bool = false
    /// Igualar el brillo del panel companion al de la
    /// pantalla principal (Match main screen brightness
    /// del original): en el iPhone el panel comparte la
    /// pantalla del juego y su brillo (r240, r238 02-7);
    /// se guarda para paridad.
    var igualarBrilloCompanion: Bool = false
    var rotacionPantalla: String = "Horizontal"
    var pantallaEncendidaPreparando: Bool = true
    var juegoSinCompanion: String = "Estadísticas en vivo"
    // Usuarios
    var amiiboGlobal: Bool = false
    // App
    var vistaInicio: String = "Cuadrícula"
    var temaFondoPersonalizado: String = "Carbón"
    var temaAcentoPersonalizado: String = "Cian"
    /// Invierno (Winter) es el tema limitado del original: no
    /// sale en la lista hasta que un archivo lo desbloquea
    /// (ThemeUnlock) y sin desbloqueo una elección guardada
    /// lee como Clásico (Themes.current).
    var temaInviernoDesbloqueado: Bool = false
    /// Fondo de color del tema personalizado (CustomTheme
    /// COLOURS, por nombre en español) y su atenuación hacia
    /// el fondo elegido (0...0,95; nunca menos de la mínima
    /// para que el texto tranquilo se lea, Shade.least).
    var temaColorPersonalizado: String = "Pizarra"
    var temaAtenuacionPersonalizado: Double = 0
    var vibracionApp: Bool = true
    var sonidosMenu: Bool = false
    var avisosEmergentes: Bool = true
    var avisosEnJuegos: String = "Centro arriba"
    var tiempoAviso: Double = 3
    var tamanoAviso: String = "Normal"
    var avisosALaVez: Int = 4
    var sonidoAviso: Bool = true
    var pestanaMods: Bool = true
    var actualizacionesBeta: Bool = false
    /// Cuenta e informes del original (Report updates):
    /// avisos de tus informes con comprobación diaria
    /// opcional y envío apagado por defecto. Se guardan;
    /// sin la pieza de cuenta aún no comprueban ni
    /// envían nada y la sección lo declara.
    var avisosInformes: Bool = false
    var envioInformes: Bool = false
    var experienciaSuave: Bool = true
    var pantallaInicio: String = "Biblioteca"
    /// Experiencia suave (SmoothItems): con el interruptor
    /// encendido, cada parte elegida quita lo suyo. Las tres
    /// vienen elegidas, como el original: pantalla de inicio
    /// sin líneas de registro, sin aviso de preparación de
    /// gráficos y sin aviso del driver. Los campos viejos
    /// `aviso…` (true = mostrar el aviso) quedan como acceso
    /// compatible invertido; una elección guardada de la
    /// versión anterior no se migra (pasa a elegida, el
    /// defecto del original).
    var suavePantallaInicio: Bool = true
    var suavePreparandoGraficos: Bool = true
    var suaveDriverGraficos: Bool = true
    var avisoGraficosPreparando: Bool {
        get { !suavePreparandoGraficos }
        set { suavePreparandoGraficos = !newValue }
    }
    var avisoDriverGraficos: Bool {
        get { !suaveDriverGraficos }
        set { suaveDriverGraficos = !newValue }
    }
    /// ¿La Experiencia suave quita esta parte? (Smooth.hides:
    /// interruptor encendido y parte elegida.)
    func suaveOculta(pantallaInicio: Bool = false,
                     preparando: Bool = false,
                     driver: Bool = false) -> Bool {
        guard experienciaSuave else { return false }
        if pantallaInicio { return suavePantallaInicio }
        if preparando { return suavePreparandoGraficos }
        if driver { return suaveDriverGraficos }
        return false
    }
    var sonidoOtrasApps: Bool = false
    /// Última pestaña del menú rápido mostrada, por nombre: el
    /// menú abre en ella, como el original (ModsTab.lastTab).
    var ultimaPestanaEnJuego: String = "Peanuts"
    // Desarrollador
    var vistaDesarrollador: Bool = false
    var mostrarOpcionesDesarrollador: Bool = false
    /// Interruptores avanzados globales (clave DM_* → valor; ausente = Auto).
    var interruptoresGlobales: [String: String] = [:]
    // Menú rápido: Pantalla y Ajustes del menú
    var formaPantalla: String = "Ajustar"
    var tamanoPantalla: Double = 1.0
    var posicionPantalla: String = "Centro"
    var tamanoMenu: String = "Normal"
    var textoMenu: String = "Normal"
    var menuAbreComo: String = "Dos menús"
    var empezarPausado: Bool = false

    init() {}

    // Claves de solo lectura para migrar el estado
    // anterior (r249-07.1/07.2), como en AjustesJuego:
    // si se guardaran otra vez, la clave vieja
    // resucitaría al borrar la elección nueva.
    private enum ClavesAnteriores: String, CodingKey,
        CaseIterable {
        case modoConsolaGlobal, resolucionDinamicaGlobal
        case filtroCRT
    }

    // r283 (06-1): las mismas claves que sintetizaba el
    // compilador (solo almacenadas), enumerables para la
    // guardia de abajo; codificar no cambia.
    private enum CodingKeys: String, CodingKey,
        CaseIterable {
        case modoConsolaGlobalEleccion, escalaResolucionGlobal
        case reescaladorGlobal, limiteFpsGlobal
        case limiteFpsGlobalFijado
        case resolucionDinamicaIndiceGlobal
        case movimientoReducido, mostrarFps
        case carpetaSavesPropia, tema, kitsImportados
        case soloCargando, construirNocturno, ignorarPCs
        case directoNSP, columnasBiblioteca, idiomaConsola
        case horaDelDiaGlobal, nitidezGlobal, filtroCRTModo
        case filtroCRTCompanion
        case generacionFotogramasGlobal
        case nucleosRapidosGlobal, aprenderShaders, overlay
        case overlayGrafico, overlayBajo1, overlayTermico
        case overlayBateria, overlayRAM, panelEnJuego
        case botonMenuRapido, companionJuntoAlJuego
        case igualarBrilloCompanion, rotacionPantalla
        case pantallaEncendidaPreparando, juegoSinCompanion
        case amiiboGlobal, vistaInicio
        case temaFondoPersonalizado, temaAcentoPersonalizado
        case temaInviernoDesbloqueado
        case temaColorPersonalizado
        case temaAtenuacionPersonalizado, vibracionApp
        case sonidosMenu, avisosEmergentes, avisosEnJuegos
        case tiempoAviso, tamanoAviso, avisosALaVez
        case sonidoAviso, pestanaMods
        case actualizacionesBeta, avisosInformes
        case envioInformes, experienciaSuave, pantallaInicio
        case suavePantallaInicio, suavePreparandoGraficos
        case suaveDriverGraficos, sonidoOtrasApps
        case ultimaPestanaEnJuego, vistaDesarrollador
        case mostrarOpcionesDesarrollador
        case interruptoresGlobales, formaPantalla
        case tamanoPantalla, posicionPantalla, tamanoMenu
        case textoMenu, menuAbreComo, empezarPausado
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let anteriores = try decoder.container(
            keyedBy: ClavesAnteriores.self)
        // r283 (06-1): ajustes presente pero sin ninguna
        // clave conocida ni anterior ({}, o de una
        // versión que las renombró) no es un ajuste viejo
        // —el viejo omite la clave entera o trae las
        // anteriores—: decodificaba a defectos, el
        // principal ganaba al .bak bueno y al guardar lo
        // pisaba, como la superficie de r262 (06-4).
        // Lanza, y EstadoGuardado lo manda al .bak.
        guard CodingKeys.allCases.contains(where: {
                  c.contains($0)
                      && !((try? c.decodeNil(forKey: $0))
                           ?? false)
              }) || ClavesAnteriores.allCases.contains(
                  where: {
                      anteriores.contains($0)
                          && !((try? anteriores.decodeNil(
                              forKey: $0)) ?? false)
                  }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "ajustes sin claves"))
        }
        // Migración del modo global viejo (r249-07.1):
        // «Portátil» era la desviación expresa y se
        // perdía; «Sobremesa» era el defecto de todos
        // y pasa a sin elección (manda cada juego),
        // no a fijar sobremesa en todos.
        if c.contains(.modoConsolaGlobalEleccion) {
            modoConsolaGlobalEleccion = enumValido(
                c.decodeTolerante(
                    String.self,
                    forKey: .modoConsolaGlobalEleccion))
        } else {
            let modoViejo: AjustesJuego.ModoConsola? =
                enumValido(anteriores.decodeTolerante(
                    String.self,
                    forKey: .modoConsolaGlobal))
            modoConsolaGlobalEleccion =
                modoViejo == .portatil ? .portatil : nil
        }
        escalaResolucionGlobal = EscalaResolucion.ajustada(c.decodeTolerante(Double.self, forKey: .escalaResolucionGlobal) ?? 1.0)
        reescaladorGlobal = enumValido(
            c.decodeTolerante(String.self, forKey: .reescaladorGlobal)) ?? .metalFX
        // Un 60 guardado era el defecto forzado de la
        // versión anterior (o una elección indistinguible):
        // pasa a Predeterminado, como el original. 40/45/
        // 90/120 globales tampoco existen en el original:
        // pasan a Predeterminado y siguen disponibles por
        // juego. 0/15/20/30 eran elecciones reales.
        limiteFpsGlobalFijado = c.decodeTolerante(
            Bool.self, forKey: .limiteFpsGlobalFijado) ?? false
        let limiteGuardado = c.decodeTolerante(
            Int.self, forKey: .limiteFpsGlobal)
        limiteFpsGlobal = limiteGuardado.flatMap {
            switch $0 {
            case 0, 15, 20, 30:
                return $0
            case 60 where limiteFpsGlobalFijado:
                return $0
            default: return nil
            }
        }
        // Migración del Bool global viejo
        // (r249-07.2): apagado expreso volvía al
        // defecto encendido (40 % a 100 %) al no
        // leer la clave vieja. Encendido es ese
        // mismo defecto y apagado es el índice 0,
        // como el acceso compatible; la clave
        // nueva manda si está.
        if c.contains(.resolucionDinamicaIndiceGlobal) {
            resolucionDinamicaIndiceGlobal =
                ResolucionDinamica.valido(
                    c.decodeTolerante(
                        Int.self,
                        forKey: .resolucionDinamicaIndiceGlobal)
                        ?? ResolucionDinamica.indicePorDefecto)
        } else if let dinamicaVieja = anteriores
            .decodeTolerante(
                Bool.self,
                forKey: .resolucionDinamicaGlobal) {
            resolucionDinamicaIndiceGlobal = dinamicaVieja
                ? ResolucionDinamica.indicePorDefecto : 0
        } else {
            resolucionDinamicaIndiceGlobal =
                ResolucionDinamica.indicePorDefecto
        }
        movimientoReducido = c.decodeTolerante(Bool.self, forKey: .movimientoReducido) ?? false
        mostrarFps = c.decodeTolerante(Bool.self, forKey: .mostrarFps) ?? true
        carpetaSavesPropia = c.decodeTolerante(Bool.self, forKey: .carpetaSavesPropia) ?? false
        // A la lista canónica (r224-07.2):
        // «personalizado»/«negro» en otra
        // caja no casaban en TemaPeanuts y
        // leían como Clásico con el picker
        // sin selección; un nombre ajeno
        // también leía Clásico. Invierno
        // entra en la lista y el efectivo
        // sigue exigiéndolo desbloqueado.
        tema = opcionValida(
            textoAcotado(
                c.decodeTolerante(String.self, forKey: .tema)
                    ?? "Clásico", maximo: 64),
            en: TemaPeanuts.nombresEnOrden(
                inviernoDesbloqueado: true),
            defecto: "Clásico")
        // Los últimos 1 000, como al
        // registrar (r261-08.2): el orden
        // guardado es de registro (el
        // reciente al final y al
        // re-registrar se mueve ahí), pero
        // el tope se quedaba con los
        // primeros: una lista restaurada
        // de más de 1 000 enseñaba y
        // aplicaba los viejos y tiraba los
        // kits recién importados, y un
        // duplicado conservaba su forma y
        // posición antiguas. Desde el
        // final y al revés: misma lista
        // que dejaría registrar en orden.
        kitsImportados = Array(primerosUnicos(
            Array(c.decodeListaTolerante(
                String.self, forKey: .kitsImportados)
                .reversed()),
            maximo: 1000,
            // Gemelas APFS (r253-08.1):
            // «Kit.pnk» y «kit.pnk» (o café
            // NFC/NFD) son el mismo archivo
            // en kits/ y quedaban como dos
            // filas del mismo kit, contra el
            // quitar/importar, que ya las
            // tratan como una sola referencia.
            // La última forma y posición
            // mandan, como al re-registrar.
            claveUnicidad: plegadoAPFS) { ruta in
                // El registro guardaba la ruta
                // absoluta del contenedor
                // (r220-08.1): al restaurar o
                // reinstalar en LiveContainer el
                // prefijo cambia y el kit, que
                // sigue en kits/ del contenedor
                // nuevo, contaba como ausente y
                // el constructor no lo elegía.
                // Los de kits/ se quedan con el
                // nombre pelado, que existe/
                // constructor ya resuelven contra
                // el soporte de hoy; una ruta de
                // fuera de kits/ no se toca.
                var valor = ruta
                if ruta.utf8.prefix(4097).count <= 4096 {
                    // La misma referencia en otra
                    // forma (r223-08.2): «KITS/…»,
                    // «kits//…», «./kits/…» o con
                    // barra final no casaban con
                    // «/kits/» exacto y quedaban
                    // colgando tras restaurar,
                    // aunque el kit sigue en kits/.
                    // Por componentes: el penúltimo
                    // es kits en cualquier caja
                    // ASCII y el último, el nombre.
                    let componentes = ruta.split(
                        separator: "/",
                        omittingEmptySubsequences: true)
                        .filter { $0 != "." }
                    // Plegado APFS también aquí
                    // (r224-08.3): «kitſ/…» es la
                    // misma carpeta kits/ y
                    // quedaba colgando tras
                    // restaurar.
                    if componentes.count >= 2,
                       plegadoAPFS(
                           String(componentes[
                               componentes.count - 2]))
                           == "kits" {
                        let nombre = componentes[
                            componentes.count - 1]
                        if nombre != ".." {
                            valor = String(nombre)
                        }
                    }
                }
                let acotado = textoAcotado(
                    valor, maximo: 512)
                // «.», «..» y «/» no son un kit
                // (r233-08.1): el vacío ya salía,
                // pero esas rutas quedaban como
                // fila fantasma «..»/«/» en la
                // lista, sin archivo que el
                // constructor pudiera elegir.
                let ultimo = acotado.split(
                    separator: "/").last
                // Solo espacios tampoco es un
                // kit (r260-08.2): «   » o
                // «kits/   » quedaban como fila
                // fantasma en blanco, contra
                // r233-08.1.
                return acotado.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                        .isEmpty
                    || ultimo == nil
                    || ultimo == "."
                    || ultimo == ".."
                    || ultimo?.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                        .isEmpty == true
                    ? nil : acotado
            }.reversed())
        soloCargando = c.decodeTolerante(Bool.self, forKey: .soloCargando) ?? false
        construirNocturno = c.decodeTolerante(Bool.self, forKey: .construirNocturno) ?? false
        ignorarPCs = c.decodeTolerante(Bool.self, forKey: .ignorarPCs) ?? false
        directoNSP = c.decodeTolerante(Bool.self, forKey: .directoNSP) ?? false
        columnasBiblioteca = min(6, max(2, c.decodeTolerante(Int.self, forKey: .columnasBiblioteca) ?? 3))
        // Nombres de la versión anterior → código de consola.
        let idiomaGuardado = c.decodeTolerante(String.self, forKey: .idiomaConsola)
            ?? "Idioma del teléfono"
        // Por switch (r190-07.6): el
        // diccionario literal se construía
        // y hasheaba el valor guardado
        // entero (de megas en un estado
        // artesanal) en cada arranque.
        // Mismo migrado.
        let idiomaMigrado: String
        // Nombre viejo en otra caja ASCII también
        // migra (r226-07.6), como el código de abajo
        // ya canonizaba: «español» caía al defecto.
        // Y con blanco en los bordes (r259-07.2):
        // « español » no migraba y opcionValida
        // ya no lo reconoce como código.
        switch idiomaGuardado.utf8.prefix(65).count <= 64
            ? minusculasASCII(
                recorteBlancoC(idiomaGuardado))
            : idiomaGuardado {
        case "español": idiomaMigrado = "es"
        case "español (latinoamérica)":
            idiomaMigrado = "es-419"
        case "inglés": idiomaMigrado = "en-US"
        case "francés": idiomaMigrado = "fr"
        case "alemán": idiomaMigrado = "de"
        case "italiano": idiomaMigrado = "it"
        case "portugués": idiomaMigrado = "pt"
        case "japonés": idiomaMigrado = "ja"
        default: idiomaMigrado = idiomaGuardado
        }
        // Un código que el picker no ofrece lo dejaba en
        // blanco y viajaba crudo como DM_LANG.
        // Con guión bajo es el mismo código
        // (r263-07.2), como por juego.
        let idiomaCanonico = idiomaMigrado.utf8
            .contains(95)
            && !idiomaMigrado.utf8.contains(32)
            ? idiomaMigrado.replacingOccurrences(
                of: "_", with: "-") : idiomaMigrado
        idiomaConsola = opcionValida(
            idiomaCanonico,
            en: IdiomasConsola.codigosConTelefono,
            defecto: "Idioma del teléfono")
        // Presets de la versión anterior (Mañana, Noche…): el
        // original solo guarda una fecha concreta o el reloj
        // del teléfono; un preset pasa a «Hora real».
        // Con blanco en los bordes igual
        // (r260-07.2): el lector C de
        // DM_TIME recorta espacio/tab/CR/LF
        // (time_env_view) y « 2026-… »
        // guardada se perdía aquí y volvía
        // el reloj del teléfono.
        let horaGuardada = recorteBlancoC(
            c.decodeTolerante(String.self, forKey: .horaDelDiaGlobal)
                ?? HoraConsola.relojTelefono)
        horaDelDiaGlobal = HoraConsola.esConcreta(horaGuardada)
            ? horaGuardada : HoraConsola.relojTelefono
        nitidezGlobal = Nitidez.ajustada(c.decodeTolerante(Double.self, forKey: .nitidezGlobal) ?? 0.25)
        // Migración del Bool viejo (r249-07.1):
        // encendido era la desviación expresa y
        // volvía a apagado; encendido es el modo
        // CRT (2), como el acceso compatible, y
        // apagado el 0. La clave nueva manda.
        if c.contains(.filtroCRTModo) {
            filtroCRTModo = FiltroCRT.valido(
                c.decodeTolerante(
                    Int.self, forKey: .filtroCRTModo) ?? 0)
        } else {
            filtroCRTModo = anteriores.decodeTolerante(
                Bool.self, forKey: .filtroCRT) == true
                ? 2 : 0
        }
        filtroCRTCompanion = c.decodeTolerante(Bool.self, forKey: .filtroCRTCompanion) ?? false
        generacionFotogramasGlobal = c.decodeTolerante(Bool.self, forKey: .generacionFotogramasGlobal) ?? false
        nucleosRapidosGlobal = c.decodeTolerante(Bool.self, forKey: .nucleosRapidosGlobal) ?? false
        aprenderShaders = c.decodeTolerante(Bool.self, forKey: .aprenderShaders) ?? true
        overlay = opcionValida(
            c.decodeTolerante(String.self, forKey: .overlay)
                ?? "Completo",
            en: OverlaySuperficie.presets, defecto: "Completo")
        overlayGrafico = c.decodeTolerante(Bool.self, forKey: .overlayGrafico) ?? true
        overlayBajo1 = c.decodeTolerante(Bool.self, forKey: .overlayBajo1) ?? true
        overlayTermico = c.decodeTolerante(Bool.self, forKey: .overlayTermico) ?? true
        overlayBateria = c.decodeTolerante(Bool.self, forKey: .overlayBateria) ?? true
        overlayRAM = c.decodeTolerante(Bool.self, forKey: .overlayRAM) ?? true
        panelEnJuego = c.decodeTolerante(Bool.self, forKey: .panelEnJuego) ?? true
        let botonGuardado = c.decodeTolerante(String.self, forKey: .botonMenuRapido) ?? "Ambos (como el original)"
        // Opciones inventadas de la versión anterior -> el defecto
        // del original; «Home del mando» es «Inicio del mando».
        // Por switch (r191-07.8), como
        // el modo de arriba.
        // En otra caja ASCII, misma elección
        // (r226-07.4): «apagado» restaurado volvía
        // a «Ambos» y el picker en el juego, que va
        // directo al campo, ni lo enseñaba elegido.
        switch opcionValida(
            botonGuardado,
            en: ["Home del mando", "Inicio del mando",
                 "− y + mantenidos",
                 "Ambos (como el original)", "Apagado"],
            defecto: "Ambos (como el original)") {
        case "Home del mando", "Inicio del mando":
            botonMenuRapido = "Inicio del mando"
        case let canonico:
            botonMenuRapido = canonico
        }
        companionJuntoAlJuego = c.decodeTolerante(Bool.self, forKey: .companionJuntoAlJuego) ?? false
        igualarBrilloCompanion = c.decodeTolerante(Bool.self, forKey: .igualarBrilloCompanion) ?? false
        // «Vertical» era de la versión anterior; el original
        // solo tiene horizontales y automática (ROTATION_NAMES).
        let rotacionGuardada = c.decodeTolerante(String.self, forKey: .rotacionPantalla)
            ?? "Horizontal"
        rotacionPantalla = opcionValida(
            // « vertical » también es la
            // vieja (r259-07.2); el tope por
            // prefijo sigue sin copiar megas.
            (rotacionGuardada.utf8.prefix(65)
                    .count <= 64
                && minusculasASCII(
                    recorteBlancoC(rotacionGuardada))
                    == "vertical")
                ? "Horizontal" : rotacionGuardada,
            en: ["Horizontal", "Horizontal fija",
                 "Horizontal invertida fija", "Automática"],
            defecto: "Horizontal")
        pantallaEncendidaPreparando = c.decodeTolerante(Bool.self, forKey: .pantallaEncendidaPreparando) ?? true
        juegoSinCompanion = opcionValida(
            c.decodeTolerante(String.self, forKey: .juegoSinCompanion)
                ?? "Estadísticas en vivo",
            en: ["Estadísticas en vivo", "Carátula", "Nada"],
            defecto: "Estadísticas en vivo")
        amiiboGlobal = c.decodeTolerante(Bool.self, forKey: .amiiboGlobal) ?? false
        vistaInicio = opcionValida(
            c.decodeTolerante(String.self, forKey: .vistaInicio)
                ?? "Cuadrícula",
            en: ["Cuadrícula", "Fila", "Compacta", "Carrusel",
                 "Carátulas"],
            defecto: "Cuadrícula")
        temaFondoPersonalizado = opcionValida(
            c.decodeTolerante(String.self,
                              forKey: .temaFondoPersonalizado)
                ?? "Carbón",
            en: TemaPeanuts.fondosPersonalizados, defecto: "Carbón")
        temaAcentoPersonalizado = opcionValida(
            c.decodeTolerante(String.self,
                              forKey: .temaAcentoPersonalizado)
                ?? "Cian",
            en: TemaPeanuts.acentosPersonalizados, defecto: "Cian")
        temaInviernoDesbloqueado = c.decodeTolerante(Bool.self, forKey: .temaInviernoDesbloqueado) ?? false
        temaColorPersonalizado = opcionValida(
            c.decodeTolerante(String.self,
                              forKey: .temaColorPersonalizado)
                ?? "Pizarra",
            en: TemaPeanuts.nombresColoresPersonalizados,
            defecto: "Pizarra")
        temaAtenuacionPersonalizado = min(0.95, max(0,
            c.decodeTolerante(Double.self, forKey: .temaAtenuacionPersonalizado) ?? 0))
        vibracionApp = c.decodeTolerante(Bool.self, forKey: .vibracionApp) ?? true
        sonidosMenu = c.decodeTolerante(Bool.self, forKey: .sonidosMenu) ?? false
        avisosEmergentes = c.decodeTolerante(Bool.self, forKey: .avisosEmergentes) ?? true
        // Lugares de la versión anterior → los 6 del original.
        let lugarGuardado = c.decodeTolerante(String.self, forKey: .avisosEnJuegos)
            ?? "Centro arriba"
        // Por switch (r190-07.6), como el
        // idioma: sin diccionario literal
        // ni hash del valor guardado.
        let lugarMigrado: String
        // Con blanco en los bordes igual
        // (r259-07.2), como el idioma.
        switch lugarGuardado.utf8.prefix(65).count <= 64
            ? minusculasASCII(
                recorteBlancoC(lugarGuardado))
            : lugarGuardado {
        case "arriba": lugarMigrado = "Centro arriba"
        case "abajo": lugarMigrado = "Centro abajo"
        case "izquierda":
            lugarMigrado = "Arriba a la izquierda"
        case "derecha":
            lugarMigrado = "Arriba a la derecha"
        default: lugarMigrado = lugarGuardado
        }
        avisosEnJuegos = opcionValida(
            lugarMigrado,
            en: ["Centro arriba", "Arriba a la izquierda",
                 "Arriba a la derecha", "Abajo a la izquierda",
                 "Centro abajo", "Abajo a la derecha"],
            defecto: "Centro arriba")
        // Tiempos del original (Popups.TIMES): 2, 3, 5 u 8 s;
        // un valor del deslizador viejo se acerca al más cercano.
        let tiempoGuardado = c.decodeTolerante(Double.self, forKey: .tiempoAviso) ?? 3
        // NaN/infinito guardado (r150-07.8): las
        // distancias NaN/infinitas no desbancaban
        // a nadie y el min daba 2 (el primero) en
        // vez del defecto 3 o del extremo cercano.
        tiempoAviso = tiempoGuardado.isNaN ? 3
            : tiempoGuardado == .infinity ? 8
            : tiempoGuardado == -.infinity ? 2
            : [2.0, 3.0, 5.0, 8.0].min {
                abs($0 - tiempoGuardado)
                    < abs($1 - tiempoGuardado)
            } ?? 3
        tamanoAviso = opcionValida(
            c.decodeTolerante(String.self, forKey: .tamanoAviso)
                ?? "Normal",
            en: ["Pequeño", "Normal", "Grande"], defecto: "Normal")
        // A la vez, como el original (Popups.AT_ONCE): hasta
        // cuatro, hasta dos o de uno en uno.
        let aLaVezGuardado = c.decodeTolerante(Int.self, forKey: .avisosALaVez) ?? 4
        avisosALaVez = aLaVezGuardado >= 4 ? 4
            : aLaVezGuardado >= 2 ? 2 : 1
        sonidoAviso = c.decodeTolerante(Bool.self, forKey: .sonidoAviso) ?? true
        pestanaMods = c.decodeTolerante(Bool.self, forKey: .pestanaMods) ?? true
        actualizacionesBeta = c.decodeTolerante(Bool.self, forKey: .actualizacionesBeta) ?? false
        avisosInformes = c.decodeTolerante(Bool.self, forKey: .avisosInformes) ?? false
        envioInformes = c.decodeTolerante(Bool.self, forKey: .envioInformes) ?? false
        experienciaSuave = c.decodeTolerante(Bool.self, forKey: .experienciaSuave) ?? true
        let pantallaGuardada = c.decodeTolerante(String.self, forKey: .pantallaInicio) ?? "Biblioteca"
        // «Continuar» no era una pantalla: leía como Biblioteca.
        // «importar» en otra caja sí es Importar
        // (r226-07.5), como la vista de inicio.
        pantallaInicio = opcionValida(
            pantallaGuardada,
            en: ["Biblioteca", "Importar"],
            defecto: "Biblioteca")
        suavePantallaInicio = c.decodeTolerante(Bool.self, forKey: .suavePantallaInicio) ?? true
        suavePreparandoGraficos = c.decodeTolerante(Bool.self, forKey: .suavePreparandoGraficos) ?? true
        suaveDriverGraficos = c.decodeTolerante(Bool.self, forKey: .suaveDriverGraficos) ?? true
        sonidoOtrasApps = c.decodeTolerante(Bool.self, forKey: .sonidoOtrasApps) ?? false
        ultimaPestanaEnJuego = opcionValida(
            c.decodeTolerante(String.self,
                              forKey: .ultimaPestanaEnJuego)
                ?? "Peanuts",
            en: ["Peanuts", "Rendimiento", "Pantalla", "Trucos",
                 "Mods", "amiibo", "Jugadores", "Controles",
                 "Ajustes del menú"],
            defecto: "Peanuts")
        vistaDesarrollador = c.decodeTolerante(Bool.self, forKey: .vistaDesarrollador) ?? false
        mostrarOpcionesDesarrollador = c.decodeTolerante(Bool.self, forKey: .mostrarOpcionesDesarrollador) ?? false
        interruptoresGlobales = diccionarioAcotado(
            c.decodeDiccionarioTolerante(
                forKey: .interruptoresGlobales),
            prioritarias: CatalogoInterruptores.nombres)
        formaPantalla = opcionValida(
            c.decodeTolerante(String.self, forKey: .formaPantalla)
                ?? "Ajustar",
            en: ["Ajustar", "Estirar", "Rellenar"],
            defecto: "Ajustar")
        tamanoPantalla = TamanoImagen.normalizado(c.decodeTolerante(
            Double.self, forKey: .tamanoPantalla) ?? 1.0)
        posicionPantalla = opcionValida(
            c.decodeTolerante(String.self, forKey: .posicionPantalla)
                ?? "Centro",
            en: ["Centro", "Arriba", "Abajo"], defecto: "Centro")
        tamanoMenu = opcionValida(
            c.decodeTolerante(String.self, forKey: .tamanoMenu)
                ?? "Normal",
            en: ["Pequeño", "Normal", "Grande"], defecto: "Normal")
        textoMenu = opcionValida(
            c.decodeTolerante(String.self, forKey: .textoMenu)
                ?? "Normal",
            en: ["Pequeño", "Normal", "Grande"], defecto: "Normal")
        menuAbreComo = opcionValida(
            c.decodeTolerante(String.self, forKey: .menuAbreComo)
                ?? "Dos menús",
            en: ["Dos menús", "Un menú a la derecha"],
            defecto: "Dos menús")
        empezarPausado = c.decodeTolerante(Bool.self, forKey: .empezarPausado) ?? false
    }
}

/// Entrada de la biblioteca: un juego ENCONTRADO en la carpeta del jugador,
/// cruzado con el catálogo de perfiles. Sin carpeta o sin juegos la
/// biblioteca está vacía, como el original; el catálogo completo vive en
/// Acerca de › Juegos, no como juegos fingidos en la biblioteca.
struct JuegoBiblioteca: Codable, Identifiable, Equatable {
    var catalogo: JuegoCatalogo
    var tienePerfil: Bool = true
    var estado: EstadoJuego = .importado
    var ajustes = AjustesJuego()
    var tiempoJugadoSegundos: Int = 0
    /// Cuánto duró la última sesión (PlayLedger.lastRun): se
    /// sella en cada guardado de TiempoJugado, así queda
    /// aunque el proceso muera con el juego.
    var ultimaSesionSegundos: Int = 0
    var ultimoJugado: Date? = nil
    var fechaAnadido: Date = Date()
    var archivos: [ArchivoJuego] = []
    var versionDetectada: String? = nil
    var rutaCaratulaRelativa: String? = nil
    var id: String { catalogo.titleID }

    /// Filtro «Listos» de la biblioteca del original.
    var estaListo: Bool { estado == .listo }
    /// Filtro «Falta construir» (Build needed): todo lo que aún no está listo,
    /// incluido lo que se está construyendo y la versión no probada.
    var faltaConstruir: Bool { estado != .listo }
    /// Texto de estado de la tarjeta, como en el original.
    var textoEstado: String {
        switch estado {
        case .listo: return "Listo"
        case .construyendo: return "Construyendo…"
        case .error: return "Error al construir"
        case .versionNoProbada: return "Versión no probada"
        case .sinImportar, .importado: return "Falta construir"
        }
    }
    /// Subtítulo de la tarjeta: versión encontrada frente a la del perfil.
    var textoVersion: String {
        if !tienePerfil { return "Sin perfil en esta versión" }
        if let detectada = versionDetectada,
           estado != .versionNoProbada {
            // Sin montar el perfil
            // (r183-07.5): textoVersiones-
            // Pantalla unía hasta 64
            // versiones por tarjeta y
            // render aunque con versión
            // detectada y sin «no probada»
            // no se enseña. Mismo texto.
            return "Versión \(detectada)"
        }
        // Sin versión de pantalla registrada (p. ej. Untitled
        // Goose Game): no se enseña un «con perfil: » vacío.
        let perfil = catalogo.textoVersionesPantalla ?? ""
        if let detectada = versionDetectada {
            return !perfil.isEmpty
                ? "Tu copia: \(detectada) · con perfil: \(perfil)"
                : "Versión \(detectada)"
        }
        return perfil.isEmpty
            ? "Sin versión con perfil registrada"
            : "Versión con perfil: \(perfil)"
    }
    /// Versión con perfil para filas y registros, sin vacío.
    var textoVersionPerfil: String {
        catalogo.textoVersionesPantalla ?? "Sin registrar"
    }
    // Por índices (r200-07.2): first/filter copiaban
    // cada ArchivoJuego (hasta 4 096, cuatro cadenas)
    // para leer su tipo; la copia solo es la que
    // vuelve. Mismos primeros y mismos DLC en orden.
    var archivoBase: ArchivoJuego? {
        for indice in archivos.indices
        where archivos[indice].tipo == .base
            || archivos[indice].tipo == .carpeta {
            return archivos[indice]
        }
        return nil
    }
    var archivoActualizacion: ArchivoJuego? {
        for indice in archivos.indices
        where archivos[indice].tipo == .actualizacion {
            return archivos[indice]
        }
        return nil
    }
    var archivoConstruido: ArchivoJuego? {
        for indice in archivos.indices
        where archivos[indice].tipo == .construido {
            return archivos[indice]
        }
        return nil
    }
    var archivosDLC: [ArchivoJuego] {
        var salida: [ArchivoJuego] = []
        for indice in archivos.indices
        where archivos[indice].tipo == .dlc {
            salida.append(archivos[indice])
        }
        return salida
    }

    init(catalogo: JuegoCatalogo) { self.catalogo = catalogo }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        catalogo = try c.decode(JuegoCatalogo.self, forKey: .catalogo)
        tienePerfil = c.decodeTolerante(Bool.self, forKey: .tienePerfil) ?? true
        estado = enumValido(
            c.decodeTolerante(String.self, forKey: .estado)) ?? .importado
        ajustes = c.decodeTolerante(AjustesJuego.self, forKey: .ajustes) ?? AjustesJuego()
        // Tope de 100 años: un valor guardado enorme
        // desbordaba al sumar la sesión o el total de Ajustes
        // y crasheaba cada 15 s de juego.
        tiempoJugadoSegundos = min(3_155_760_000, max(0,
            c.decodeTolerante(Int.self, forKey: .tiempoJugadoSegundos) ?? 0))
        ultimaSesionSegundos = min(3_155_760_000, max(0,
            c.decodeTolerante(Int.self, forKey: .ultimaSesionSegundos) ?? 0))
        // Epoch o antes es nunca (r227-07.4): el suelo
        // de fechaAcotada lo volvía «última vez» de
        // 1970 y quitaba el «Nuevo», como fechaAnadido
        // de r220-07.3 ya trataba su centinela.
        ultimoJugado = c.decodeTolerante(
            Date.self, forKey: .ultimoJugado)
            .flatMap { $0.timeIntervalSince1970 > 0
                ? fechaAcotada($0) : nil }
        // Sin fecha guardada es desconocida, no hoy:
        // HomeOrder.isNew dice que added 0 no es nuevo
        // y con Date() una entrada vieja sin fecha
        // salía «Nuevo» 14 días y primera en recientes;
        // el escaneo la rellena con la del archivo
        // (firstSeen) al verla (r71).
        // El centinela sobrevive al guardado
        // (r220-07.3): distantPast se codifica y al
        // releerlo el suelo de 1970 de fechaAcotada
        // (r219-07.6) lo volvía una fecha real de
        // 1970, y el escaneo ya no lo rellenaba
        // porque su marca es == .distantPast.
        // Ninguna fecha real de la app es de 1970 o
        // antes: eso es «desconocida».
        fechaAnadido = c.decodeTolerante(
            Date.self, forKey: .fechaAnadido)
            .flatMap { $0.timeIntervalSince1970 > 0
                ? fechaAcotada($0) : nil }
            ?? .distantPast
        // Sin repetidos ni rutas vacías (una ruta que no
        // pasó rutaRelativaSegura no es un archivo y su
        // id "" pisaba filas), y dedup antes de recortar:
        // repetidos al principio empujaban archivos
        // reales fuera del tope (r32).
        // Parando al tope (r148-07.4): dedup de
        // las 100 000 filas para quedarse con
        // 4 096; primeros únicos en orden, igual.
        archivos = {
            var vistos: Set<String> = []
            var salida: [ArchivoJuego] = []
            // Por índices (r200-07.4): el for copiaba
            // cada archivo decodificado (hasta
            // 100 000 filas) para leer su ruta; la
            // copia solo entra si es nueva y cabe.
            let archivosCrudos = c.decodeListaTolerante(
                ArchivoJuego.self, forKey: .archivos)
            for indiceArchivo in archivosCrudos.indices {
                if salida.count >= 4096 { break }
                guard !archivosCrudos[indiceArchivo]
                          .rutaRelativa.isEmpty,
                      vistos.insert(
                        archivosCrudos[indiceArchivo]
                            .rutaRelativa).inserted
                else { continue }
                salida.append(
                    archivosCrudos[indiceArchivo])
            }
            return salida
        }()
        // Vacía es no detectada (r227-07.1), como la
        // del archivo.
        versionDetectada = c.decodeTolerante(
            String.self, forKey: .versionDetectada)
            .map { textoSeguroAcotado($0, maximo: 64) }
            .flatMap { $0.isEmpty ? nil : $0 }
        // Tope y una sola validación (r146-07.4),
        // como rutaRelativa de ArchivoJuego: sin
        // tope, una ruta de carátula de decenas de
        // MiB en el estado se validaba dos veces
        // al decodificar y se retenía y
        // re-codificaba entera en cada guardado.
        rutaCaratulaRelativa = c.decodeTolerante(
            String.self, forKey: .rutaCaratulaRelativa)
            .flatMap { cruda -> String? in
                guard cruda.utf8.prefix(4097).count <= 4096
                else { return nil }
                let segura = rutaRelativaSegura(cruda)
                return segura.isEmpty ? nil : segura
            }
    }
}

/// Configuración inicial como el Setup del original 0.2.3: bienvenida
/// y 5 pasos — 1 acceso a archivos, 2 claves (prod.keys), 3 carpeta
/// de juegos, 4 firmware, 5 buscar kits nuevos — y el final, en el
/// orden del original. Solo claves
/// y firmware se pueden dejar para más tarde; sin carpeta de juegos
/// no se puede terminar (`SetupSteps.canFinish`).
/// En iOS no hay acceso a todos los archivos: cada elección entra por el
/// selector de documentos y se guarda como bookmark con alcance de seguridad.
struct ConfiguracionInicial: Codable, Equatable {
    var pasoActual: Int = 1                 // 1...5, para reanudar donde iba
    var accesoConfirmado: Bool = false      // paso 1
    var bookmarkClaves: Data? = nil         // paso 2: prod.keys propio
    // Nombre vacío tras sanear = sin nombre
    // (r233-07.1): al decodificar ya caía a
    // nil, pero en sesión una carpeta llamada
    // solo con un bidi dejaba «» y las filas
    // enseñaban el hueco en vez de «Sin
    // elegir»/«tu carpeta» hasta reabrir.
    var nombreClaves: String? = nil {
        didSet {
            if nombreClaves?.isEmpty == true {
                nombreClaves = nil
            }
        }
    }
    var bookmarkFirmware: Data? = nil       // paso 4: carpeta o .zip propio
    var nombreFirmware: String? = nil {
        didSet {
            if nombreFirmware?.isEmpty == true {
                nombreFirmware = nil
            }
        }
    }
    var bookmarkCarpetaJuegos: Data? = nil  // paso 3
    var nombreCarpetaJuegos: String? = nil {
        didSet {
            if nombreCarpetaJuegos?.isEmpty == true {
                nombreCarpetaJuegos = nil
            }
        }
    }
    var completada: Bool = false            // terminada: no vuelve a salir
    var reabiertaManual: Bool = false       // reabierta desde Ajustes: sí sale

    init() {}

    // r283 (01-1): las mismas claves que sintetizaba el
    // compilador (solo almacenadas), enumerables para la
    // guardia de abajo; codificar no cambia.
    private enum CodingKeys: String, CodingKey,
        CaseIterable {
        case pasoActual, accesoConfirmado, bookmarkClaves
        case nombreClaves, bookmarkFirmware, nombreFirmware
        case bookmarkCarpetaJuegos, nombreCarpetaJuegos
        case completada, reabiertaManual
    }

    // Tolerante a campos nuevos, como el resto del estado guardado.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // r283 (01-1): configuración presente pero sin
        // ninguna clave conocida ({}, o de una versión
        // que las renombró) decodificaba a cero —asistente
        // sin completar, sin bookmarks—, ganaba al .bak
        // bueno y al primer guardado lo pisaba, porque
        // «decodifica». Lanza, y la carga manda el .bak,
        // como la superficie de r262 (06-4).
        guard CodingKeys.allCases.contains(where: {
            c.contains($0)
                && !((try? c.decodeNil(forKey: $0))
                     ?? false)
        }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "configuración sin claves"))
        }
        pasoActual = min(5, max(1, c.decodeTolerante(Int.self, forKey: .pasoActual) ?? 1))
        accesoConfirmado = c.decodeTolerante(Bool.self, forKey: .accesoConfirmado) ?? false
        bookmarkClaves = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmarkClaves))
        // Solo se pinta: bidi/invisibles fuera, como
        // el resto de nombres visibles (r57).
        // Nombre sin bookmark pintaba «añadido/elegida»
        // sin estarlo (r74).
        nombreClaves = bookmarkClaves == nil ? nil : c.decodeTolerante(
            String.self, forKey: .nombreClaves)
            .map { textoSeguroAcotado($0, maximo: 512) }
            .flatMap { $0.isEmpty ? nil : $0 }
        bookmarkFirmware = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmarkFirmware))
        // Solo se pinta: bidi/invisibles fuera, como
        // el resto de nombres visibles (r57).
        // Nombre sin bookmark pintaba «añadido/elegida»
        // sin estarlo (r74).
        nombreFirmware = bookmarkFirmware == nil ? nil : c.decodeTolerante(
            String.self, forKey: .nombreFirmware)
            .map { textoSeguroAcotado($0, maximo: 512) }
            .flatMap { $0.isEmpty ? nil : $0 }
        bookmarkCarpetaJuegos = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmarkCarpetaJuegos))
        // Solo se pinta: bidi/invisibles fuera, como
        // el resto de nombres visibles (r57).
        // Nombre sin bookmark pintaba «añadido/elegida»
        // sin estarlo (r74).
        nombreCarpetaJuegos = bookmarkCarpetaJuegos == nil ? nil : c.decodeTolerante(
            String.self, forKey: .nombreCarpetaJuegos)
            .map { textoSeguroAcotado($0, maximo: 512) }
            .flatMap { $0.isEmpty ? nil : $0 }
        completada = c.decodeTolerante(Bool.self, forKey: .completada) ?? false
        reabiertaManual = c.decodeTolerante(Bool.self, forKey: .reabiertaManual) ?? false
    }

    var clavesImportadas: Bool { bookmarkClaves != nil }
    var firmwareImportado: Bool { bookmarkFirmware != nil }
    var carpetaElegida: Bool { bookmarkCarpetaJuegos != nil }

    /// ¿El recurso del bookmark sigue ahí y se
    /// puede abrir? (r231-07.1): la
    /// «Comprobación de preparación» solo miraba
    /// que hubiera bookmark, así que unas
    /// claves borradas o movidas salían «sí»
    /// hasta que construir fallaba. Solo para
    /// esa comprobación a petición, no para
    /// pintar filas: resuelve y toca disco.
    func recursoPresente(_ marca: Data?) -> Bool {
        guard let marca else { return false }
        var caducado = false
        guard let url = try? URL(
            resolvingBookmarkData: marca,
            options: [.withoutUI], relativeTo: nil,
            bookmarkDataIsStale: &caducado)
        else { return false }
        let accediendo =
            url.startAccessingSecurityScopedResource()
        defer {
            if accediendo {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return FileManager.default
            .fileExists(atPath: url.path)
    }

    func pasoHecho(_ paso: Int) -> Bool {
        switch paso {
        case 1: return accesoConfirmado
        case 2: return clavesImportadas
        case 3: return carpetaElegida
        case 4: return firmwareImportado
        case 5: return FeedKits.respondido
        default: return false
        }
    }
}

/// Tiempo jugado acumulado, como el original (`PlayTime` +
/// `PlayLedger`): solo cuenta con el juego en pantalla —la app
/// activa; al resignar se guarda y se para el reloj—, cada
/// paso cuenta como mucho 5 s (un tick tardío tras dormir el
/// teléfono no suma todo el hueco) y se persiste cada 15 s,
/// al parar y al pasar a segundo plano, así un proceso que
/// muere con el juego pierde como mucho 15 s. Cada guardado
/// suma al total del juego, sella cuánto lleva la sesión
/// (`ultimaSesionSegundos`, el Last run) y marca
/// `ultimoJugado` a ahora, y escribe el estado ya.
///
/// Lo arranca PaginaJuego al presentar la ventana del juego y
/// lo para al cerrarla; la vía de la biblioteca (Vistas.swift,
/// otro frente) debe llamar a las mismas dos funciones. La
/// pausa dentro del juego (menú de sesión) aún cuenta: quien
/// la conoce es EnJuego.swift y puede llamar a
/// `pausar()`/`reanudar()`. La preparación de shaders es de
/// la construcción, que no arranca esto: no cuenta, como el
/// original.
@MainActor
final class TiempoJugado {
    static let compartido = TiempoJugado()

    private var juegoID: String?
    private var temporizador: Timer?
    private var observadores: [NSObjectProtocol] = []
    /* r257 (01-2): monotono (systemUptime), no Date de
     * pared: un ajuste de hora hacia delante sumaba el
     * tope de 5 s fantasma y uno hacia atras perdia el
     * paso, como ya se evito en PuenteMotor (r102). */
    private var ultimoTick: TimeInterval?
    private var pendiente: Double = 0
    private var sesion: Double = 0
    private var activo: Bool = true
    /// Pausa manual del menú, aparte de la del sistema
    /// (`activo`): volver a primer plano no debe reanudar
    /// el reloj de un juego que sigue pausado a mano.
    private var pausaManual: Bool = false

    /// Segundos de esta sesión, para mostrarlos en el juego.
    var segundosSesion: Int { Int(sesion) }
    var enMarcha: Bool { juegoID != nil }

    private init() {}

    func empezar(juegoID: String) {
        if self.juegoID == juegoID, temporizador != nil {
            // La misma partida presentada otra vez: la sesión
            // sigue, como el sessionId del original.
            return
        }
        if self.juegoID != nil { detener(avisar: false) }
        self.juegoID = juegoID
        sesion = 0
        pendiente = 0
        // Empezar con la app ya inactiva/en fondo (la
        // ventana se presenta y el jugador sale antes
        // de que corra el onChange): willResignActive
        // ya pasó y no volverá, así que activo=true
        // contaba en inactiva y didBecomeActive no
        // resembraba ultimoTick (tope de 5 s fantasma).
        activo = UIApplication.shared.applicationState
            == .active
        pausaManual = false
        ultimoTick = activo ? ProcessInfo.processInfo.systemUptime : nil
        let temporizador = Timer.scheduledTimer(
            withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Que siga contando con la ventana del juego encima y
        // durante el desplazamiento de menús.
        RunLoop.main.add(temporizador, forMode: .common)
        // r262 (01-2): sin tolerancia despertaba main
        // cada 0,5 s exactos toda la partida; el tick
        // suma el tramo real (tope 5 s) y solo guarda
        // cada 15 s, así que 0,25 s de margen coalesce
        // sin perder tiempo jugado ni retrasar el
        // guardado más que ese margen.
        temporizador.tolerance = 0.25
        // r298 (06-1): en pausa (manual o del sistema) el
        // tick vuelve en el acto, pero el timer seguia
        // despertando main 2 veces/s toda la pausa; se
        // aparca con fireDate y reanudar lo rearma.
        if !activo {
            temporizador.fireDate = .distantFuture
        }
        self.temporizador = temporizador
        let centro = NotificationCenter.default
        observadores = [
            centro.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pausarSistema() }
            },
            centro.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reanudarSistema() }
            },
        ]
    }

    /// Parada de verdad (salir del juego): guarda lo que quede.
    /// Al volver a la biblioteca, sesión de 1 min o más se
    /// anuncia una vez (`PlayTime.sessionNote`, r77); al
    /// cambiar de juego no, que no se vuelve a Home.
    func detener(avisar: Bool = true) {
        guard let id = juegoID else { return }
        guardar()
        // Índice, no escaneo (r184-07.7):
        // first/firstIndex recorrían los
        // hasta 10 000 juegos al parar y
        // en cada guardado de 15 s.
        // Mismo juego y misma posición.
        if avisar, sesion >= 60, let tienda = Tienda.compartida,
           tienda.aviso == nil,
           let juego = tienda.juego(id: id) {
            let total = juego.tiempoJugadoSegundos
            tienda.aviso = juego.catalogo.nombre + ": "
                + Self.texto(segundos: Int(sesion)) + " esta vez"
                + (total > Int(sesion)
                   ? ", " + Self.texto(segundos: total)
                     + " en total" : "")
        }
        temporizador?.invalidate()
        temporizador = nil
        for observador in observadores {
            NotificationCenter.default.removeObserver(observador)
        }
        observadores = []
        juegoID = nil
        ultimoTick = nil
        pendiente = 0
        sesion = 0
    }

    /// Pausa manual del menú: guarda ya y el tiempo que pase
    /// no cuenta, aunque la app salga y vuelva a primer plano.
    func pausar() {
        guard juegoID != nil, !pausaManual else { return }
        pausaManual = true
        temporizador?.fireDate = .distantFuture
        guardar()
        ultimoTick = nil
    }

    func reanudar() {
        guard juegoID != nil, pausaManual else { return }
        pausaManual = false
        if activo {
            ultimoTick = ProcessInfo.processInfo.systemUptime
            temporizador?.fireDate =
                Date(timeIntervalSinceNow: 0.5)
        }
    }

    /// La app deja de estar activa: como la pausa manual,
    /// pero sin tocarla; al volver solo se reanuda si el
    /// jugador no había pausado a mano.
    private func pausarSistema() {
        guard juegoID != nil, activo else { return }
        activo = false
        temporizador?.fireDate = .distantFuture
        guardar()
        ultimoTick = nil
    }

    private func reanudarSistema() {
        guard juegoID != nil, !activo else { return }
        activo = true
        if !pausaManual {
            ultimoTick = ProcessInfo.processInfo.systemUptime
            temporizador?.fireDate =
                Date(timeIntervalSinceNow: 0.5)
        }
    }

    private func tick() {
        guard activo, !pausaManual, juegoID != nil else { return }
        let ahora = ProcessInfo.processInfo.systemUptime
        if let ultimoTick {
            // PlayLedger.step: como mucho un paso de 5 s.
            let paso: Double = min(
                max(ahora - ultimoTick, 0), 5)
            pendiente += paso
            sesion += paso
        }
        ultimoTick = ahora
        if pendiente >= 15 { guardar() }
    }

    /// Suma lo pendiente al total persistido del juego, sella
    /// la sesión y escribe el estado ya (guardarEstadoAhora).
    private func guardar() {
        guard let juegoID, let tienda = Tienda.compartida,
              let i = tienda.indiceJuego(
                id: juegoID) else { return }
        let enteros: Int = Int(pendiente)
        if enteros > 0 {
            tienda.biblioteca[i].tiempoJugadoSegundos = min(
                3_155_760_000,
                tienda.biblioteca[i].tiempoJugadoSegundos + enteros)
            pendiente -= Double(enteros)
            // PlayLedger.add no sella si no suma: abrir
            // y salir en menos de un segundo marcaba
            // «jugado ahora», entraba en Continuar y
            // perdía el «Nuevo» sin sumar un segundo
            // (r71).
            tienda.biblioteca[i].ultimoJugado = Date()
        }
        // Ni la última sesión se pisa con 0 por una
        // sesión de menos de un segundo (aquí se
        // guarda en segundos enteros).
        if Int(sesion) > 0 {
            tienda.biblioteca[i].ultimaSesionSegundos = Int(sesion)
        }
        tienda.guardarEstadoAhora()
    }

    /// «Menos de un minuto», «42 min», «3 h 5 min», «120 h»
    /// (`PlayLedger.text`, en español).
    static func texto(segundos: Int) -> String {
        let minutos: Int = max(segundos, 0) / 60
        if minutos < 1 { return "Menos de un minuto" }
        if minutos < 60 { return "\(minutos) min" }
        let horas: Int = minutos / 60
        let resto: Int = minutos % 60
        return horas >= 100 || resto == 0
            ? "\(numeroEspanol(horas)) h"
            : "\(numeroEspanol(horas)) h \(resto) min"
    }
}

enum Catalogo {
    static func cargar() -> [JuegoCatalogo] {
        guard let url = Bundle.main.url(forResource: "catalogo", withExtension: "json"),
              let datos = try? Data(contentsOf: url),
              // Por elemento: una entrada rota no vacía el
              // catálogo entero (todos sin perfil).
              let juegos = try? JSONDecoder().decode(
                  ListaTolerante<JuegoCatalogo>.self,
                  from: datos).elementos
        else { return [] }
        // Sin title ID repetidos ni vacíos: son la
        // identidad de ForEach y la clave del cruce con
        // la biblioteca (el generador ya lo impide; esto
        // es la defensa si el JSON llega tocado).
        // Por índices (r201-07.4): filter
        // copiaba cada juego del catálogo
        // entero para leer su titleID y
        // sinDuplicados volvía a copiarlo;
        // la copia solo entra si es nuevo
        // y tiene titleID, mismo orden.
        var vistos: Set<String> = []
        vistos.reserveCapacity(juegos.count)
        var salida: [JuegoCatalogo] = []
        salida.reserveCapacity(juegos.count)
        for indice in juegos.indices
        where !juegos[indice].titleID.isEmpty
            && vistos.insert(
                juegos[indice].titleID).inserted {
            salida.append(juegos[indice])
        }
        return salida
    }
}

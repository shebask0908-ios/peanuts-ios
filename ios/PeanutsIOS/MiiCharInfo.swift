import CoreFoundation // r131 (06-3): CFData abajo, no vía Foundation/UIKit
import CoreGraphics // r131 (06-3): CGImage/CGDataProvider abajo
import CryptoKit
import Foundation
import UIKit

/// Miis de verdad, traducción de `mii/MiiStore.java`,
/// `mii/MiiImport.java`, `users/FirmwarePictures.java` y
/// `users/Yaz0.java` del original 0.2.3.
///
/// - Cada Mii es un CharInfo de consola (0x58 bytes): create ID,
///   apodo y los campos con sus rangos. La base que lee el motor
///   (`database.bin`, «PNMII1», DM_MII_DB) se escribe en
///   Application Support/mii/ cada vez que la lista cambia.
/// - Importar acepta lo del original: `MiiDatabase.dat` (NFDB) de
///   otro emulador, un zip que lo traiga, un StoreData (0x44) o un
///   CharInfo (0x58).
/// - El dibujo exacto sale de las piezas del firmware del jugador
///   (MiiModel 0100000000000802, que el original extrae a
///   files/firmware/miimodel con nximport y dibuja con MiiGl). En
///   iOS esa extracción aún no está: aquí se puede importar la
///   carpeta ya extraída y se comprueba que es la de verdad
///   (NFTR/NFSR), y las fotos de perfil del firmware
///   (AvatarImage, chara/*.szs Yaz0) sí se dibujan tal cual. La
///   vista previa de la app se declara como tal, sin fingir el
///   render de consola.
enum MiiCharInfo {
    struct Campo {
        let clave: String
        let etiqueta: String
        let seccion: String
        let desplazamiento: Int
        let minimo: Int
        let maximo: Int
    }

    /// En el orden del editor del original, etiquetas en español.
    static let campos: [Campo] = [
        Campo(clave: "gender", etiqueta: "Sexo", seccion: "Perfil", desplazamiento: 40, minimo: 0, maximo: 1),
        Campo(clave: "favorite_color", etiqueta: "Color favorito", seccion: "Perfil", desplazamiento: 39, minimo: 0, maximo: 11),
        Campo(clave: "height", etiqueta: "Altura", seccion: "Perfil", desplazamiento: 41, minimo: 0, maximo: 127),
        Campo(clave: "build", etiqueta: "Complexión", seccion: "Perfil", desplazamiento: 42, minimo: 0, maximo: 127),
        Campo(clave: "faceline_type", etiqueta: "Forma de la cara", seccion: "Cara", desplazamiento: 45, minimo: 0, maximo: 11),
        Campo(clave: "faceline_color", etiqueta: "Piel", seccion: "Cara", desplazamiento: 46, minimo: 0, maximo: 9),
        Campo(clave: "faceline_wrinkle", etiqueta: "Arrugas", seccion: "Cara", desplazamiento: 47, minimo: 0, maximo: 11),
        Campo(clave: "faceline_make", etiqueta: "Maquillaje", seccion: "Cara", desplazamiento: 48, minimo: 0, maximo: 11),
        Campo(clave: "hair_type", etiqueta: "Pelo", seccion: "Pelo", desplazamiento: 49, minimo: 0, maximo: 131),
        Campo(clave: "hair_color", etiqueta: "Color del pelo", seccion: "Pelo", desplazamiento: 50, minimo: 0, maximo: 99),
        Campo(clave: "hair_flip", etiqueta: "Raya al otro lado", seccion: "Pelo", desplazamiento: 51, minimo: 0, maximo: 1),
        Campo(clave: "eye_type", etiqueta: "Ojos", seccion: "Ojos", desplazamiento: 52, minimo: 0, maximo: 59),
        Campo(clave: "eye_color", etiqueta: "Color de ojos", seccion: "Ojos", desplazamiento: 53, minimo: 0, maximo: 99),
        Campo(clave: "eye_scale", etiqueta: "Tamaño de ojos", seccion: "Ojos", desplazamiento: 54, minimo: 0, maximo: 7),
        Campo(clave: "eye_aspect", etiqueta: "Altura de ojos", seccion: "Ojos", desplazamiento: 55, minimo: 0, maximo: 6),
        Campo(clave: "eye_rotate", etiqueta: "Inclinación de ojos", seccion: "Ojos", desplazamiento: 56, minimo: 0, maximo: 7),
        Campo(clave: "eye_x", etiqueta: "Separación de ojos", seccion: "Ojos", desplazamiento: 57, minimo: 0, maximo: 12),
        Campo(clave: "eye_y", etiqueta: "Posición de ojos", seccion: "Ojos", desplazamiento: 58, minimo: 0, maximo: 18),
        Campo(clave: "eyebrow_type", etiqueta: "Cejas", seccion: "Cejas", desplazamiento: 59, minimo: 0, maximo: 23),
        Campo(clave: "eyebrow_color", etiqueta: "Color de cejas", seccion: "Cejas", desplazamiento: 60, minimo: 0, maximo: 99),
        Campo(clave: "eyebrow_scale", etiqueta: "Tamaño de cejas", seccion: "Cejas", desplazamiento: 61, minimo: 0, maximo: 8),
        Campo(clave: "eyebrow_aspect", etiqueta: "Altura de cejas", seccion: "Cejas", desplazamiento: 62, minimo: 0, maximo: 6),
        Campo(clave: "eyebrow_rotate", etiqueta: "Inclinación de cejas", seccion: "Cejas", desplazamiento: 63, minimo: 0, maximo: 11),
        Campo(clave: "eyebrow_x", etiqueta: "Separación de cejas", seccion: "Cejas", desplazamiento: 64, minimo: 0, maximo: 12),
        Campo(clave: "eyebrow_y", etiqueta: "Posición de cejas", seccion: "Cejas", desplazamiento: 65, minimo: 3, maximo: 18),
        Campo(clave: "nose_type", etiqueta: "Nariz", seccion: "Nariz", desplazamiento: 66, minimo: 0, maximo: 17),
        Campo(clave: "nose_scale", etiqueta: "Tamaño de nariz", seccion: "Nariz", desplazamiento: 67, minimo: 0, maximo: 8),
        Campo(clave: "nose_y", etiqueta: "Posición de nariz", seccion: "Nariz", desplazamiento: 68, minimo: 0, maximo: 18),
        Campo(clave: "mouth_type", etiqueta: "Boca", seccion: "Boca", desplazamiento: 69, minimo: 0, maximo: 35),
        Campo(clave: "mouth_color", etiqueta: "Color de boca", seccion: "Boca", desplazamiento: 70, minimo: 0, maximo: 99),
        Campo(clave: "mouth_scale", etiqueta: "Tamaño de boca", seccion: "Boca", desplazamiento: 71, minimo: 0, maximo: 8),
        Campo(clave: "mouth_aspect", etiqueta: "Altura de boca", seccion: "Boca", desplazamiento: 72, minimo: 0, maximo: 6),
        Campo(clave: "mouth_y", etiqueta: "Posición de boca", seccion: "Boca", desplazamiento: 73, minimo: 0, maximo: 18),
        Campo(clave: "beard_type", etiqueta: "Barba", seccion: "Vello facial", desplazamiento: 75, minimo: 0, maximo: 5),
        Campo(clave: "beard_color", etiqueta: "Color de barba", seccion: "Vello facial", desplazamiento: 74, minimo: 0, maximo: 99),
        Campo(clave: "mustache_type", etiqueta: "Bigote", seccion: "Vello facial", desplazamiento: 76, minimo: 0, maximo: 5),
        Campo(clave: "mustache_scale", etiqueta: "Tamaño de bigote", seccion: "Vello facial", desplazamiento: 77, minimo: 0, maximo: 8),
        Campo(clave: "mustache_y", etiqueta: "Posición de bigote", seccion: "Vello facial", desplazamiento: 78, minimo: 0, maximo: 16),
        Campo(clave: "glass_type", etiqueta: "Gafas", seccion: "Gafas", desplazamiento: 79, minimo: 0, maximo: 19),
        Campo(clave: "glass_color", etiqueta: "Color de gafas", seccion: "Gafas", desplazamiento: 80, minimo: 0, maximo: 99),
        Campo(clave: "glass_scale", etiqueta: "Tamaño de gafas", seccion: "Gafas", desplazamiento: 81, minimo: 0, maximo: 7),
        Campo(clave: "glass_y", etiqueta: "Posición de gafas", seccion: "Gafas", desplazamiento: 82, minimo: 0, maximo: 20),
        Campo(clave: "mole_type", etiqueta: "Lunar", seccion: "Lunar", desplazamiento: 83, minimo: 0, maximo: 1),
        Campo(clave: "mole_scale", etiqueta: "Tamaño de lunar", seccion: "Lunar", desplazamiento: 84, minimo: 0, maximo: 8),
        Campo(clave: "mole_x", etiqueta: "Lunar a lo ancho", seccion: "Lunar", desplazamiento: 85, minimo: 0, maximo: 16),
        Campo(clave: "mole_y", etiqueta: "Lunar a lo alto", seccion: "Lunar", desplazamiento: 86, minimo: 0, maximo: 30),
    ]

    /// Los seis Miis por defecto de la consola, en el orden de
    /// `campos` (la misma tabla del original y del host).
    static let porDefecto: [[Int]] = [
        [0, 4, 64, 64, 0, 4, 0, 0, 68, 8, 0, 2, 8, 4, 3, 4, 2, 12, 6, 8, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
        [0, 5, 64, 64, 0, 0, 0, 0, 55, 6, 0, 2, 12, 4, 3, 4, 2, 12, 6, 6, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
        [0, 0, 64, 64, 0, 1, 0, 0, 33, 1, 0, 2, 8, 4, 3, 4, 2, 12, 6, 1, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
        [1, 2, 64, 64, 0, 2, 0, 0, 24, 8, 0, 4, 8, 4, 3, 3, 2, 12, 0, 8, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
        [1, 6, 64, 64, 0, 0, 0, 0, 14, 7, 0, 4, 13, 4, 3, 3, 2, 12, 0, 7, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
        [1, 7, 64, 64, 0, 0, 0, 0, 12, 1, 0, 4, 8, 4, 3, 3, 2, 12, 0, 1, 4, 3, 6, 2, 10, 1, 4, 9, 23, 19, 4, 3, 13, 0, 8, 0, 4, 10, 0, 8, 4, 10, 0, 4, 2, 20],
    ]

    static let maxMiis = 100

    // Cola/tramo de la base en el zip, una vez
    // (r180-07.5): se montaban dos arrays por
    // candidata del directorio central.
    private static let colaBaseMii: [UInt8] =
        Array("miidatabase.dat".utf8)
    private static let tramoBaseMii: [UInt8] =
        Array("/8000000000000030/".utf8)

    static func nombreLimpio(_ texto: String) -> String {
        // Por escalares y unidades UTF-16, como
        // MiiStore.cleanName (trim() de Java y corte a 10
        // unidades, sin recortar tras cortar): por grafemas
        // un « \u{301}x» conservaba el espacio inicial que
        // allí se recorta, y dos emoji con ZWJ se cortaban
        // al primero entero donde allí entran 10 unidades.
        // Invisibles/bidi y controles a espacio antes, como
        // antes: un nombre solo BOM/ZWJ quedaba en el
        // CharInfo y en la lista se pintaba vacío o como
        // otro. Solo el principio útil: transformar un
        // nombre guardado enorme entero colgaba cada lista.
        var t = ""
        var unidades = 0
        var examinados = 0
        var excede = false
        for escalar in texto.unicodeScalars {
            examinados += 1
            if examinados > 8192 { break }
            let esEspacio = escalar.value <= 0x20
                || CharacterSet.controlCharacters
                    .contains(escalar)
                || ModsYTrucosAplicados.esInvisible(escalar)
            if t.isEmpty, esEspacio { continue }
            t += esEspacio ? " " : String(escalar)
            unidades += escalar.value > 0xFFFF ? 2 : 1
            if unidades > 10 { excede = true; break }
        }
        if !excede { t = ModKits.recortarJava(t) }
        if t.isEmpty { t = "Mii" }
        var salida = ""
        var puestas = 0
        for escalar in t.unicodeScalars {
            let n = escalar.value > 0xFFFF ? 2 : 1
            if puestas + n > 10 { break }
            salida += String(escalar)
            puestas += n
        }
        return salida.isEmpty ? "Mii" : salida
    }

    /// Nombre de un duplicado (MiiStore.copyName): el
    /// nombre y « 2», recortado para que el 2 quepa en
    /// las 10 unidades del CharInfo (r62).
    static func nombreCopia(_ nombre: String) -> String {
        var base = nombreLimpio(nombre)
        while base.utf16.count > 8 {
            base.removeLast()
        }
        return nombreLimpio(base + " 2")
    }

    /// Aleatorio como MiiStore.random: campos de cara al
    /// azar en su rango, colores clásicos, altura y
    /// complexión cerca del centro; nombre e ID quedan
    /// los del Mii editado (r62).
    static func aleatorizar(_ mii: inout Mii) {
        let defecto = Int.random(in: 0...5)
        var nuevo = nuevo(nombre: mii.nombre, defecto: defecto)
        for clave in ["gender", "favorite_color",
                      "faceline_type", "faceline_color",
                      "hair_type", "hair_flip", "eye_type",
                      "eyebrow_type", "nose_type",
                      "mouth_type"] {
            if let campo = campos.first(where: {
                $0.clave == clave
            }) {
                nuevo.campos[clave] = Int.random(
                    in: campo.minimo...campo.maximo)
            }
        }
        let pelo = Int.random(in: 0...7)
        nuevo.campos["hair_color"] = pelo
        nuevo.campos["eyebrow_color"] = pelo
        nuevo.campos["eye_color"] = 8 + Int.random(in: 0...5)
        nuevo.campos["height"] = 32 + Int.random(in: 0...63)
        nuevo.campos["build"] = 32 + Int.random(in: 0...63)
        nuevo.id = mii.id
        nuevo.createID = mii.createID
        nuevo.origen = mii.origen
        sincronizarVistaPrevia(&nuevo)
        mii = nuevo
    }

    static func createIDNuevo() -> String {
        var b = (0..<16).map { _ in UInt8.random(in: 0...255) }
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        return hex(b)
    }

    static func hex(_ bytes: [UInt8]) -> String {
        ModKits.hexMinusculas(bytes)
    }

    static func bytesHex(_ texto: String) -> [UInt8]? {
        // Tope antes de copiar (r86): lowercased()
        // de un texto guardado de megas se copiaba
        // entero para rechazarlo después; el uso
        // real es el create ID de 32.
        // Tope por prefijo y pares por bytes
        // (r179-07.1): utf8.count recorría el
        // texto de megas para rechazarlo por
        // pasar de 4 096, y ya acotado se bajaba
        // a minúsculas, se contaba por grafemas
        // y se juzgaba Character a Character con
        // index(offsetBy:) por par. Ningún no
        // ASCII baja a un dígito hex ASCII, así
        // que el par por bytes da los mismos
        // bytes o el mismo nil.
        let bytes = texto.utf8.prefix(4097).count
        guard bytes <= 4096, bytes % 2 == 0
        else { return nil }
        func nibble(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        var salida: [UInt8] = []
        salida.reserveCapacity(bytes / 2)
        var alto: UInt8? = nil
        for byte in texto.utf8 {
            guard let n = nibble(byte) else { return nil }
            if let a = alto {
                salida.append(a << 4 | n)
                alto = nil
            } else {
                alto = n
            }
        }
        return salida
    }

    /// Mii dueño de un amiibo para un usuario sin Mii: el
    /// create ID sale del ID del usuario, estable entre
    /// colocaciones. Sin él, `charInfo` inventaba uno
    /// aleatorio en cada colocación y el juego veía un
    /// dueño distinto cada vez (los datos guardados en el
    /// amiibo quedaban de otro).
    static func dueno(nombre: String, usuarioID: String?) -> Mii {
        var mii = nuevo(nombre: nombre)
        // Longitud antes de transformar (r87): un ID
        // guardado de megas se copiaba dos veces
        // —quitar guiones y bajar a minúsculas— en
        // cada colocación antes de descubrir que no
        // era UUID; la semilla de abajo ya acotaba.
        // Tope por prefijo (r179-07.2):
        // utf8.count recorría entero un ID
        // guardado de megas para rechazarlo por
        // pasar de 36, y ya acotado se copiaba
        // quitando guiones y bajando también
        // sin guiones ni mayúsculas ASCII, lo
        // normal en un UUID. Mismo hex32.
        let hex32: String = {
            guard let usuarioID,
                  usuarioID.utf8.prefix(37).count <= 36
            else { return "" }
            let sinGuiones = usuarioID.contains("-")
                ? usuarioID.replacingOccurrences(
                    of: "-", with: "")
                : usuarioID
            return sinGuiones.utf8.allSatisfy({
                $0 < 128 && !(65...90).contains($0)
            }) ? sinGuiones : sinGuiones.lowercased()
        }()
        if hex32.utf8.prefix(33).count == 32,
           hex32.utf8.allSatisfy({
               (48...57).contains($0)
                   || (65...70).contains($0)
                   || (97...102).contains($0)
           }),
           hex32 != String(repeating: "0", count: 32) {
            mii.createID = hex32
        } else {
            // Sin usuario o con un ID guardado que no es
            // UUID (datos viejos/tocados): el aleatorio de
            // `nuevo` cambiaba en cada colocación, el mismo
            // fallo que el dueño estable venía a cerrar.
            // Derivado del ID (o del nombre si no hay
            // usuario): siempre el mismo dueño.
            // Acotada (r85): un nombre guardado de megas
            // se copiaba a Data y se hasheaba entero en
            // cada colocación.
            let semilla = "peanuts-mii-dueno\0"
                + textoAcotado(usuarioID ?? nombre,
                               maximo: 1024)
            var bytes = Array(SHA256.hash(
                data: Data(semilla.utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x40
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            mii.createID = hex(bytes)
        }
        return mii
    }

    /// Colores favoritos del CharInfo (favorite_color
    /// 0–11, MiiLook.FAVORITE_COLOR del original), en su
    /// orden. El selector usaba los 8 fondos de avatar de
    /// usuario y su índice como favorite_color: «Azul»
    /// escribía 0 (rojo) y «Rosa» 2 (amarillo).
    static let coloresFavoritos: [String] = [
        "Rojo", "Naranja", "Amarillo", "Verde claro", "Verde",
        "Azul", "Azul claro", "Rosa", "Morado", "Marrón",
        "Blanco", "Negro",
    ]

    /// Piel de la vista previa → faceline_color, por la
    /// tabla FACELINE_COLOR (no es monótona: 6 es clara y
    /// 2 es morena; el mapa anterior 0/2/4/6/8 hacía que
    /// «Morena» escribiera una piel clara en el juego).
    static let pielACampo: [String: Int] = [
        "Muy clara": 0, "Clara": 7, "Media": 2,
        "Morena": 8, "Oscura": 9,
    ]

    /// Color de pelo de la vista previa → hair_color, por
    /// COMMON_COLOR (antes Rubio=3 era castaño, Rojo=1
    /// marrón oscuro y Gris=7 rubio).
    static let peloACampo: [String: Int] = [
        "Negro": 8, "Castaño": 6, "Rubio": 7,
        "Rojo": 15, "Gris": 9,
        // El selector ofrece Azul y Rosa: sin índice, la
        // vista previa cambiaba y el CharInfo se quedaba
        // con el color anterior (el juego veía otro pelo
        // y al tocar otro campo la previa volvía sola).
        "Azul": 50, "Rosa": 35,
    ]

    // r142 (06-9): tablas de la vista previa una vez;
    // sincronizarVistaPrevia construía el diccionario
    // de piel en cada llamada y buscaba el pelo
    // escaneando peloACampo (valores únicos).
    private static let pielPorFaceline: [Int: String] = [
        0: "Muy clara", 6: "Muy clara",
        3: "Clara", 7: "Clara", 1: "Clara",
        2: "Media", 4: "Morena", 8: "Morena",
        5: "Oscura", 9: "Oscura",
    ]
    private static let peloPorCampo: [Int: String] =
        Dictionary(uniqueKeysWithValues:
            peloACampo.map { ($0.value, $0.key) })

    /// Un Mii nuevo desde uno por defecto, con create ID nuevo.
    static func nuevo(nombre: String, defecto: Int = 0) -> Mii {
        var mii = Mii(nombre: nombreLimpio(nombre))
        mii.createID = createIDNuevo()
        let d = porDefecto[max(0, min(5, defecto))]
        for (i, campo) in campos.enumerated() {
            mii.campos[campo.clave] = d[i]
        }
        sincronizarVistaPrevia(&mii)
        return mii
    }

    /// Que un Mii guardado por la versión anterior (solo opciones de
    /// la vista previa) gane su CharInfo sin perder su cara.
    static func asegurarCharInfo(_ mii: inout Mii) {
        // Hex ASCII de verdad: un create ID guardado con
        // tab o salto inyectaba líneas en miis.tsv, uno de
        // ancho completo pasaba isHexDigit y en el CharInfo
        // salía el ID a cero, y el de ceros no es un Mii.
        // Y estable, no aleatorio: guardarBase y charInfo
        // aseguran sobre una copia que no se persiste, así
        // que un Mii viejo sin create ID (o con uno malo)
        // estrenaba identidad en la base del motor en cada
        // guardado hasta que el editor lo tocaba. Sale de
        // su id de app (UUID) o de su huella, como el dueño
        // de amiibo: siempre el mismo.
        // Longitud en bytes primero (r87): contar
        // grafemas y recorrer un create ID guardado
        // de megas, y copiar el id entero dos veces
        // para descubrir que no era UUID, en cada
        // guardado/colocación. Un create ID válido
        // son 32 bytes hex ASCII; un UUID, 36.
        // Tope por prefijo y hex por bytes
        // (r180-07.1): utf8.count recorría
        // enteros un create ID y un id
        // guardados de megas para rechazarlos
        // por pasar de 32/36, el hex se juzgaba
        // por grafemas y el id se copiaba
        // quitando guiones y bajando también
        // sin guiones ni mayúsculas ASCII.
        // Mismo create ID asegurado.
        func esHex32(_ texto: String) -> Bool {
            texto.utf8.prefix(33).count == 32
                && texto.utf8.allSatisfy({
                    (48...57).contains($0)
                        || (65...70).contains($0)
                        || (97...102).contains($0)
                })
                && !texto.utf8.allSatisfy({ $0 == 48 })
        }
        if !esHex32(mii.createID) {
            let hex32: String = {
                guard mii.id.utf8.prefix(37).count <= 36
                else { return "" }
                let sinGuiones = mii.id.contains("-")
                    ? mii.id.replacingOccurrences(
                        of: "-", with: "")
                    : mii.id
                return sinGuiones.utf8.allSatisfy({
                    $0 < 128 && !(65...90).contains($0)
                }) ? sinGuiones : sinGuiones.lowercased()
            }()
            if esHex32(hex32) {
                mii.createID = hex32
            } else {
                let semilla = "peanuts-mii-create\0"
                    + textoAcotado(mii.id, maximo: 128)
                    + "\0"
                    + textoAcotado(mii.nombre, maximo: 1024)
                var bytes = Array(SHA256.hash(
                    data: Data(semilla.utf8)).prefix(16))
                bytes[6] = (bytes[6] & 0x0F) | 0x40
                bytes[8] = (bytes[8] & 0x3F) | 0x80
                mii.createID = hex(bytes)
            }
        } else if mii.createID.utf8.contains(where: {
            (65...70).contains($0)
        }) {
            // Ya en minúsculas no se copia
            // (r180-07.1): bajar era la identidad.
            mii.createID = mii.createID.lowercased()
        }
        mii.altura = min(1, max(0,
            mii.altura.isFinite ? mii.altura : 0.5))
        mii.complexion = min(1, max(0,
            mii.complexion.isFinite ? mii.complexion : 0.5))
        if mii.campos.isEmpty {
            let d = porDefecto[0]
            for (i, campo) in campos.enumerated() {
                mii.campos[campo.clave] = d[i]
            }
            mii.campos["faceline_color"] = pielACampo[mii.piel] ?? 7
            mii.campos["hair_color"] = peloACampo[mii.peloColor] ?? 8
            mii.campos["eyebrow_color"] = mii.campos["hair_color"]
            // Redondeando, como el editor y el defecto de
            // consola (64): truncar dejaba la altura 0,5
            // en 63 al crear el CharInfo y en 64 al tocar
            // el deslizador sin moverlo (r59).
            mii.campos["height"] =
                Int((mii.altura * 127).rounded())
            mii.campos["build"] =
                Int((mii.complexion * 127).rounded())
            if mii.gafas != "Sin gafas" { mii.campos["glass_type"] = 1 }
            if mii.barba != "Sin barba" { mii.campos["beard_type"] = 1 }
        }
        // Campos que falten en datos parciales: el defecto de
        // consola, no el mínimo (una cara a cero no es la suya).
        let defecto = porDefecto[0]
        for (i, campo) in campos.enumerated() {
            let v = mii.campos[campo.clave] ?? defecto[i]
            mii.campos[campo.clave] = max(campo.minimo, min(campo.maximo, v))
        }
    }

    /// La vista previa sigue al CharInfo en lo que sabe dibujar.
    static func sincronizarVistaPrevia(_ mii: inout Mii) {
        if let piel = mii.campos["faceline_color"] {
            // Por FACELINE_COLOR, no por rangos: 3 y 6 son
            // claras aunque van tras valores morenos.
            mii.piel = pielPorFaceline[piel] ?? "Clara"
        }
        // Pelo y favorito también siguen al CharInfo: sin
        // esto un Mii importado se dibujaba con el pelo y
        // el favorito por defecto y el selector enseñaba
        // un valor que no era el suyo (tocarlo lo pisaba).
        if let pelo = mii.campos["hair_color"],
           let nombre = peloPorCampo[pelo] {
            mii.peloColor = nombre
        }
        if let favorito = mii.campos["favorite_color"],
           coloresFavoritos.indices.contains(favorito) {
            mii.colorFavorito = coloresFavoritos[favorito]
        }
        if let altura = mii.campos["height"] {
            mii.altura = Double(altura) / 127
        }
        if let complexion = mii.campos["build"] {
            mii.complexion = Double(complexion) / 127
        }
        switch mii.campos["glass_type"] ?? 0 {
        case 0: mii.gafas = "Sin gafas"
        case 2: mii.gafas = "Cuadradas"
        case 3: mii.gafas = "De sol"
        default: mii.gafas = "Redondas"
        }
        if (mii.campos["beard_type"] ?? 0) != 0 {
            mii.barba = (mii.campos["beard_type"] ?? 0) >= 2
                ? "Barba larga" : "Barba corta"
        } else if (mii.campos["mustache_type"] ?? 0) != 0 {
            mii.barba = "Bigote"
        } else {
            mii.barba = "Sin barba"
        }
    }

    /// El CharInfo de consola (0x58 bytes, little-endian).
    static func charInfo(de mii: Mii) -> [UInt8] {
        var copia = mii
        asegurarCharInfo(&copia)
        return charInfoAsegurado(de: copia)
    }

    /// Como charInfo con el Mii ya asegurado
    /// (r95): guardarBase aseguraba su copia
    /// y charInfo la copiaba y aseguraba otra
    /// vez por Mii. asegurarCharInfo es
    /// idempotente tras la primera pasada
    /// (create ID válido en minúsculas,
    /// altura/complexión acotadas, campos
    /// completos y acotados), así que los
    /// bytes son los mismos.
    private static func charInfoAsegurado(
        de copia: Mii) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x58)
        if let id = bytesHex(copia.createID), id.count == 16 {
            b.replaceSubrange(0..<16, with: id)
        }
        let nombre = Array(nombreLimpio(copia.nombre).utf16)
        for i in 0..<11 {
            let unidad: UInt16 = i < nombre.count ? nombre[i] : 0
            b[16 + 2 * i] = UInt8(unidad & 0xFF)
            b[17 + 2 * i] = UInt8(unidad >> 8)
        }
        for campo in campos {
            let v = copia.campos[campo.clave] ?? campo.minimo
            b[campo.desplazamiento] = UInt8(
                max(campo.minimo, min(campo.maximo, v)))
        }
        return b
    }

    // MARK: - Importar (MiiImport)

    struct Encontrados {
        let miis: [Mii]
        let queEs: String
    }

    /// Lee un archivo elegido: zip con MiiDatabase.dat, la base NFDB,
    /// un StoreData o un CharInfo. Nada más se acepta como Mii.
    static func leer(_ datos: Data) -> Encontrados {
        // Sin copiar a [UInt8] antes del tope: un archivo
        // de decenas de MiB se duplicaba en memoria solo
        // para rechazarlo por grande.
        let magia = [UInt8](datos.prefix(4))
        if magia == [0x50, 0x4B, 0x03, 0x04] {
            return deZip(datos)
        }
        guard datos.count <= 1 << 20 else {
            return Encontrados(miis: [], queEs: "demasiado grande")
        }
        return analizar([UInt8](datos))
    }

    private static func deZip(_ datos: Data) -> Encontrados {
        // Solo se infla MiiDatabase.dat, como el
        // ZipInputStream del original: inflar el zip
        // entero con tope de 16 MiB y 1.025 entradas
        // rechazaba la exportación de datos de usuario
        // de otro emulador en cuanto pasaba de ahí, y
        // esa es justo la que trae la base. Se recorre
        // el directorio central y solo la candidata
        // (0x1A98 bytes exactos, como allí: una de otro
        // tamaño no es la base y no tapa a la buena) se
        // descomprime, con su CRC comprobado.
        // Sin duplicar a [UInt8] (r91): el archivo
        // elegido admite 20 MiB y se copiaba entero
        // solo para recorrer el directorio central
        // e inflar una base de 0x1A98 bytes. Data se
        // indexa desde su startIndex, que en una
        // porción no es cero.
        let b = datos
        func byte(_ en: Int) -> UInt8 { b[b.startIndex + en] }
        func u16(_ en: Int) -> Int {
            Int(byte(en)) | Int(byte(en + 1)) << 8
        }
        func u32(_ en: Int) -> Int {
            Int(byte(en)) | Int(byte(en + 1)) << 8
                | Int(byte(en + 2)) << 16
                | Int(byte(en + 3)) << 24
        }
        guard b.count >= 22 else {
            return Encontrados(miis: [],
                               queEs: "un zip que no se puede leer")
        }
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
        // r144 (06-7): el conteo centinela ZIP64
        // (0xFFFF) y un total que no casa con el de este
        // disco no se juzgaban —tamaño y offset del
        // central sí— y el central se recorría como si
        // el conteo corto fuera el real, aceptando una
        // base en un central ambiguo.
        guard let fin,
              u16(fin + 4) == 0, u16(fin + 6) == 0,
              u16(fin + 8) == u16(fin + 10),
              u16(fin + 10) != 0xFFFF,
              u32(fin + 12) != 0xFFFF_FFFF,
              u32(fin + 16) != 0xFFFF_FFFF
        else {
            return Encontrados(miis: [],
                               queEs: "un zip que no se puede leer")
        }
        let entradas = u16(fin + 10)
        let centralEn = u32(fin + 16)
        let centralBytes = u32(fin + 12)
        guard centralEn + centralBytes == fin else {
            return Encontrados(miis: [],
                               queEs: "un zip que no se puede leer")
        }
        var mejor: Data?
        var mejorEnPartida = false
        var ambiguo = false
        var intentos = 0
        var en = centralEn
        for _ in 0..<entradas {
            guard en + 46 <= fin, u32(en) == 0x0201_4B50
            else {
                return Encontrados(
                    miis: [], queEs: "un zip que no se puede leer")
            }
            let nombreLargo = u16(en + 28)
            let extraLargo = u16(en + 30)
            let comentarioLargo = u16(en + 32)
            guard en + 46 + nombreLargo + extraLargo
                    + comentarioLargo <= fin
            else {
                return Encontrados(
                    miis: [], queEs: "un zip que no se puede leer")
            }
            defer { en += 46 + nombreLargo + extraLargo
                + comentarioLargo }
            guard nombreLargo <= 1024,
                  u32(en + 24) == 0x1A98,
                  // Comprimido acotado como en datosEnZip:
                  // una base de 0x1A98 no comprime a megas,
                  // y sin tope 128 candidatas al mismo
                  // local de ~19 MiB copiaban ~4,8 GiB
                  // (crudo y su [UInt8] al inflar) en el
                  // hilo principal antes de rechazarlas
                  // por tamaño/CRC (r69).
                  u32(en + 20) <= 0x1A98 + (64 << 10),
                  // r143 (06-9): el desplazamiento centinela
                  // ZIP64 se juzgaba dos veces seguidas; una
                  // basta (el contenido ya se coteja por
                  // tamaño exacto y CRC contra el central).
                  u32(en + 42) != 0xFFFF_FFFF,
                  u16(en + 34) == 0,
                  u16(en + 8) & 0x01 == 0,
                  [0, 8].contains(u16(en + 10))
            else { continue }
            // Nombre por bytes, como el
            // ZipInputStream del original: una carpeta
            // con un byte Latin-1 («caf\xE9/…») tumbaba
            // la candidata entera y la base no se
            // importaba, aunque MiiDatabase.dat se lee
            // igual. La igualdad local/central sigue
            // siendo de bytes, abajo.
            // Bytes crudos, sin decodificar
            // (r180-07.5): el nombre se copiaba
            // a String con reemplazo por
            // candidata (hasta 1.024 bytes,
            // miles de entradas) solo para
            // mirar cola y tramo ASCII. Un byte
            // no ASCII nunca es «/», «.», un
            // dígito ni una letra de la cola, y
            // el reemplazo U+FFFD tampoco: los
            // bytes crudos dan el mismo
            // veredicto y la misma enPartida.
            let nombreBytes =
                b[(b.startIndex + en + 46)
                  ..<(b.startIndex + en + 46
                      + nombreLargo)]
            // Cola y tramo por bytes
            // (r179-07.6): replacingOccurrences y
            // lowercased() copiaban dos veces el
            // nombre entero (hasta 64 KiB por
            // entrada del zip) para mirar una
            // cola de 15 y un tramo de 18. Ningún
            // carácter baja a «/», «.», un dígito
            // ni a las letras de la cola salvo su
            // mayúscula ASCII, y «\\» es la única
            // barra que el reemplazo creaba: la
            // cola y el tramo por bytes, con la
            // barra y la caja ASCII bajadas al
            // pasar, dan el mismo veredicto.
            func byteBajo(_ b: UInt8) -> UInt8 {
                b == 92 ? 47
                    : (65...90).contains(b) ? b + 32 : b
            }
            let cola = nombreBytes.suffix(16)
                .map(byteBajo)
            let baseDatos = colaBaseMii
            // Nombre exacto: «fakemiidatabase.dat» no es la base.
            guard cola.count >= 15,
                  Array(cola.suffix(15)) == baseDatos,
                  cola.count == 15 || cola[0] == 47
            else { continue }
            // «/8000000000000030/» dentro o
            // «8000000000000030/» al principio, en
            // una pasada: el tramo solo se
            // solapa consigo mismo en la barra.
            let tramo = tramoBaseMii
            var avance = 0
            var enPartida = false
            var prefijoVivo = true
            var posicion = 0
            for byteCrudo in nombreBytes {
                let byte = byteBajo(byteCrudo)
                if prefijoVivo {
                    if posicion < 17,
                       byte == tramo[posicion + 1] {
                        if posicion == 16 {
                            enPartida = true
                        }
                    } else {
                        prefijoVivo = false
                    }
                }
                if byte == tramo[avance] {
                    avance += 1
                    if avance == tramo.count {
                        enPartida = true
                        break
                    }
                } else {
                    avance = byte == 47 ? 1 : 0
                }
                posicion += 1
            }
            // La de la partida manda; entre iguales, dos
            // bases distintas no se eligen en silencio.
            if mejor != nil, mejorEnPartida, !enPartida {
                continue
            }
            // Su cabecera local tiene que ser esta entrada.
            let local = u32(en + 42)
            guard local + 30 <= centralEn,
                  u32(local) == 0x0403_4B50,
                  u16(local + 8) == u16(en + 10),
                  u16(local + 6) & 0x01 == 0
            else { continue }
            let inicioDatos = local + 30 + u16(local + 26)
                + u16(local + 28)
            let comprimido = u32(en + 20)
            // Largo local igual antes de copiar (r91):
            // el nombre local puede medir 64 KiB y se
            // copiaba entero por candidata —antes del
            // tope de intentos— para compararlo con
            // uno central de ≤1.024 bytes.
            guard inicioDatos + comprimido <= centralEn,
                  u16(local + 26) == nombreLargo,
                  // Rebanadas de Data, sin copiar
                  // a [UInt8] (r95).
                  b[(b.startIndex + local + 30)
                    ..<(b.startIndex + local + 30
                        + nombreLargo)]
                      == b[(b.startIndex + en + 46)
                           ..<(b.startIndex + en + 46
                               + nombreLargo)]
            else { continue }
            // Trabajo intentado acotado, como datosEnZip
            // (r62): 65.535 candidatas del mismo nombre
            // apuntando al mismo deflate (zip de ~4 MiB)
            // inflaban y hasheaban 446 MiB en el hilo
            // principal antes de declarar ambiguo. Pasado
            // el tope se rechaza entero, no se elige una
            // a medias; una exportación real trae unas
            // pocas bases (una por usuario).
            intentos += 1
            guard intentos <= 128 else {
                return Encontrados(
                    miis: [],
                    queEs: "un zip con demasiadas bases de Miis")
            }
            let crudo = Data(
                b[(b.startIndex + inicioDatos)
                  ..<(b.startIndex + inicioDatos
                      + comprimido)])
            let contenido: Data?
            if u16(en + 10) == 0 {
                contenido = crudo
            } else {
                contenido = try? Inflar.descomprimir(
                    crudo, maximo: 0x1A98)
            }
            guard let contenido, contenido.count == 0x1A98,
                  ZipPnc.crc32(contenido)
                      == UInt32(u32(en + 16))
            else { continue }
            if mejor == nil || (enPartida && !mejorEnPartida) {
                mejor = contenido
                mejorEnPartida = enPartida
                ambiguo = false
            } else if enPartida == mejorEnPartida,
                      contenido != mejor {
                ambiguo = true
            }
        }
        guard en == fin else {
            return Encontrados(miis: [],
                               queEs: "un zip que no se puede leer")
        }
        if ambiguo {
            return Encontrados(
                miis: [],
                queEs: "un zip con dos bases de Miis distintas")
        }
        guard let mejor else {
            return Encontrados(miis: [], queEs: "un zip sin MiiDatabase.dat")
        }
        return analizar([UInt8](mejor))
    }

    static func analizar(_ b: [UInt8]) -> Encontrados {
        // NFDB: magia, 100 StoreData de 0x44, versión, cuenta, CRC.
        if b.count == 0x1A98, b[0] == 0x4E, b[1] == 0x46,
           b[2] == 0x44, b[3] == 0x42 {
            let cuenta = min(Int(b[4 + 100 * 0x44 + 1]), 100)
            var salida: [Mii] = []
            salida.reserveCapacity(cuenta) // r138 (06-10)
            for i in 0..<cuenta {
                if let mii = deStoreData(b, en: 4 + i * 0x44) {
                    salida.append(mii)
                }
            }
            return Encontrados(miis: salida, queEs: "una base de Miis")
        }
        if b.count == 0x44, let mii = deStoreData(b, en: 0) {
            return Encontrados(miis: [mii], queEs: "un Mii")
        }
        if b.count == 0x58, let mii = deCharInfo(b, en: 0) {
            return Encontrados(miis: [mii], queEs: "un Mii")
        }
        return Encontrados(miis: [], queEs: "ningún archivo de Mii")
    }

    private static func bits(_ palabra: UInt32, _ en: Int, _ n: Int) -> Int {
        Int((palabra >> UInt32(en)) & ((1 << UInt32(n)) - 1))
    }

    private static func palabra(_ b: [UInt8], _ en: Int) -> UInt32 {
        UInt32(b[en]) | UInt32(b[en + 1]) << 8
            | UInt32(b[en + 2]) << 16 | UInt32(b[en + 3]) << 24
    }

    private static func nombreUTF16(_ b: [UInt8], en: Int,
                                    unidades: Int) -> String {
        var unidades16: [UInt16] = []
        unidades16.reserveCapacity(unidades) // r139 (06-10)
        for i in 0..<unidades {
            let u = UInt16(b[en + 2 * i]) | UInt16(b[en + 2 * i + 1]) << 8
            if u == 0 { break }
            unidades16.append(u)
        }
        return String(decoding: unidades16, as: UTF16.self)
    }

    private static func deStoreData(_ b: [UInt8], en: Int) -> Mii? {
        let id = Array(b[(en + 0x30)..<(en + 0x40)])
        guard id.contains(where: { $0 != 0 }) else { return nil }
        var mii = Mii(nombre: nombreLimpio(
            nombreUTF16(b, en: en + 0x1C, unidades: 10)))
        mii.createID = hex(id)
        mii.origen = "Importado"
        let w = (0..<7).map { palabra(b, en + 4 * $0) }
        func pon(_ clave: String, _ valor: Int) { mii.campos[clave] = valor }
        pon("hair_type", bits(w[0], 0, 8)); pon("height", bits(w[0], 8, 7))
        pon("mole_type", bits(w[0], 15, 1)); pon("build", bits(w[0], 16, 7))
        pon("hair_flip", bits(w[0], 23, 1)); pon("hair_color", bits(w[0], 24, 7))
        pon("eye_color", bits(w[1], 0, 7)); pon("gender", bits(w[1], 7, 1))
        pon("eyebrow_color", bits(w[1], 8, 7)); pon("mouth_color", bits(w[1], 16, 7))
        pon("beard_color", bits(w[1], 24, 7))
        pon("glass_color", bits(w[2], 0, 7)); pon("eye_type", bits(w[2], 8, 6))
        pon("mouth_type", bits(w[2], 16, 6)); pon("eye_y", bits(w[2], 24, 5))
        pon("glass_scale", bits(w[2], 29, 3))
        pon("eyebrow_type", bits(w[3], 0, 5)); pon("mustache_type", bits(w[3], 5, 3))
        pon("nose_type", bits(w[3], 8, 5)); pon("beard_type", bits(w[3], 13, 3))
        pon("nose_y", bits(w[3], 16, 5)); pon("mouth_aspect", bits(w[3], 21, 3))
        pon("mouth_y", bits(w[3], 24, 5)); pon("eyebrow_aspect", bits(w[3], 29, 3))
        pon("mustache_y", bits(w[4], 0, 5)); pon("eye_rotate", bits(w[4], 5, 3))
        pon("glass_y", bits(w[4], 8, 5)); pon("eye_aspect", bits(w[4], 13, 3))
        pon("mole_x", bits(w[4], 16, 5)); pon("eye_scale", bits(w[4], 21, 3))
        pon("mole_y", bits(w[4], 24, 5))
        pon("glass_type", bits(w[5], 0, 5)); pon("favorite_color", bits(w[5], 8, 4))
        pon("faceline_type", bits(w[5], 12, 4)); pon("faceline_color", bits(w[5], 16, 4))
        pon("faceline_wrinkle", bits(w[5], 20, 4)); pon("faceline_make", bits(w[5], 24, 4))
        pon("eye_x", bits(w[5], 28, 4))
        pon("eyebrow_scale", bits(w[6], 0, 4)); pon("eyebrow_rotate", bits(w[6], 4, 4))
        pon("eyebrow_x", bits(w[6], 8, 4)); pon("eyebrow_y", bits(w[6], 12, 4) + 3)
        pon("nose_scale", bits(w[6], 16, 4)); pon("mouth_scale", bits(w[6], 20, 4))
        pon("mustache_scale", bits(w[6], 24, 4)); pon("mole_scale", bits(w[6], 28, 4))
        asegurarCharInfo(&mii)
        sincronizarVistaPrevia(&mii)
        return mii
    }

    private static func deCharInfo(_ b: [UInt8], en: Int) -> Mii? {
        let id = Array(b[en..<(en + 16)])
        guard id.contains(where: { $0 != 0 }) else { return nil }
        var mii = Mii(nombre: nombreLimpio(
            nombreUTF16(b, en: en + 16, unidades: 11)))
        mii.createID = hex(id)
        mii.origen = "Importado"
        for campo in campos {
            mii.campos[campo.clave] = Int(b[en + campo.desplazamiento])
        }
        asegurarCharInfo(&mii)
        sincronizarVistaPrevia(&mii)
        return mii
    }

    /// Los que entran: create ID nuevo para ti y sitio bajo el tope;
    /// uno que ya tienes se salta, no se reemplaza.
    static func nuevos(mios: [Mii], encontrados: [Mii]) -> [Mii] {
        // Clave acotada (r89): un create ID guardado
        // de megas se bajaba a minúsculas entero y
        // quedaba retenido en el conjunto en cada
        // importación, aunque nunca casa con el
        // hex32 de un Mii importado; el absurdo se
        // resume por huella, sin copiarlo ni
        // retenerlo, y dos absurdos iguales siguen
        // contando como el mismo.
        func clave(_ createID: String) -> String {
            // Tope por prefijo (r179-07.3):
            // utf8.count recorría entero un
            // create ID guardado de megas para
            // mandarlo a la huella, y el corto ya
            // en minúsculas ASCII se copiaba en
            // lowercased() por Mii e importación.
            // Misma clave.
            if createID.utf8.prefix(65).count <= 64 {
                return createID.utf8.allSatisfy({
                    $0 < 128 && !(65...90).contains($0)
                }) ? createID : createID.lowercased()
            }
            // Hash por trozos (r94): map creaba el
            // array de megas entero antes de
            // hashear. Mismos bytes en minúsculas
            // ASCII.
            var hash = SHA256()
            var trozo: [UInt8] = []
            trozo.reserveCapacity(8192)
            for byte in createID.utf8 {
                trozo.append(byte >= 65 && byte <= 90
                    ? byte + 32 : byte)
                if trozo.count == 8192 {
                    hash.update(data: Data(trozo))
                    trozo.removeAll(keepingCapacity: true)
                }
            }
            if !trozo.isEmpty {
                hash.update(data: Data(trozo))
            }
            return "sha256:"
                + ModKits.hexMinusculas(hash.finalize())
        }
        var vistos = Set(mios.map { clave($0.createID) })
        var salida: [Mii] = []
        // r139 (06-10): a lo sumo los huecos hasta maxMiis.
        salida.reserveCapacity(max(0, min(encontrados.count, maxMiis - mios.count)))
        for mii in encontrados {
            if mios.count + salida.count >= maxMiis { break }
            if vistos.insert(clave(mii.createID)).inserted {
                salida.append(mii)
            }
        }
        return salida
    }

    // MARK: - Base para el motor (DM_MII_DB)

    static func carpeta() -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let carpeta = base.appendingPathComponent("mii", isDirectory: true)
        // Como enlace, miis.tsv/database.bin se escribían
        // en la carpeta apuntada y DM_MII_DB apuntaba ahí;
        // y crear antes de mirar hacía nacer el destino
        // de un enlace colgante fuera de su sitio.
        guard !PartidasJuegoView.esEnlace(carpeta) else { return nil }
        try? FileManager.default.createDirectory(
            at: carpeta, withIntermediateDirectories: true)
        // Carpeta de verdad, no un archivo en su sitio:
        // guardarBase escribía miis.tsv «dentro» del
        // archivo y fallaba sin decir dónde.
        guard !PartidasJuegoView.esEnlace(carpeta),
              (try? carpeta.resourceValues(
                  forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { return nil }
        return carpeta
    }

    /// Lo que guardarBase escribiría para esta lista,
    /// sin tocar disco: sincronizarBase lo compara con
    /// lo que hay para no reescribir la pareja en cada
    /// arranque si ya casa.
    private static func contenidoBase(
        _ miis: [Mii]) -> (base: Data, tsv: String) {
        // Líneas anexadas directamente al tsv
        // (r181-07.10): se retenía cada línea
        // en un array y joined las copiaba
        // todas otra vez (hasta 100 Miis, 46
        // campos por línea), con Data
        // intermedios para la cabecera y su
        // reemplazo. Capacidad reservada y
        // cuenta escrita en el sitio; mismos
        // bytes de miis.tsv y database.bin.
        var tsv = ""
        tsv.reserveCapacity(
            min(miis.count, maxMiis) * 768)
        var salidas = 0
        var base = Data("PNMII1\0\0".utf8)
        let cuenta = UInt32(min(miis.count, maxMiis))
        // r141 (06-10): cabecera 12 + 0x58 por Mii que sale.
        base.reserveCapacity(12 + Int(cuenta) * 0x58)
        // Cuenta provisional en el sitio; se
        // escribe la real al final, sin Data
        // intermedio.
        base.append(contentsOf: [0, 0, 0, 0] as [UInt8])
        var createIDs: Set<String> = []
        createIDs.reserveCapacity(min(miis.count, maxMiis)) // r138 (06-10)
        // El tope es de Miis que salen, no de filas
        // miradas: con duplicados entre los primeros 100
        // de un estado viejo, un Mii único en la fila 101
        // quedaba fuera aunque la base llevara menos.
        // r145 (06-4): con duplicados, el bucle examinaba la lista
        // guardada entera sin techo asegurando cada fila; el estado
        // admite 10.000 y más allá no puede salir ningún Mii nuevo
        // que el original conserve.
        var examinados = 0
        for mii in miis {
            examinados += 1
            if examinados > 10_000 { break }
            if salidas >= maxMiis { break }
            var copia = mii
            asegurarCharInfo(&copia)
            guard createIDs.insert(copia.createID).inserted
            else { continue }
            // Línea en el sitio sobre el tsv
            // (r180-07.9, r181-07.10): map+joined
            // asignaba 46 cadenas y la unida
            // por Mii, y la línea retenida se
            // copiaba al unir. Mismos bytes,
            // con su salto final por línea
            // como el joined más «\n».
            tsv += "\(copia.createID)\t"
                + "\(nombreLimpio(copia.nombre))\t"
            for (i, campo) in campos.enumerated() {
                if i > 0 { tsv += "," }
                tsv += "\(campo.clave)="
                    + "\(copia.campos[campo.clave] ?? campo.minimo)"
            }
            tsv += "\n"
            salidas += 1
            base.append(contentsOf:
                charInfoAsegurado(de: copia))
        }
        // La cuenta de la cabecera es la de las líneas que
        // salen (sin duplicados), no la de la lista.
        let cuentaReal = UInt32(salidas)
        base[8] = UInt8(cuentaReal & 0xFF)
        base[9] = UInt8(cuentaReal >> 8)
        base[10] = UInt8(cuentaReal >> 16)
        base[11] = UInt8(cuentaReal >> 24)
        return (base, tsv)
    }

    /// Escribe `miis.tsv` y `database.bin` (PNMII1) como el original;
    /// devuelve la ruta de la base para la línea DM_MII_DB del
    /// arranque. Sin Miis escribe la base vacía: el host no lista
    /// ninguno, como sin archivo.
    @discardableResult
    static func guardarBase(_ miis: [Mii]) -> URL? {
        guard let carpeta = carpeta() else { return nil }
        // r144 (06-5): sincronizarBase y lineaEntorno
        // juzgan los enlaces de la pareja, pero guardar
        // directo leía el «anterior» a través de un
        // database.bin/miis.tsv enlace (y el rollback lo
        // reponía dentro) sin decir nada. Enlace en la
        // pareja: no se guarda, como allí.
        guard !PartidasJuegoView.esEnlace(
                  carpeta.appendingPathComponent("database.bin")),
              !PartidasJuegoView.esEnlace(
                  carpeta.appendingPathComponent("miis.tsv"))
        else { return nil }
        let contenido = contenidoBase(miis)
        let base = contenido.base
        // Sin fingir y sin mezclar: si la segunda escritura
        // falla, se repone lo anterior. Y database.bin va
        // primero (r102): es lo que lee el motor y la
        // pantalla sale del estado guardado, así que si la
        // app muere entre las dos escrituras el motor ya
        // lee la lista de la pantalla y solo miis.tsv
        // (sin lector en iOS) queda viejo hasta el
        // siguiente guardado; al revés divergían en
        // silencio.
        let urlTsv = carpeta.appendingPathComponent("miis.tsv")
        let destino = carpeta.appendingPathComponent("database.bin")
        // Acotados: la base de verdad son 100 Miis; un
        // archivo enorme puesto ahí se cargaba entero en
        // cada cambio de la lista solo para poder reponerlo.
        let tsvAnterior = urlTsv.datosSiNoPasaDe(1 << 20)
        let binAnterior = destino.datosSiNoPasaDe(1 << 20)
        // Si un archivo anterior existe pero no se pudo leer
        // entero (enorme o ilegible), no hay rollback posible:
        // escribir encima y fallar en el segundo borraba el
        // anterior en el rollback (nil se leía como «no había»)
        // o dejaba la pareja mezclada. Sin tocar nada y nil,
        // como cualquier otro fallo de guardado.
        let fm = FileManager.default
        guard (tsvAnterior != nil
               || !fm.fileExists(atPath: urlTsv.path)),
              (binAnterior != nil
               || !fm.fileExists(atPath: destino.path))
        else { return nil }
        // La pareja ya es esta lista (r257, 06-2):
        // reimportar los Miis que ya tienes, salir
        // del editor sin tocar nada o repetir el
        // guardado reescribía los dos archivos
        // idénticos, y con el disco justo el aviso
        // decía que la base no se pudo escribir
        // estando ya escrita tal cual. Como
        // sincronizarBase, lo que ya casa no se
        // reescribe.
        if binAnterior == base,
           tsvAnterior == Data(contenido.tsv.utf8) {
            return destino
        }
        // r260 (06-3): r257 solo saltaba con la pareja
        // entera idéntica; con un archivo ya igual y
        // el otro distinto se reescribían los dos, y
        // si fallaba el segundo el rollback reescribía
        // también el que ya estaba bien. Solo se
        // escribe (y se repone) lo que difiere.
        let datosTsv = Data(contenido.tsv.utf8)
        var binEscrito = false
        var tsvEscrito = false
        do {
            if binAnterior != base {
                try base.write(to: destino, options: .atomic)
                binEscrito = true
            }
            if tsvAnterior != datosTsv {
                try contenido.tsv
                    .write(to: urlTsv, atomically: true,
                           encoding: .utf8)
                tsvEscrito = true
            }
            return destino
        } catch {
            if tsvEscrito {
                if let tsvAnterior {
                    try? tsvAnterior.write(
                        to: urlTsv, options: .atomic)
                } else {
                    try? FileManager.default
                        .removeItem(at: urlTsv)
                }
            }
            if binEscrito {
                if let binAnterior {
                    try? binAnterior.write(
                        to: destino, options: .atomic)
                } else {
                    try? FileManager.default
                        .removeItem(at: destino)
                }
            }
            // r273 (06-2): la vuelta atras no se
            // verificaba (gemelo del trio del feed,
            // r268): si reponer un archivo tambien
            // fallaba, la pareja mezclada (bin nuevo
            // con tsv viejo o al reves) quedaba como
            // base buena y sincronizarBase la daba por
            // casada solo si coincidia entera; el motor
            // leia la mezcla. Sin pareja repuesta
            // verificada, fuera los dos: la lista
            // guardada los regenera al sincronizar.
            let repuesto = (binAnterior == nil
                ? !fm.fileExists(atPath: destino.path)
                    && !PartidasJuegoView.esEnlace(destino)
                : destino.datosSiNoPasaDe(1 << 20)
                    == binAnterior)
                && (tsvAnterior == nil
                    ? !fm.fileExists(atPath: urlTsv.path)
                        && !PartidasJuegoView
                            .esEnlace(urlTsv)
                    : urlTsv.datosSiNoPasaDe(1 << 20)
                        == tsvAnterior)
            if !repuesto {
                _ = borrarSoloArchivo(destino)
                _ = borrarSoloArchivo(urlTsv)
            }
            return nil
        }
    }

    /// La base del motor igual a la lista guardada
    /// (r103, 06-7): si guardarBase falló una vez
    /// (disco lleno) o la app murió en el editor tras
    /// guardarse el estado y antes del volcado, nada
    /// la regeneraba y el motor leía la lista vieja
    /// para siempre en silencio. Se llama al abrir
    /// Miis y antes de fijar DM_MII_DB; si ya casa no
    /// se reescribe nada. Falso si no se pudo dejar
    /// igual, para que quien tenga pantalla lo diga
    /// con el aviso de siempre.
    @discardableResult
    static func sincronizarBase(_ miis: [Mii]) -> Bool {
        guard let carpeta = carpeta() else { return false }
        let contenido = contenidoBase(miis)
        let urlTsv = carpeta.appendingPathComponent("miis.tsv")
        let destino = carpeta.appendingPathComponent("database.bin")
        if !PartidasJuegoView.esEnlace(destino),
           !PartidasJuegoView.esEnlace(urlTsv),
           destino.datosSiNoPasaDe(1 << 20) == contenido.base,
           urlTsv.datosSiNoPasaDe(1 << 20)
               == Data(contenido.tsv.utf8) {
            return true
        }
        return guardarBase(miis) != nil
    }

    /// La línea de entorno del arranque, como `OwnEnv` del original.
    /// La pone quien arranca el juego, antes de las líneas del
    /// jugador (las suyas ganan); aquí solo se prepara.
    /// Con la lista guardada, la base se sincroniza
    /// antes de apuntar el motor a ella (06-7); sin
    /// lista (estado ilegible) no se pisa la base que
    /// haya con una vacía inventada.
    static func lineaEntorno(miis: [Mii]? = nil) -> String? {
        // r273 (06-1): el falso se descartaba y con una
        // base anterior en disco se apuntaba al motor a
        // ella: Miis borrados/editados resucitaban en el
        // juego como si la sincronizacion hubiera ido.
        // Sin base sincronizada no hay linea (el aviso
        // ya lo dio guardarBaseYAvisar al editar).
        if let miis, !sincronizarBase(miis) { return nil }
        // Solo si la base existe de verdad: sin Miis guardados no
        // se apunta al motor a un archivo que no está.
        guard let carpeta = carpeta() else { return nil }
        let base = carpeta.appendingPathComponent("database.bin")
        // Como enlace, DM_MII_DB apuntaba a un archivo de
        // fuera y el motor leía esa base, no la guardada.
        guard FileManager.default.fileExists(atPath: base.path),
              !PartidasJuegoView.esEnlace(base)
        else { return nil }
        return "DM_MII_DB=\(base.path)"
    }

    // MARK: - Firmware del jugador: fotos y piezas

    /// Yaz0 deshecho (Yaz0.java): se rechaza lo que no es Yaz0, lo
    /// que pasa del tope y las referencias antes del principio.
    static func yaz0(_ datos: Data, maximo: Int) -> Data? {
        // Sin duplicar a [UInt8] (r91): la foto de
        // firmware admite 4 MiB y se copiaba entera
        // para deshacer 256 KiB.
        let b = datos
        func byte(_ en: Int) -> UInt8 { b[b.startIndex + en] }
        guard b.count >= 16, byte(0) == 0x59,
              byte(1) == 0x61, byte(2) == 0x7A,
              byte(3) == 0x30 else { return nil }
        let tamano = Int(byte(4)) << 24 | Int(byte(5)) << 16
            | Int(byte(6)) << 8 | Int(byte(7))
        guard tamano <= maximo else { return nil }
        var salida: [UInt8] = []
        salida.reserveCapacity(tamano)
        var s = 16
        while salida.count < tamano {
            guard s < b.count else { return nil }
            let banderas = byte(s); s += 1
            for bit in stride(from: 7, through: 0, by: -1)
            where salida.count < tamano {
                if (banderas >> UInt8(bit)) & 1 != 0 {
                    guard s < b.count else { return nil }
                    salida.append(byte(s)); s += 1
                    continue
                }
                guard s + 1 < b.count else { return nil }
                let b1 = Int(byte(s)), b2 = Int(byte(s + 1))
                s += 2
                let distancia = ((b1 & 0x0F) << 8 | b2) + 1
                var n = b1 >> 4
                if n == 0 {
                    guard s < b.count else { return nil }
                    n = Int(byte(s)) + 0x12; s += 1
                } else {
                    n += 2
                }
                let desde = salida.count - distancia
                guard desde >= 0 else { return nil }
                for k in 0..<n where salida.count < tamano {
                    salida.append(salida[desde + k])
                }
            }
        }
        return Data(salida)
    }

    /// Una foto de perfil del firmware (chara/*.szs: 256×256 RGBA en
    /// Yaz0) como imagen, con su fondo transparente.
    static func fotoFirmware(_ datosSzs: Data) -> UIImage? {
        guard let rgba = yaz0(datosSzs, maximo: 256 * 256 * 4),
              rgba.count == 256 * 256 * 4,
              let proveedor = CGDataProvider(data: rgba as CFData),
              let imagen = CGImage(
                width: 256, height: 256, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: 256 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue:
                    CGImageAlphaInfo.last.rawValue),
                provider: proveedor, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: imagen)
    }

    struct PiezasFirmware {
        let texturas: String     // archivo NXTexture*.dat encontrado
        let formas: String       // archivo Shape*.dat encontrado
        let partesTextura: Int
        let partesForma: Int
    }

    /// Comprueba una carpeta miimodel ya extraída del firmware del
    /// jugador (MiiParts.java): el archivo de texturas NFTR y el de
    /// formas NFSR, con sus cuentas de partes. El dibujo 3D exacto
    /// (MiiGl, OpenGL en Android) aún no está en iOS: esto verifica
    /// las piezas y lo declara, no finge el render.
    static func comprobarPiezas(carpeta: URL) -> PiezasFirmware? {
        let fm = FileManager.default
        func primero(_ nombres: [String], magia: [UInt8],
                     minimo: Int) -> String? {
            for nombre in nombres {
                let url = carpeta.appendingPathComponent(nombre)
                let tamano = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard tamano >= minimo, tamano <= 64 << 20,
                      let lector = ModKits.lectorRegular(url)
                else { continue }
                // Cerrar también al rechazar: la rama de
                // magia distinta dejaba el descriptor
                // abierto en cada comprobación.
                let cabecera = try? lector.read(upToCount: 4)
                try? lector.close()
                guard let cabecera,
                      [UInt8](cabecera) == magia
                else { continue }
                return nombre
            }
            return nil
        }
        // NFTR / NFSR en little-endian tal cual los lee MiiParts.
        guard let texturas = primero(
                ["NXTextureMidSRGB.dat", "NXTextureMidLinear.dat",
                 "NXTextureLowSRGB.dat", "NXTextureLowLinear.dat"],
                magia: [0x4E, 0x46, 0x54, 0x52],
                minimo: 0x64 + 0x1C * 327),
              let formas = primero(["ShapeMid.dat", "ShapeHigh.dat"],
                                   magia: [0x4E, 0x46, 0x53, 0x52],
                                   minimo: 0x6C + 0x58 * 857
                                       + 0x48 * 132 + 0x24 * 12),
              fm.fileExists(atPath: carpeta.path)
        else { return nil }
        return PiezasFirmware(
            texturas: texturas, formas: formas,
            partesTextura: [132, 62, 24, 2, 12, 12, 20, 2, 37, 6, 18]
                .reduce(0, +),
            partesForma: [4, 12, 12, 132, 132, 132, 132, 132, 132, 1, 18, 18]
                .reduce(0, +))
    }
}

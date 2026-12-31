import Darwin
import Foundation

/// Puente Swift <-> verificador Rust de kits `.pnk`
/// (`engine/kits/include/PeanutsKits.h`, fork sin JNI del
/// `android-pack-jni` del original sobre los crates `pnk`).
///
/// Veraz por construcción: los símbolos `pnk_*` se buscan en runtime
/// (`dlsym`), así la app compila y corre igual antes y después de que CI
/// enlace `libpeanuts_kits.a` en PeanutsMotor (engine/kits/CI.md). Si la
/// librería aún no está enlazada, cada llamada devuelve
/// `{"ok":false,"code":"no_enlazado",…}` en español; nunca finge que un
/// kit se verificó o se instaló. Cuando la `.a` entre con `-force_load`,
/// este mismo código llama al verificador real sin cambiar una línea.
///
/// Reglas del original: un kit es solo datos, nunca código; nada se
/// descarga aquí (cada función trabaja sobre archivos locales que el
/// jugador ya permitió bajar o importó a mano); un kit sin firmar solo se
/// instala con el «sí» explícito del jugador en su ficha.
enum KitsPnk {
    struct Resultado {
        /// El JSON tal cual lo responde el verificador (o el error
        /// `no_enlazado` de esta capa).
        let json: String
        /// Campos ya leídos al construir (r134-08.11):
        /// esCorrecto/noEnlazado/errorTexto parseaban
        /// el JSON entero en cada acceso —hasta
        /// 32 MiB en el feed— y los llamantes los
        /// leen en cadena (esCorrecto y luego
        /// errorTexto, noEnlazado y luego
        /// errorTexto). Se parsea una vez aquí y
        /// solo se guardan los tres campos.
        let esCorrecto: Bool
        /// Por el campo `code`, no por subcadena: un error
        /// que menciona «no_enlazado» en su texto contaba
        /// como verificador ausente y la confianza guardada
        /// no se exigía al encolar el kit local.
        let noEnlazado: Bool
        /// El `error` del JSON, si lo trae, para decirlo tal cual.
        let errorTexto: String?

        init(json: String) {
            self.json = json
            // Escaneo de primer nivel
            // (r182-08.6), sin parsear la
            // respuesta entera.
            let campos = KitsPnk
                .camposResultado(json)
            esCorrecto = campos?.ok ?? false
            noEnlazado = campos?.noEnlazado ?? false
            let limpio = campos?.error.map {
                KitsPnk.textoFicha($0, maximo: 512)
            }
            errorTexto = (limpio?.isEmpty ?? true)
                ? nil : limpio
        }

        /// Con el diccionario ya parseado
        /// (r153-08.2): verificarDetallado
        /// parseaba la respuesta otra vez
        /// entera (hasta 8 MiB) tras el parseo
        /// de este init, para la misma ficha.
        init(json: String,
             diccionario: [String: Any]?) {
            self.json = json
            esCorrecto = diccionario.map {
                KitsPnk.esBoolJSON($0["ok"], true)
            } ?? false
            noEnlazado = diccionario?["code"] as? String
                == "no_enlazado"
            // En blanco tras sanear no es un motivo
            // (r112-08.12): salía un aviso vacío y el
            // «??» de los llamantes no entraba.
            let limpio = (diccionario?["error"] as? String)
                .map {
                    KitsPnk.textoFicha($0, maximo: 512)
                }
            errorTexto = (limpio?.isEmpty ?? true)
                ? nil : limpio
        }
    }

    private static func diccionarioDe(
        _ json: String) -> [String: Any]? {
        // Profundidad acotada (r205-08.1):
        // era el único JSONSerialization
        // de kits sin la guarda que el
        // resto ya aplica antes de
        // parsear; la respuesta real del
        // verificador es llana.
        guard let datos = json.data(using: .utf8),
              !ValorJSON.anidamientoExcesivo(datos)
        else { return nil }
        return (try? JSONSerialization
            .jsonObject(with: datos))
            as? [String: Any]
    }

    /// ok/code/error de primer nivel sin
    /// copiar ni parsear la respuesta
    /// entera (r182-08.6): diccionarioDe
    /// copiaba el JSON a Data y lo
    /// parseaba entero solo para tres
    /// campos —en la respuesta del feed
    /// hasta 32 MiB por Resultado—.
    /// Escaneo acotado de claves de
    /// primer nivel, como
    /// trae_ok_primer_nivel de r181,
    /// saltando valores ajenos sin
    /// asignar y validando su gramática;
    /// claves duplicadas, manda la
    /// última, como JSONSerialization.
    /// nil si no es un objeto JSON
    /// legible, el mismo veredicto que
    /// el diccionario nil de antes.
    private static func camposResultado(
        _ json: String)
        -> (ok: Bool, noEnlazado: Bool,
            error: String?)? {
        let escaneado = json.utf8
            .withContiguousStorageIfAvailable {
                escanearCamposResultado($0)
            }
        if let escaneado {
            return escaneado
        }
        // Sin almacenamiento contiguo
        // (cadena puenteada): el camino
        // de siempre.
        guard let diccionario = diccionarioDe(json)
        else { return nil }
        return (esBoolJSON(diccionario["ok"], true),
                diccionario["code"] as? String
                    == "no_enlazado",
                diccionario["error"] as? String)
    }

    private static func escanearCamposResultado(
        _ b: UnsafeBufferPointer<UInt8>)
        -> (ok: Bool, noEnlazado: Bool,
            error: String?)? {
        var i = 0
        func blancos() {
            while i < b.count,
                  b[i] == 32 || b[i] == 9
                    || b[i] == 10 || b[i] == 13 {
                i += 1
            }
        }
        func hex4(_ pos: Int) -> UInt32? {
            guard pos + 4 <= b.count else {
                return nil
            }
            var valor: UInt32 = 0
            for k in 0..<4 {
                let c = b[pos + k]
                let digito: UInt32
                switch c {
                case 48...57: digito = UInt32(c - 48)
                case 65...70: digito = UInt32(c - 55)
                case 97...102: digito = UInt32(c - 87)
                default: return nil
                }
                valor = valor * 16 + digito
            }
            return valor
        }
        // Cadena desde su comilla: tramo
        // de contenido y si trae escapes;
        // i queda tras la comilla final.
        func cadena()
            -> (inicio: Int, fin: Int,
                escapes: Bool)? {
            guard i < b.count, b[i] == 34 else {
                return nil
            }
            i += 1
            let inicio = i
            var escapes = false
            while i < b.count {
                let c = b[i]
                if c == 34 {
                    let fin = i
                    i += 1
                    return (inicio, fin, escapes)
                }
                if c < 0x20 { return nil }
                if c == 92 {
                    escapes = true
                    guard i + 1 < b.count else {
                        return nil
                    }
                    let escape = b[i + 1]
                    if escape == 117 {
                        guard hex4(i + 2) != nil
                        else { return nil }
                        i += 6
                    } else if escape == 34
                        || escape == 92
                        || escape == 47
                        || escape == 98
                        || escape == 102
                        || escape == 110
                        || escape == 114
                        || escape == 116 {
                        // Sin literal por escape
                        // (r190-08.10): el array se
                        // construía por escape de
                        // una respuesta artesanal
                        // de hasta 32 MiB. Mismos
                        // escapes válidos.
                        i += 2
                    } else {
                        return nil
                    }
                } else {
                    i += 1
                }
            }
            return nil
        }
        // ¿El tramo desescapado es el
        // objetivo ASCII? Sin asignar más
        // que el objetivo: en cuanto pasa
        // de su largo o sale no ASCII, no
        // es. La gramática ya la validó
        // cadena().
        // Objetivo como texto, sin montar
        // su [UInt8] por llamada
        // (r185-08.7): Array("true".utf8)
        // y gemelos asignaban por literal
        // y clave del escaneo, también
        // en los valores anidados del
        // feed (5 000 entradas). Mismo
        // veredicto.
        func esObjetivo(
            _ tramo: (inicio: Int, fin: Int,
                      escapes: Bool),
            _ objetivo: String) -> Bool {
            var pos = tramo.inicio
            // Sin array de salida
            // (r191-08.4): se asignaba y
            // crecía por clave comparada
            // y la igualdad se miraba al
            // final; se compara byte a
            // byte contra el objetivo y se
            // para en el primer desacuerdo.
            // Mismo veredicto.
            var objetivoBytes =
                objetivo.utf8.makeIterator()
            while pos < tramo.fin {
                var valor: UInt32
                if b[pos] == 92 {
                    let escape = b[pos + 1]
                    pos += 2
                    switch escape {
                    case 34: valor = 34
                    case 92: valor = 92
                    case 47: valor = 47
                    case 98: valor = 8
                    case 102: valor = 12
                    case 110: valor = 10
                    case 114: valor = 13
                    case 116: valor = 9
                    case 117:
                        valor = hex4(pos) ?? 0
                        pos += 4
                        if (0xD800..<0xDC00)
                            .contains(valor),
                           pos + 6 <= tramo.fin,
                           b[pos] == 92,
                           b[pos + 1] == 117,
                           let bajo = hex4(pos + 2),
                           (0xDC00..<0xE000)
                            .contains(bajo) {
                            valor = 0x10000
                                + ((valor - 0xD800) << 10)
                                + (bajo - 0xDC00)
                            pos += 6
                        }
                    default: return false
                    }
                } else if b[pos] < 128 {
                    valor = UInt32(b[pos])
                    pos += 1
                } else {
                    return false
                }
                guard valor < 128,
                      objetivoBytes.next()
                          == UInt8(valor)
                else { return false }
            }
            return objetivoBytes.next() == nil
        }
        func decodificar(
            _ tramo: (inicio: Int, fin: Int,
                      escapes: Bool)) -> String {
            if !tramo.escapes {
                return String(
                    decoding: b[tramo.inicio..<tramo.fin],
                    as: UTF8.self)
            }
            var bytes: [UInt8] = []
            // Reserva del tramo
            // (r191-08.4): el error
            // desescapado crecía por
            // duplicación desde vacío.
            // Mismo texto.
            bytes.reserveCapacity(
                tramo.fin - tramo.inicio)
            var pos = tramo.inicio
            while pos < tramo.fin {
                if b[pos] != 92 {
                    // Tramo en bloque
                    // (r198-08.8): append por
                    // byte en el error
                    // desescapado, hasta
                    // 32 MiB por Resultado.
                    // Mismo texto.
                    var finTramo = pos + 1
                    while finTramo < tramo.fin,
                          b[finTramo] != 92 {
                        finTramo += 1
                    }
                    bytes.append(
                        contentsOf: b[pos..<finTramo])
                    pos = finTramo
                    continue
                }
                let escape = b[pos + 1]
                pos += 2
                var valor: UInt32
                switch escape {
                case 34: valor = 34
                case 92: valor = 92
                case 47: valor = 47
                case 98: valor = 8
                case 102: valor = 12
                case 110: valor = 10
                case 114: valor = 13
                case 116: valor = 9
                case 117:
                    valor = hex4(pos) ?? 0xFFFD
                    pos += 4
                    if (0xD800..<0xDC00)
                        .contains(valor) {
                        if pos + 6 <= tramo.fin,
                           b[pos] == 92,
                           b[pos + 1] == 117,
                           let bajo = hex4(pos + 2),
                           (0xDC00..<0xE000)
                            .contains(bajo) {
                            valor = 0x10000
                                + ((valor - 0xD800) << 10)
                                + (bajo - 0xDC00)
                            pos += 6
                        } else {
                            valor = 0xFFFD
                        }
                    } else if (0xDC00..<0xE000)
                        .contains(valor) {
                        valor = 0xFFFD
                    }
                default: valor = 0xFFFD
                }
                if valor < 0x80 {
                    bytes.append(UInt8(valor))
                } else if valor < 0x800 {
                    bytes.append(
                        UInt8(0xC0 | (valor >> 6)))
                    bytes.append(
                        UInt8(0x80 | (valor & 0x3F)))
                } else if valor < 0x10000 {
                    bytes.append(
                        UInt8(0xE0 | (valor >> 12)))
                    bytes.append(UInt8(
                        0x80 | ((valor >> 6) & 0x3F)))
                    bytes.append(
                        UInt8(0x80 | (valor & 0x3F)))
                } else {
                    bytes.append(
                        UInt8(0xF0 | (valor >> 18)))
                    bytes.append(UInt8(
                        0x80 | ((valor >> 12) & 0x3F)))
                    bytes.append(UInt8(
                        0x80 | ((valor >> 6) & 0x3F)))
                    bytes.append(
                        UInt8(0x80 | (valor & 0x3F)))
                }
            }
            return String(decoding: bytes,
                          as: UTF8.self)
        }
        func literal(_ objetivo: String) -> Bool {
            // Largo una vez (r192-08.10):
            // utf8.count se contaba en la
            // guarda y otra vez al avanzar,
            // por literal del escaneo.
            // Mismo veredicto y avance.
            let bytesObjetivo = objetivo.utf8
            let largo = bytesObjetivo.count
            guard i + largo <= b.count
            else { return false }
            for (k, byte) in bytesObjetivo.enumerated()
            where b[i + k] != byte {
                return false
            }
            i += largo
            return true
        }
        func numero() -> Bool {
            if i < b.count, b[i] == 45 { i += 1 }
            guard i < b.count,
                  (48...57).contains(b[i])
            else { return false }
            if b[i] == 48 {
                i += 1
            } else {
                while i < b.count,
                      (48...57).contains(b[i]) {
                    i += 1
                }
            }
            if i < b.count, b[i] == 46 {
                i += 1
                guard i < b.count,
                      (48...57).contains(b[i])
                else { return false }
                while i < b.count,
                      (48...57).contains(b[i]) {
                    i += 1
                }
            }
            if i < b.count,
               b[i] == 101 || b[i] == 69 {
                i += 1
                if i < b.count,
                   b[i] == 43 || b[i] == 45 {
                    i += 1
                }
                guard i < b.count,
                      (48...57).contains(b[i])
                else { return false }
                while i < b.count,
                      (48...57).contains(b[i]) {
                    i += 1
                }
            }
            return true
        }
        // Valor ajeno saltado validando
        // su gramática, sin asignar.
        func valor(_ profundidad: Int) -> Bool {
            blancos()
            guard i < b.count else { return false }
            switch b[i] {
            case 34:
                return cadena() != nil
            case 123:
                // r205-08.2: tope como jsonAcotado.
                guard profundidad < 128 else {
                    return false
                }
                i += 1
                blancos()
                if i < b.count, b[i] == 125 {
                    i += 1
                    return true
                }
                while true {
                    blancos()
                    guard cadena() != nil else {
                        return false
                    }
                    blancos()
                    guard i < b.count, b[i] == 58
                    else { return false }
                    i += 1
                    guard valor(profundidad + 1)
                    else { return false }
                    blancos()
                    if i < b.count, b[i] == 44 {
                        i += 1
                        continue
                    }
                    if i < b.count, b[i] == 125 {
                        i += 1
                        return true
                    }
                    return false
                }
            case 91:
                // r205-08.2: tope como jsonAcotado.
                guard profundidad < 128 else {
                    return false
                }
                i += 1
                blancos()
                if i < b.count, b[i] == 93 {
                    i += 1
                    return true
                }
                while true {
                    guard valor(profundidad + 1)
                    else { return false }
                    blancos()
                    if i < b.count, b[i] == 44 {
                        i += 1
                        continue
                    }
                    if i < b.count, b[i] == 93 {
                        i += 1
                        return true
                    }
                    return false
                }
            case 116:
                return literal("true")
            case 102:
                return literal("false")
            case 110:
                return literal("null")
            default:
                return numero()
            }
        }

        blancos()
        guard i < b.count, b[i] == 123 else {
            return nil
        }
        i += 1
        var ok = false
        var noEnlazado = false
        var errorTramo: (inicio: Int, fin: Int,
                         escapes: Bool)?
        blancos()
        if i < b.count, b[i] == 125 {
            i += 1
        } else {
            while true {
                blancos()
                guard let clave = cadena() else {
                    return nil
                }
                blancos()
                guard i < b.count, b[i] == 58 else {
                    return nil
                }
                i += 1
                blancos()
                guard i < b.count else { return nil }
                if esObjetivo(clave, "ok") {
                    if b[i] == 116 {
                        guard literal("true")
                        else { return nil }
                        ok = true
                    } else {
                        guard valor(1) else {
                            return nil
                        }
                        ok = false
                    }
                } else if esObjetivo(clave, "code") {
                    if b[i] == 34 {
                        guard let texto = cadena()
                        else { return nil }
                        noEnlazado = esObjetivo(
                            texto, "no_enlazado")
                    } else {
                        guard valor(1) else {
                            return nil
                        }
                        noEnlazado = false
                    }
                } else if esObjetivo(clave, "error") {
                    if b[i] == 34 {
                        guard let texto = cadena()
                        else { return nil }
                        errorTramo = texto
                    } else {
                        guard valor(1) else {
                            return nil
                        }
                        errorTramo = nil
                    }
                } else {
                    guard valor(1) else {
                        return nil
                    }
                }
                blancos()
                if i < b.count, b[i] == 44 {
                    i += 1
                    continue
                }
                if i < b.count, b[i] == 125 {
                    i += 1
                    break
                }
                return nil
            }
        }
        blancos()
        guard i == b.count else { return nil }
        return (ok, noEnlazado,
                errorTramo.map(decodificar))
    }

    /// Texto de ficha saneado y acotado: `textoAcotado` solo
    /// truncaba bytes y un nombre/versión con saltos o bidi
    /// (U+202E…) falsificaba líneas de la ficha y de la
    /// tarjeta de consentimiento, pese al comentario que
    /// decía «saneados, no solo truncados» (r49). Espejo de
    /// `ConstructorJuego.textoSeguro`, que vive en una clase
    /// @MainActor y no se puede llamar desde aquí.
    // Blancos una vez (r194-08.8): el
    // conjunto se construía en cada
    // textoFicha, por campo de cada kit.
    private static let blancosFicha =
        CharacterSet.whitespacesAndNewlines

    /// Blanco de whitespacesAndNewlines por
    /// valor (r195-08.2): CharacterSet.contains
    /// por escalar en cada pasada de textoFicha
    /// y limpio/textoNoVacio del feed (5 000
    /// entradas, campos de megas de blancos).
    /// El conjunto es White_Space de Unicode:
    /// tab/LF/VT/FF/CR, espacio, NEL, NBSP,
    /// Ogham, U+2000-200A, LS/PS, U+202F,
    /// U+205F y U+3000. Mismo veredicto.
    static func esBlancoSaneado(_ valor: UInt32)
        -> Bool {
        switch valor {
        case 0x09...0x0D, 0x20, 0x85, 0xA0,
             0x1680, 0x2000...0x200A, 0x2028,
             0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    static func textoFicha(_ texto: String, maximo: Int) -> String {
        // El blanco/controles del principio no se
        // comen el tope (r112-08.13): acotar primero
        // y recortar después dejaba el nombre vacío
        // con 128 saltos delante, como limpio del
        // feed ya evita.
        var recortado = ""
        var bytes = 0
        var empezado = false
        var marcasSeguidas = 0
        var puntuacionSeguida = 0  // r128-08.19: contador propio
        var modificadorasSeguidas = 0  // r128-08.20: contador propio
        var numerosSeguidos = 0  // r127-08.19: contador propio, no compartido
        for escalar in texto.unicodeScalars {
            // Tope lleno, fuera (r136-08.11): los
            // invisibles de detrás seguían
            // recorriéndose enteros (megabytes de
            // espacios/Cf tras 512 bytes buenos)
            // sin poder añadir ya nada.
            if bytes >= maximo { break }
            // Categoría una vez por escalar
            // (r150-08.1): se consultaba hasta
            // cuatro veces (inicio, contadores e
            // invisible) y un texto de megas de
            // invisibles/marcas, que no llenan el
            // tope, se recorría entero con ellas.
            let categoria =
                escalar.properties.generalCategory
            if !empezado {
                // Cf/uso privado/sin asignar/marca
                // inicial tampoco se comen el tope
                // (r116-08.11), gemelo del blanco
                // inicial: 128 bytes de U+13430 o
                // marcas delante de «Kit» dejaban el
                // nombre vacío aunque el texto bueno
                // venía detrás.
                if escalar.value < 0x20
                    || (0x7f...0x9f).contains(escalar.value)
                    // Los que la segunda pasada
                    // vuelve espacio tampoco
                    // se comen el tope
                    // (r118-08.11), gemelo de
                    // r117-08.11: U+2028/2029,
                    // rellenos Hangul y
                    // U+034F/U+17B4/U+17B5
                    // contaban sus bytes y el
                    // texto bueno de detrás
                    // salía cortado.
                    || [0x2028, 0x2029, 0x115F,
                        0x1160, 0x3164, 0xFFA0,
                        0x034F, 0x17B4, 0x17B5,
                        // Blancos que no son
                        // blanco (r120-08.12):
                        // U+2800/U+FFFC se pintan
                        // en blanco y se comían
                        // el tope como los
                        // rellenos de arriba.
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
                    || Self.esBlancoSaneado(escalar.value)
                    || [.format, .privateUse,
                        .unassigned, .nonspacingMark,
                        .spacingMark, .enclosingMark,
                        // Modificadoras/regionales
                        // abriendo tampoco empiezan
                        // (r123-08.19), como en limpio.
                        .modifierLetter,
                        .modifierSymbol,
                        // Puntuación/símbolos abriendo
                        // tampoco empiezan
                        // (r124-08.19), como en limpio.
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
            // Invisibles internos tampoco se comen
            // el tope (r117-08.11), gemelo de
            // r116-08.11 dentro del texto: «K» +
            // 128 bytes de Cf/uso privado/marcas
            // tras un espacio + «it» salía «K»,
            // aunque el texto bueno venía detrás.
            // Se deja un solo espacio, como el
            // saneado de abajo los volvía espacio.
            // Blancos internos repetidos
            // tampoco (r119-08.11): «K» +
            // 128 espacios/NBSP + «it»
            // salía «K» recortado, como
            // los invisibles de r117.
            // Marcas combinadas repetidas
            // tampoco (r120-08.11),
            // gemelo dentro del texto:
            // «K» + 128 marcas + «it»
            // salía «K» y la pila
            // disfrazaba la letra; más
            // de cuatro seguidas fuera.
            // Modificadoras repetidas
            // tampoco (r121-08.12),
            // gemelo de las marcas de
            // r120-08.11: «K» + 128
            // ʰ/ˣ se comían el tope y
            // disfrazaban la letra.
            // Regionales repetidos
            // tampoco (r122-08.12),
            // gemelo de las
            // modificadoras de
            // r121-08.12: 64 banderas
            // delante se comían el tope.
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
                // (r126-08.19), como en limpio.
                // Contador propio (r127-08.19),
                // como en limpio: compartido,
                // «Kit!!!!» + la fecha perdía
                // dígitos.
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
                || Self.esBlancoSaneado(escalar.value)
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
                || [.format, .privateUse, .unassigned]
                    .contains(categoria)
                || (recortado.unicodeScalars.last
                        == " "
                    && [.nonspacingMark, .spacingMark,
                        .enclosingMark].contains(
                        categoria))
            if invisible {
                if recortado.unicodeScalars.last != " ",
                   bytes + 1 <= maximo {
                    bytes += 1
                    recortado.unicodeScalars.append(" ")
                }
                continue
            }
            // Coste por rango, sin asignar una
            // cadena por escalar (r149-08.1),
            // como limpio/campoMaquina (r148-08.6).
            let coste = escalar.value < 0x80 ? 1
                : escalar.value < 0x800 ? 2
                : escalar.value < 0x10000 ? 3 : 4
            guard bytes + coste <= maximo else { break }
            bytes += coste
            recortado.unicodeScalars.append(escalar)
        }
        var limpio = ""
        // Sin recortar limpio entero por escalar
        // (r137-08.12): la condición de marca
        // inicial lo recortaba en cada vuelta
        // (O(n²) con el tope de 512, y ultimoError
        // lo paga por render). Equivale a que lo
        // recortado no quede vacío.
        var limpioTieneTexto = false
        for escalar in recortado.unicodeScalars {
            let categoria =
                escalar.properties.generalCategory
            if escalar.value < 0x20 || (0x7f...0x9f).contains(escalar.value)
                || (0x200b...0x200f).contains(escalar.value)
                || [0x00ad, 0x180e, 0x2060, 0xfeff].contains(escalar.value)
                || (0x202a...0x202e).contains(escalar.value)
                || (0x2066...0x2069).contains(escalar.value)
                // r50: ALM bidi, invisibles U+2061-2064,
                // formato obsoleto U+206A-206F, tags
                // U+E0001/E0020-E007F y demás invisibles
                // que escapaban a la lista común.
                || (0x180b...0x180d).contains(escalar.value)
                || (0x2061...0x2064).contains(escalar.value)
                || (0x206a...0x206f).contains(escalar.value)
                || (0xfff9...0xfffb).contains(escalar.value)
                // Selectores de variación (r114-08.15):
                // la lista común los deja fuera y un
                // nombre/versión/faltan con U+FE0F o
                // U+E0100 se pintaba disfrazado en la
                // ficha y el diálogo.
                || (0xfe00...0xfe0f).contains(escalar.value)
                || (0xe0100...0xe01ef).contains(escalar.value)
                // Uso privado/sin asignar (r114-08.15):
                // el glifo que la fuente le dé, o una
                // caja, no es el texto de la ficha.
                || categoria
                    == .privateUse
                || categoria
                    == .unassigned
                // Formato Cf fuera de la lista de
                // arriba (r115-08.11), gemelo de
                // r114-08.15: U+13430/U+0600/U+0890
                // dentro del nombre se leían como
                // otro nombre en fila y diálogo.
                || categoria
                    == .format
                // Marca combinada abriendo el texto
                // (r115-08.11): «\u{301}Kit» se
                // pintaba con el acento sobre la
                // comilla del diálogo. Solo al
                // principio (tras lo ya saneado a
                // espacio): dentro, es del nombre.
                || (!limpioTieneTexto
                    && [.nonspacingMark, .spacingMark,
                        .enclosingMark].contains(
                        categoria))
                || (0xe0020...0xe007f).contains(escalar.value)
                || [0x034f, 0x061c, 0x115f, 0x1160, 0x17b4,
                    0x17b5, 0x3164, 0xffa0, 0xe0001,
                    0x2800, 0xfffc,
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
                || escalar.value == 0x2028 || escalar.value == 0x2029 {
                limpio.unicodeScalars.append(Unicode.Scalar(UInt8(0x20)))
            } else {
                limpio.unicodeScalars.append(escalar)
                if !Self.esBlancoSaneado(escalar.value) {
                    limpioTieneTexto = true
                }
            }
        }
        // Sin blanco en los extremos (r111-08.15):
        // los controles se vuelven espacios y un
        // nombre «\nKit\n» se pintaba « Kit » en la
        // ficha y en el diálogo.
        // Sin copia sin blanco en los bordes
        // (r177-08.9), como limpio del feed.
        // El conjunto ya montado
        // (r183-08.8): CharacterSet se
        // reconstruía dos veces por
        // campo saneado. Mismo recorte.
        if let primero = limpio.unicodeScalars.first,
           let ultimo = limpio.unicodeScalars.last,
           !Self.esBlancoSaneado(primero.value),
           !Self.esBlancoSaneado(ultimo.value) {
            return limpio
        }
        // Conjunto ya montado (r195-08.5):
        // .whitespacesAndNewlines lo
        // reconstruía al recortar.
        return limpio.trimmingCharacters(
            in: blancosFicha)
    }

    /// Bool de un JSON sin que un número se lea como bool:
    /// `NSNumber(1) as? Bool` es true por bridging, y un
    /// `ok: 1` del verificador contaba como correcto aquí
    /// mientras el packer exige `ok is True` exacto.
    /// Primer byte del objCType sin asignar un
    /// String (r151-08.4): esBoolJSON/
    /// enteroJSON construían la cadena y un
    /// array literal por campo y entrada del
    /// feed (5 000), y textoJSONOrg, por
    /// número. El tipo es un carácter («c»,
    /// «B», «d»…): manda ese byte.
    static func tipoJSON(_ numero: NSNumber) -> UInt8 {
        UInt8(bitPattern: numero.objCType.pointee)
    }

    static func esBoolJSON(_ valor: Any?, _ esperado: Bool) -> Bool {
        guard let numero = valor as? NSNumber
        else { return false }
        let tipo = tipoJSON(numero)
        guard tipo == 99 || tipo == 66  // c/B, r123-08.18
        else { return false }
        return numero.boolValue == esperado
    }

    /// Entero de un JSON sin que un booleano se lea como
    /// número: `false` como tier_level valía 0 (oficial) y
    /// un kit sin firmar se instalaba sin el sí del jugador.
    static func enteroJSON(_ valor: Any?) -> Int64? {
        // Ni bool ("c") ni double/float ("d"/"f"): un
        // tier_level 0.0 concedía oficial aquí y el packer
        // (type int exacto) lo leía tier 2; el JSON del
        // verificador trae enteros de verdad.
        // Sin array literal por campo
        // (r189-08.6): contains construía
        // la lista de tipos por entero del
        // feed (5 000 entradas). Mismo
        // rechazo c/B/d/f.
        guard let numero = valor as? NSNumber
        else { return nil }
        let tipo = tipoJSON(numero)
        switch tipo {
        case 99, 66, 100, 102:  // c/B/d/f, r123-08.18
            return nil
        default:
            break
        }
        // Exacto, sin pasar por Double (r236-08.1):
        // un entero de 2^53+1 se redondeaba a 2^53 y
        // entraba como otro serial/tamaño. Fuera de
        // ±2^53 se rechaza, como antes.
        if tipo == 81 {  // Q
            let sinSigno = numero.uint64Value
            guard sinSigno <= 9_007_199_254_740_992
            else { return nil }
            return Int64(sinSigno)
        }
        let entero = numero.int64Value
        guard entero >= -9_007_199_254_740_992,
              entero <= 9_007_199_254_740_992
        else { return nil }
        return entero
    }

    /// La ficha de un kit ya leída por el verificador (`pnk_verificar`),
    /// con los campos que la instalación necesita decidir: de qué juego
    /// es, su nivel de confianza y lo que pide y esta app no tiene.
    struct Verificacion {
        let correcto: Bool
        let titleID: String
        let nombre: String
        let version: String
        /// 0 oficial, 1 creador de confianza, 2 local o sin firmar.
        /// Ante la duda, 2: el nivel que pide el sí del jugador.
        let nivelConfianza: Int
        let faltan: [String]
        let error: String?
    }

    /// Característica de kit (`[abi] needs`) en español
    /// para la ficha y los avisos (r247-08.1): salía el
    /// id crudo («gfx.vulkan») en medio del texto en
    /// español. Las conocidas son las de FEATURES y
    /// FEATURES_NO_IOS del verificador; el id queda
    /// entre paréntesis para poder citarlo, y una
    /// desconocida sale tal cual, sin inventar.
    static func textoCaracteristica(_ id: String) -> String {
        switch id {
        case "kit.options":
            return "opciones del kit (kit.options)"
        case "kit.recommend":
            return "recomendaciones del kit (kit.recommend)"
        case "gfx.metal":
            return "gráficos Metal (gfx.metal)"
        case "companion.panel":
            return "panel companion (companion.panel)"
        case "gfx.vulkan":
            return "gráficos Vulkan (gfx.vulkan)"
        case "driver.turnip":
            return "driver Turnip (driver.turnip)"
        case "gfx.lsfg":
            return "generación de fotogramas LSFG (gfx.lsfg)"
        case "companion.second-screen":
            return "companion en segunda pantalla "
                + "(companion.second-screen)"
        default:
            return id
        }
    }

    /// Lista de faltantes ya en español (r247-08.1).
    static func textoFaltan(_ faltan: [String]) -> String {
        // Enumeración en español (r252-08.3): la
        // última va con «y», no con coma («Falta:
        // gráficos Vulkan, driver Turnip y
        // opciones del kit»), y el «y N más» que
        // ya trae su «y» no lo duplica.
        // Sin repetidos (r256-08.5): un
        // faltante duplicado del
        // verificador salía «Falta:
        // gráficos Vulkan y gráficos
        // Vulkan»; la primera forma manda
        // y el orden no cambia. El «y N
        // más» de cola no se deduplica
        // contra un faltante de verdad.
        var textos: [String] = []
        for indice in faltan.indices {
            // Vacío no enumera (r257-08.4): un
            // faltante en blanco salía «Falta: .»
            // o «…,  y …» en la lista en español.
            let crudo = faltan[indice]
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
            if crudo.isEmpty { continue }
            let texto = textoCaracteristica(crudo)
            if indice == faltan.count - 1,
               texto.hasPrefix("y ") {
                textos.append(texto)
            } else if !textos.contains(texto) {
                textos.append(texto)
            }
        }
        guard let ultimo = textos.last else { return "" }
        if textos.count == 1 { return ultimo }
        let previos = textos.dropLast()
            .joined(separator: ", ")
        if ultimo.hasPrefix("y ") {
            return previos + " " + ultimo
        }
        // «e» ante i-/hi- (r255-08.5):
        // un faltante desconocido que
        // empieza por i («input…») salía
        // «… y input…» en la enumeración
        // en español; ante hie- va «y».
        let bajo = ultimo.lowercased()
        let conjuncion = bajo.hasPrefix("i")
            || bajo.hasPrefix("í")
            || (bajo.hasPrefix("hi")
                && !bajo.hasPrefix("hie")
                && !bajo.hasPrefix("hié"))
            ? " e " : " y "
        return previos + conjuncion + ultimo
    }

    /// Nivel de confianza de un texto/número del verificador o del
    /// feed (`tier`/`tier_level` del original): `official` 0,
    /// `trusted_creator`/`trusted` 1, cualquier otra cosa 2.
    /// «fixes» como equalsIgnoreCase de
    /// Java (r195-08.6): uppercased()
    /// copiaba el title_id por fila del
    /// feed/eval y otra vez en la ficha.
    /// Cinco escalares y cada uno sube a
    /// F/I/X/E/S solo desde f/F, i/I/ı
    /// (U+0131), x/X, e/E y s/S/ſ
    /// (U+017F); una ligadura que expande
    /// (ﬁ) no casa, como allí. El tope de
    /// bytes va primero: 5 unidades UTF-16
    /// son como mucho 15 bytes.
    static func esFixes(_ id: String) -> Bool {
        guard id.utf8.prefix(16).count <= 15
        else { return false }
        var posicion = 0
        for escalar in id.unicodeScalars {
            let v = escalar.value
            let casa: Bool
            switch posicion {
            case 0: casa = v == 70 || v == 102
            case 1: casa = v == 73 || v == 105
                || v == 0x131
            case 2: casa = v == 88 || v == 120
            case 3: casa = v == 69 || v == 101
            case 4: casa = v == 83 || v == 115
                || v == 0x17F
            default: return false
            }
            guard casa else { return false }
            posicion += 1
        }
        return posicion == 5
    }

    static func nivelConfianza(texto: String?, nivel: Int?) -> Int {
        // Solo espacio/tab, espejo exacto del packer: con
        // .whitespaces un NBSP concedía aquí y no allí.
        // Recorte por índices y tope antes de bajar
        // a minúsculas (r148-08.5): un tier artesanal
        // de megas se copiaba y bajaba entero para
        // no casar con ninguna etiqueta. La más
        // larga («trusted_creator») tiene 15
        // escalares y lowercased() no borra ninguno:
        // más de 60 bytes recortados son más de 15
        // escalares seguro. En corto, lowercased()
        // como siempre (la K Kelvin baja a «k»).
        var vacio = true
        var porTexto = 2
        if let texto {
            let bytes = texto.utf8
            var inicio = bytes.startIndex
            while inicio < bytes.endIndex,
                  bytes[inicio] == 32
                      || bytes[inicio] == 9 {
                inicio = bytes.index(after: inicio)
            }
            var fin = bytes.endIndex
            while fin > inicio {
                let anterior = bytes.index(before: fin)
                guard bytes[anterior] == 32
                        || bytes[anterior] == 9
                else { break }
                fin = anterior
            }
            vacio = inicio == fin
            // Distancia acotada (r174-08.5):
            // distance recorría el tier
            // recortado entero (megas) solo
            // para mirar si pasaba de 60.
            if !vacio,
               texto[inicio..<fin].utf8.prefix(61).count
                   <= 60 {
                // Ya en minúsculas ASCII no se
                // copia ni se baja (r179-08.10):
                // «official»/«trusted», lo normal
                // por entrada del feed (5 000), se
                // copiaba a String y se bajaba
                // para casar tal cual. Con
                // mayúsculas o no ASCII manda el
                // lowercased de siempre.
                let tramo = texto[inicio..<fin]
                if tramo.utf8.allSatisfy({
                    $0 < 128 && !(65...90).contains($0)
                }) {
                    switch tramo {
                    case "official", "tier0":
                        porTexto = 0
                    case "trusted_creator", "trusted",
                         "tier1":
                        porTexto = 1
                    default: porTexto = 2
                    }
                } else {
                    switch String(tramo).lowercased() {
                    case "official", "tier0":
                        porTexto = 0
                    case "trusted_creator", "trusted",
                         "tier1":
                        porTexto = 1
                    default: porTexto = 2
                    }
                }
            }
        }
        guard let nivel, (0...2).contains(nivel) else {
            return porTexto
        }
        // Si texto y número discrepan manda el peor: un
        // «unsigned» con tier_level 0 se instalaba como
        // oficial sin el sí del jugador.
        return vacio ? nivel : max(nivel, porTexto)
    }

    private typealias FnVersion = @convention(c) () -> UnsafePointer<CChar>?
    private typealias FnJson = @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias FnJson1 = @convention(c) (UnsafePointer<CChar>?)
        -> UnsafeMutablePointer<CChar>?
    private typealias FnJson2 = @convention(c) (UnsafePointer<CChar>?,
                                                UnsafePointer<CChar>?)
        -> UnsafeMutablePointer<CChar>?
    private typealias FnInstalar = @convention(c) (UnsafePointer<CChar>?,
                                                   UnsafePointer<CChar>?,
                                                   Int32)
        -> UnsafeMutablePointer<CChar>?
    private typealias FnConfianza = @convention(c) (UnsafePointer<UInt8>?, UInt,
                                                    UnsafePointer<UInt8>?, UInt,
                                                    UnsafePointer<UInt8>?, UInt,
                                                    Int64, Int64)
        -> UnsafeMutablePointer<CChar>?
    private typealias FnFeed = @convention(c) (UnsafePointer<CChar>?,
                                               UnsafePointer<CChar>?,
                                               UnsafePointer<CChar>?,
                                               UnsafePointer<CChar>?)
        -> UnsafeMutablePointer<CChar>?
    // size_t de la C ABI es UInt, no Int (r123-08.15): el tipo declarado no era el del encabezado.
    private typealias FnFeedConfianza = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        UnsafePointer<UInt8>?, UInt,
        UnsafePointer<UInt8>?, UInt,
        UnsafePointer<UInt8>?, UInt,
        Int64, Int64) -> UnsafeMutablePointer<CChar>?
    private typealias FnCerrojo = @convention(c) () -> Void
    private typealias FnLiberar = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    private static let argumentoInvalido = Resultado(
        json: "{\"ok\":false,\"code\":\"argumento_invalido\","
            + "\"error\":\"La ruta o el texto trae un carácter NUL y no se usa.\"}"
    )

    /// withCString truncaría en el NUL en silencio y se
    /// verificaría/instalaría otra ruta de la mostrada.
    private static func sinNUL(_ textos: String...) -> Bool {
        // Por bytes (r151-08.3): contains("\0")
        // busca por grafemas y el feed/runtime
        // que pasa por aquí pesa megas; el byte
        // 0 solo aparece en U+0000.
        textos.allSatisfy { !$0.utf8.contains(0) }
    }

    private static let noEnlazado = Resultado(
        json: "{\"ok\":false,\"code\":\"no_enlazado\","
            + "\"error\":\"El verificador de kits .pnk aún no está enlazado en esta compilación.\"}"
    )

    /// ¿Está `libpeanuts_kits.a` enlazada en esta compilación?
    /// Con los símbolos núcleo (r133-08.11): solo
    /// pnk_version decía «enlazado» aunque faltara
    /// verificar/instalar/confianza y cada llamada
    /// muriera luego como no_enlazado. Solo se mira
    /// que existan (dlsym), no se llaman aquí; gpu y
    /// características son prescindibles y no mandan.
    // Una vez (r183-08.6): el array de
    // doce nombres y el hash de cada
    // símbolo en la caché se pagaban
    // en cada acceso, y la librería no
    // se enlaza a mitad de proceso
    // (como ya supone la caché de
    // símbolos). Mismo veredicto.
    static let enlazado: Bool = {
        // También compilar/diferencia/desde carpeta
        // (r140-08.11): sin pnk_compilar_perfil,
        // enlazado decía que sí y la ficha culpaba al
        // perfil del kit («no compila») en vez de al
        // verificador ausente; gpu y características
        // siguen prescindibles, como dice arriba.
        ["pnk_version", "pnk_verificar", "pnk_instalar",
         "pnk_compilar_perfil", "pnk_diferencia",
         "pnk_desde_carpeta",
         "pnk_fijar_confianza", "pnk_verificar_feed",
         "pnk_verificar_feed_con_confianza",
         "pnk_tomar_cerrojo_confianza",
         "pnk_soltar_cerrojo_confianza", "pnk_liberar"]
            .allSatisfy {
                simbolo($0, como: FnCerrojo.self) != nil
            }
    }()

    /// Versión de la librería de kits, o nil si aún no está enlazada.
    static var version: String? {
        guard let funcion = simbolo("pnk_version", como: FnVersion.self),
              let texto = funcion() else { return nil }
        // Acotada como recoger: String(cString:) escaneaba
        // sin tope una respuesta desbocada o sin NUL.
        let longitud = strnlen(texto, 257)
        guard longitud <= 256 else { return nil }
        let bytes = UnsafeBufferPointer(
            start: UnsafeRawPointer(texto)
                .assumingMemoryBound(to: UInt8.self),
            count: longitud)
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Qué declara esta app: versión, baselines y FEATURES iOS (Metal y
    /// panel companion; sin Vulkan/Turnip/LSFG ni segunda pantalla).
    static func caracteristicas() -> Resultado {
        guard let funcion = simbolo("pnk_caracteristicas", como: FnJson.self)
        else { return noEnlazado }
        return recoger(funcion())
    }

    /// Qué es este `.pnk` y si se puede usar, sin instalarlo. Incluye
    /// `missing`: lo que el kit pide y esta app no tiene.
    static func verificar(ruta: String) -> Resultado {
        verificarInterno(ruta: ruta).resultado
    }

    /// verificar + su diccionario parseado
    /// una sola vez (r153-08.2).
    private static func verificarInterno(
        ruta: String)
        -> (resultado: Resultado,
            diccionario: [String: Any]?) {
        guard sinNUL(ruta) else {
            return (argumentoInvalido,
                    diccionarioDe(argumentoInvalido.json))
        }
        guard let funcion = simbolo("pnk_verificar", como: FnJson1.self)
        else {
            return (noEnlazado,
                    diccionarioDe(noEnlazado.json))
        }
        let json = conCerrojoConfianza {
            ruta.withCString {
                recogerTexto(funcion($0))
            }
        }
        let diccionario = diccionarioDe(json)
        return (Resultado(json: json,
                          diccionario: diccionario),
                diccionario)
    }

    /// La ficha del kit ya interpretada: `verificar` + parseo de
    /// `title_id`/`version`/`tier`/`missing`. Si el verificador no
    /// está enlazado o responde mal, `correcto` es false y `error`
    /// dice por qué; nunca se finge un nivel firmado.
    static func verificarDetallado(ruta: String) -> Verificacion {
        let (resultado, diccionarioOpt) =
            verificarInterno(ruta: ruta)
        guard let diccionario = diccionarioOpt else {
            return Verificacion(
                correcto: false, titleID: "", nombre: "", version: "",
                nivelConfianza: 2, faltan: [],
                error: "El verificador de kits no devolvió un resultado legible.")
        }
        // Campos del verificador con tope: una lista
        // «missing» de cien mil filas o un nombre de MiB
        // congelaban la ficha al pintarla.
        // Campo una vez (r184-08.9):
        // «missing» se rehasheaba en el
        // diccionario tres veces y
        // «title_id» dos por ficha, y la
        // versión montaba un array lazy
        // para dos campos. Mismos
        // veredicto y ficha.
        let campoMissing = diccionario["missing"]
        let faltan: [String]
        if let lista = campoMissing as? [Any] {
            // Más de 64: la lista enseñada se
            // cortaba sin decirlo (r134-08.12) y
            // «Falta: …» parecía la lista entera.
            // El resto se cuenta, no se pinta.
            // Sin concatenar (r154-08.7): el
            // map + [«y N más»] copiaba las 65
            // cadenas ya saneadas por ficha;
            // se añade al mismo array.
            var saneados = lista.prefix(64).map { elemento in
                // Sin describir objetos enteros: un elemento
                // anidado enorme se construía entero para
                // quedarse con 256 caracteres.
                if let texto = elemento as? String {
                    let limpio = textoFicha(texto,
                                            maximo: 256)
                    // En blanco no dice qué falta
                    // (r111-08.16): el rechazo salía
                    // «pide algo que esta app no
                    // tiene: .».
                    return limpio.isEmpty
                        ? "elemento no legible" : limpio
                }
                if let numero = enteroJSON(elemento) {
                    return String(numero)
                }
                return "elemento no legible"
            }
            if lista.count > 64 {
                saneados.append(
                    "y \(numeroEspanol(lista.count - 64)) más")
            }
            faltan = saneados
        } else if let texto = campoMissing as? String,
                  // Una sola pasada (r135-08.11): se
                  // saneaba dos veces la misma cadena
                  // (mirar si quedaba algo y pintarla).
                  case let limpio = textoFicha(texto,
                                               maximo: 256),
                  !limpio.isEmpty {
            faltan = [limpio]
        } else {
            // Ausente o de otro tipo (0, {}, "") no es «no
            // falta nada», espejo del packer (missing == []):
            // el verificador siempre emite la lista, y sin
            // ella el kit se encolaba/instalaba como completo.
            faltan = ["respuesta del verificador sin la lista de faltantes"]
        }
        let titleFicha = diccionario["title_id"] as? String ?? ""
        // «fixes» es el kit global del feed, no un juego:
        // su ficha trae ese title_id (descargarYVerificarKit
        // lo espera) y exigir hex16 lo rechazaba siempre
        // como «el verificador rechazó este kit» (r106).
        // Como esFixes: equalsIgnoreCase, longitud UTF-16.
        // Bytes una vez y por prefijo
        // (r174-08.4): utf8.count recorría
        // un title_id de megas del
        // verificador dos veces (≤15 para
        // fixes y ==16 para hex).
        let bytesTitle = titleFicha.utf8.prefix(17).count
        let esDeFixes = esFixes(titleFicha)
        let versionFicha: String = {
            if let version =
                diccionario["version"] as? String {
                let limpia = textoFicha(
                    version, maximo: 128)
                if !limpia.isEmpty { return limpia }
            }
            if let kitVersion =
                diccionario["kit_version"] as? String {
                return textoFicha(
                    kitVersion, maximo: 128)
            }
            return ""
        }()
        return Verificacion(
            // Title de verdad: una ficha ok con title_id
            // basura contaba como correcta hasta compararla.
            correcto: esBoolJSON(diccionario["ok"], true)
                && campoMissing is [Any]
                && (esDeFixes
                    // Por bytes (r151-08.5): count
                    // recorría por grafemas un
                    // title_id de megas del
                    // verificador antes del
                    // allSatisfy ASCII.
                    || (bytesTitle == 16
                        && titleFicha.utf8.allSatisfy {
                            ($0 >= 48 && $0 <= 57)
                                || ($0 >= 65 && $0 <= 70)
                                || ($0 >= 97 && $0 <= 102)
                        })),
            // Saneados, no solo truncados: un nombre con
            // saltos/bidi falsificaba líneas de la ficha.
            titleID: textoFicha(
                titleFicha, maximo: 64),
            nombre: textoFicha(
                diccionario["name"] as? String ?? "",
                maximo: 128),
            // 128, no 64: la selección entre kits compara
            // esta versión y truncarla a 64 invertía el orden
            // de núcleos enormes que el packer sí admite
            // (hasta 80: 1 seguido de 70 ceros perdía contra
            // 65 nueves ya truncados). Más de 80 cuenta como
            // no-versión en versionMayor, como en el packer.
            // Vacía también cae a kit_version
            // (r112-08.12): «version»: "" tapaba la
            // versión buena de al lado. Y de solo
            // espacios/controles (r113-08.12): no es
            // isEmpty, textoFicha la dejaba en «» y
            // tapaba igual la buena.
            // Perezosa (r136-08.12): con «version»
            // buena, «kit_version» también se
            // saneaba entero aunque nadie lo leyera.
            version: versionFicha,
            nivelConfianza: nivelConfianza(
                texto: diccionario["tier"] as? String,
                nivel: enteroJSON(diccionario["tier_level"])
                    .map { Int(clamping: $0) }),
            faltan: faltan,
            error: resultado.errorTexto)
    }

    /// Cerrojo de la confianza global del verificador: aplicar
    /// delegaciones/revocaciones (`fijarConfianza`) y juzgar un
    /// kit (`verificar`/`instalar`/`verificarFeed`/`diferencia`)
    /// son dos llamadas y entre medias una sincronización del
    /// feed podía fijar delegaciones aún sin aceptar (o quitar
    /// una revocación) y el kit se juzgaba con esa confianza a
    /// medias. Cada llamada suelta toma el cerrojo, y quien
    /// aplica y juzga en secuencia (ConstructorJuego al elegir
    /// el kit local) lo mantiene durante las dos: recursivo,
    /// porque las llamadas de dentro lo vuelven a tomar. El
    /// cerrojo propio de FeedKits sigue protegiendo sus
    /// secciones entre sí; este es el que comparte con los
    /// llamadores de fuera de ese archivo.
    /// Y el mismo cerrojo en Rust (r108-08.12): el packer
    /// llama pnk_verificar por ctypes sin pasar por Swift
    /// y juzgaba el tier a mitad de la sección de
    /// sincronizar. Tomarlo aquí (escritura en Rust) deja
    /// fuera también esa llamada, que en Rust toma la
    /// lectura; sin librería enlazada no hay nada que
    /// excluir y el tomar es inocuo.
    static let cerrojoConfianza = NSRecursiveLock()

    /// Toma el cerrojo de confianza (Swift + Rust).
    /// Recursivo en los dos lados; cada tomar pide su
    /// soltar en el mismo hilo.
    static func tomarCerrojoConfianza() {
        cerrojoConfianza.lock()
        simbolo("pnk_tomar_cerrojo_confianza",
                como: FnCerrojo.self)?()
    }

    /// Suelta una toma de `tomarCerrojoConfianza`.
    static func soltarCerrojoConfianza() {
        simbolo("pnk_soltar_cerrojo_confianza",
                como: FnCerrojo.self)?()
        cerrojoConfianza.unlock()
    }

    /// Ejecuta `cuerpo` con el cerrojo de confianza tomado.
    static func conCerrojoConfianza<T>(
        _ cuerpo: () throws -> T
    ) rethrows -> T {
        tomarCerrojoConfianza()
        defer { soltarCerrojoConfianza() }
        return try cuerpo()
    }

    /// Comprueba y desempaqueta el kit en `destino`.
    /// `permitirSinFirmar` solo puede ser true tras el «sí» explícito del
    /// jugador a un kit tier 2 en su ficha; el sí es para datos, nunca
    /// para código. La ruta ya está en local: esto no descarga nada.
    static func instalar(ruta: String,
                         destino: String,
                         permitirSinFirmar: Bool) -> Resultado {
        guard sinNUL(ruta, destino) else { return argumentoInvalido }
        guard let funcion = simbolo("pnk_instalar", como: FnInstalar.self)
        else { return noEnlazado }
        return conCerrojoConfianza {
            ruta.withCString { rutaC in
                destino.withCString { destinoC in
                    recoger(funcion(rutaC, destinoC,
                                    permitirSinFirmar ? 1 : 0))
                }
            }
        }
    }

    /// Compila el `profile/runtime.toml` de un kit a `profile.bin`.
    static func compilarPerfil(runtimeToml: String, salida: String) -> Resultado {
        guard let funcion = simbolo("pnk_compilar_perfil", como: FnJson2.self)
        else { return noEnlazado }
        return conDosCadenas(runtimeToml, salida, funcion)
    }

    /// Qué pasos de build pediría este kit sobre el pack ya desempaquetado.
    static func diferencia(ruta: String, packActual: String) -> Resultado {
        guard let funcion = simbolo("pnk_diferencia", como: FnJson2.self)
        else { return noEnlazado }
        return conCerrojoConfianza {
            conDosCadenas(ruta, packActual, funcion)
        }
    }

    /// Un kit zip viejo ya desempaquetado -> `.pnk` sin firmar, en el
    /// propio iPhone.
    static func desdeCarpeta(directorio: String, salida: String) -> Resultado {
        guard let funcion = simbolo("pnk_desde_carpeta", como: FnJson2.self)
        else { return noEnlazado }
        return conDosCadenas(directorio, salida, funcion)
    }

    /// Carga claves raíz y documentos firmados de delegaciones y
    /// revocaciones. Sin esto todo kit es tier 2 y pide el «sí» del
    /// jugador, como en el original.
    static func fijarConfianza(clavesRaiz: Data?,
                               delegaciones: Data?,
                               revocaciones: Data?,
                               minSerialDelegaciones: Int64 = 0,
                               minSerialRevocaciones: Int64 = 0) -> Resultado {
        guard let funcion = simbolo("pnk_fijar_confianza", como: FnConfianza.self)
        else { return noEnlazado }
        return conCerrojoConfianza {
            conBytes(clavesRaiz) { raiz, raizLen in
                conBytes(delegaciones) { del, delLen in
                    conBytes(revocaciones) { rev, revLen in
                        recoger(funcion(
                            raiz, raizLen, del, delLen, rev, revLen,
                            minSerialDelegaciones,
                            minSerialRevocaciones))
                    }
                }
            }
        }
    }

    /// Verifica la firma del feed ya descargado con permiso del jugador y
    /// lo filtra contra las FEATURES iOS. Esto no descarga nada: el JSON
    /// lo trae la app solo si el jugador permitió el feed.
    static func verificarFeed(feedJson: String,
                              firmaHex: String,
                              clavePublicaHex: String,
                              instaladosJson: String) -> Resultado {
        guard sinNUL(feedJson, firmaHex, clavePublicaHex,
                     instaladosJson) else { return argumentoInvalido }
        guard let funcion = simbolo("pnk_verificar_feed", como: FnFeed.self)
        else { return noEnlazado }
        return conCerrojoConfianza {
            feedJson.withCString { feed in
                firmaHex.withCString { firma in
                    clavePublicaHex.withCString { clave in
                        instaladosJson.withCString { instalados in
                            // El feed filtrado sí puede ser grande.
                            recoger(funcion(feed, firma, clave,
                                            instalados),
                                    limite: 32 << 20)
                        }
                    }
                }
            }
        }
    }

    /// Verifica el feed contra una confianza candidata
    /// SIN activarla (r108-08.11): los documentos se
    /// juzgan contra los suelos y lo ya aceptado en el
    /// proceso, pero ACTIVE/MEMORIA no se tocan, así
    /// que un feed rechazado no deja la confianza nueva
    /// vigente ni hace imposible restaurar la anterior
    /// por anti-rollback. Solo si el feed pasa, el
    /// llamador la activa con `fijarConfianza`. Si los
    /// documentos se rechazan, el JSON trae
    /// `code: "confianza_rechazada"`.
    static func verificarFeedConConfianza(
        feedJson: String,
        firmaHex: String,
        instaladosJson: String,
        clavesRaiz: Data?,
        delegaciones: Data?,
        revocaciones: Data?,
        minSerialDelegaciones: Int64 = 0,
        minSerialRevocaciones: Int64 = 0
    ) -> Resultado {
        guard sinNUL(feedJson, firmaHex, instaladosJson)
        else { return argumentoInvalido }
        guard let funcion = simbolo(
            "pnk_verificar_feed_con_confianza",
            como: FnFeedConfianza.self)
        else { return noEnlazado }
        return conCerrojoConfianza {
            feedJson.withCString { feed in
                firmaHex.withCString { firma in
                    instaladosJson.withCString { instalados in
                        conBytes(clavesRaiz) { raiz, raizLen in
                            conBytes(delegaciones) { del, delLen in
                                conBytes(revocaciones) { rev, revLen in
                                    recoger(funcion(
                                        feed, firma, instalados,
                                        raiz, raizLen,
                                        del, delLen,
                                        rev, revLen,
                                        minSerialDelegaciones,
                                        minSerialRevocaciones),
                                        limite: 32 << 20)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// La GPU Apple y Metal bajo los nombres de los informes de prueba.
    static func gpuMetal(nombre: String) -> Resultado {
        guard sinNUL(nombre) else { return argumentoInvalido }
        guard let funcion = simbolo("pnk_gpu_metal", como: FnJson1.self)
        else { return noEnlazado }
        return nombre.withCString { recoger(funcion($0)) }
    }

    // MARK: - Runtime

    /// Handle del proceso, abierto una vez: dlopen en cada
    /// llamada filtraba una referencia por verificación.
    nonisolated(unsafe) private static let proceso:
        UnsafeMutableRawPointer? = dlopen(nil, RTLD_NOW)

    // Símbolos cacheados (r153-08.3): dlsym
    // recorría las imágenes del proceso en
    // cada llamada, y tomar/soltar el cerrojo
    // de confianza (que rodea cada
    // verificar/instalar) pagaba dos, más el
    // de la función y el de pnk_liberar al
    // recoger. Los nombres son literales de
    // este archivo (~15): la caché no crece
    // con datos de fuera. Un símbolo ausente
    // se cachea como ausente: la librería no
    // se enlaza a mitad de proceso.
    private static let cerrojoSimbolos = NSLock()
    nonisolated(unsafe) private static var
        cacheSimbolos: [String: UnsafeMutableRawPointer?]
        = [:]

    private static func simbolo<T>(_ nombre: String, como tipo: T.Type) -> T? {
        cerrojoSimbolos.lock()
        let guardado = cacheSimbolos[nombre]
        cerrojoSimbolos.unlock()
        if let guardado {
            return guardado.map {
                unsafeBitCast($0, to: tipo)
            }
        }
        guard let proceso else { return nil }
        let direccion = dlsym(proceso, nombre)
        cerrojoSimbolos.lock()
        cacheSimbolos.updateValue(direccion,
                                  forKey: nombre)
        cerrojoSimbolos.unlock()
        return direccion.map {
            unsafeBitCast($0, to: tipo)
        }
    }

    /// Copia el JSON devuelto y lo libera con `pnk_liberar` de la propia
    /// librería. Un puntero nulo es un error, no un «ok» vacío.
    private static func recoger(_ puntero: UnsafeMutablePointer<CChar>?,
                                limite: Int = 8 << 20) -> Resultado {
        Resultado(json: recogerTexto(puntero,
                                     limite: limite))
    }

    private static func recogerTexto(
        _ puntero: UnsafeMutablePointer<CChar>?,
        limite: Int = 8 << 20) -> String {
        guard let puntero else {
            return "{\"ok\":false,\"code\":\"sin_respuesta\","
                + "\"error\":\"El verificador de kits no devolvió respuesta.\"}"
        }
        // strnlen acotado antes de copiar: String(cString:)
        // escaneaba y copiaba entera una respuesta desbocada
        // o sin NUL antes de poder rechazarla por el tope.
        // 8 MiB por defecto: una respuesta de 32 MiB se
        // parseaba entera varias veces en el hilo principal
        // (esCorrecto/noEnlazado/errorTexto) para una ficha.
        let longitud = strnlen(puntero, limite + 1)
        guard longitud <= limite else {
            simbolo("pnk_liberar", como: FnLiberar.self)?(puntero)
            return "{\"ok\":false,\"code\":\"respuesta_enorme\","
                + "\"error\":\"El verificador de kits devolvió "
                + "una respuesta demasiado grande.\"}"
        }
        let bytes = UnsafeBufferPointer(
            start: UnsafeRawPointer(puntero)
                .assumingMemoryBound(to: UInt8.self),
            count: longitud)
        let json = String(bytes: bytes, encoding: .utf8)
        simbolo("pnk_liberar", como: FnLiberar.self)?(puntero)
        guard let json else {
            return "{\"ok\":false,\"code\":\"respuesta_invalida\","
                + "\"error\":\"El verificador de kits devolvió "
                + "una respuesta que no es texto UTF-8.\"}"
        }
        return json
    }

    private static func conDosCadenas(_ una: String,
                                      _ otra: String,
                                      _ funcion: FnJson2) -> Resultado {
        guard sinNUL(una, otra) else { return argumentoInvalido }
        return una.withCString { unaC in
            otra.withCString { otraC in recoger(funcion(unaC, otraC)) }
        }
    }

    private static func conBytes<T>(_ datos: Data?,
                                    _ cuerpo: (UnsafePointer<UInt8>?, UInt) -> T) -> T {
        guard let datos else { return cuerpo(nil, 0) }
        // Un Data vacío no es «sin documento» (r45): nil+0 en
        // Rust es ausente (limpia la confianza / omite el
        // documento), así que un archivo de confianza truncado
        // a cero bytes limpiaba la raíz en silencio en vez de
        // dar error. Puntero válido con longitud 0 = documento
        // presente y vacío, y Rust lo rechaza al parsear.
        if datos.isEmpty {
            var vacio: UInt8 = 0
            return withUnsafePointer(to: &vacio) { cuerpo($0, 0) }
        }
        return datos.withUnsafeBytes { buffer in
            cuerpo(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                   UInt(buffer.count))
        }
    }
}

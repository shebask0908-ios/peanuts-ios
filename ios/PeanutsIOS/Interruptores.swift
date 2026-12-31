import Foundation // r133 (06-3): Bundle/Data/JSONDecoder/FileManager abajo, no vía SwiftUI
import SwiftUI

/// Decimal enseñado en español (r252-07.2): el valor
/// guardado/emitido va con punto (lo que lee el
/// motor), pero en pantalla un «0.75» propio, un
/// rango «0.5..2» o un ejemplo «1.5» salían con
/// punto en medio de la UI en español, donde el
/// resto de decimales van con coma. Solo se
/// enseña: no toca el valor. Un hexadecimal
/// («0x1.8p1») se queda tal cual, que su punto
/// no es el decimal que se teclea en español.
private func decimalEnEspanol(_ valor: String) -> String {
    if valor.utf8.contains(120)
        || valor.utf8.contains(88) {
        return valor
    }
    // Miles en español (r263-07.3), como
    // numeroEspanol: un rango o valor propio
    // de cinco cifras salía sin agrupar junto
    // a los conteos ya agrupados. Solo la
    // forma plana signo/dígitos/fracción; el
    // exponente sigue con su coma.
    var texto = valor
    var signo = ""
    if texto.hasPrefix("-") || texto.hasPrefix("+") {
        signo = String(texto.prefix(1))
        texto = String(texto.dropFirst())
    }
    let partes = texto.split(
        separator: ".", omittingEmptySubsequences: false)
    func digitos(_ parte: Substring) -> Bool {
        !parte.isEmpty && parte.utf8.allSatisfy {
            (48...57).contains($0)
        }
    }
    guard !partes.isEmpty, partes.count <= 2,
          digitos(partes[0]),
          partes.count == 1 || digitos(partes[1])
    else {
        return valor.utf8.contains(46)
            ? valor.replacingOccurrences(
                of: ".", with: ",") : valor
    }
    var entero = String(partes[0])
    if entero.count >= 5, entero.first != "0" {
        var agrupado = ""
        for (indice, caracter) in entero.enumerated() {
            if indice > 0,
               (entero.count - indice) % 3 == 0 {
                agrupado += "."
            }
            agrupado.append(caracter)
        }
        entero = agrupado
    }
    return signo + entero
        + (partes.count > 1 ? "," + partes[1] : "")
}

/// Inverso de la forma agrupada de arriba
/// (r266-07.1): el rango/valor de cinco cifras
/// se enseña «10.000»/«10.000,5» y teclearlo tal
/// cual se leía 10 (o no parseaba con la coma),
/// así que lo enseñado no era lo aplicado. Solo
/// la forma que decimalEnEspanol produce (entero
/// de cinco o más cifras agrupado de tres en
/// tres, fracción con coma si la hay): «1.500»
/// sigue siendo el decimal 1,5 de siempre.
private func numeroAgrupadoEnEspanol(
    _ valor: String) -> String? {
    var texto = valor[...]
    var signo = ""
    if texto.hasPrefix("-") || texto.hasPrefix("+") {
        signo = String(texto.prefix(1))
        texto = texto.dropFirst()
    }
    var sufijo = ""
    if let ultimo = texto.utf8.last,
       ultimo == 102 || ultimo == 70
        || ultimo == 100 || ultimo == 68 {
        sufijo = String(texto.suffix(1))
        texto = texto.dropLast()
    }
    let partes = texto.split(
        separator: ",", omittingEmptySubsequences: false)
    guard partes.count <= 2 else { return nil }
    if partes.count == 2,
       partes[1].isEmpty
        || !partes[1].utf8.allSatisfy({
            (48...57).contains($0) }) {
        return nil
    }
    let grupos = partes[0].split(
        separator: ".", omittingEmptySubsequences: false)
    guard grupos.count >= 2,
          (1...3).contains(grupos[0].count),
          grupos[0].first != "0",
          grupos.dropFirst().allSatisfy({
              $0.count == 3 }),
          grupos.allSatisfy({ grupo in
              grupo.utf8.allSatisfy({
                  (48...57).contains($0) }) }),
          grupos.reduce(0, { $0 + $1.count }) >= 5
    else { return nil }
    return signo + grupos.joined()
        + (partes.count == 2 ? "." + String(partes[1]) : "")
        + sufijo
}

/// Un interruptor avanzado del original (`advanced_settings.tsv` +
/// `env_switches.tsv`, 662 filas). La clave DM_ queda tal cual;
/// la etiqueta, el área y la explicación se muestran en español
/// (el texto inglés del original no se enseña crudo).
struct InterruptorAvanzado: Codable, Identifiable {
    let nombre: String
    let nivel: String        // friendly / advanced / developer / internal
    let area: String
    let etiqueta: String
    let pruebaSi: String
    let tipo: String         // toggle / choice / number / text
    let opciones: [String]
    let defecto: String  // r108-6: texto descriptivo del original, no un valor; no se muestra
    let ambito: String       // both / game (solo por juego)
    let aviso: String
    let significado: String
    var id: String { nombre }

    /// Etiquetas conocidas del original, en español. El resto no
    /// trae etiqueta: el título es el nombre DM_, como en el
    /// original.
    private static let etiquetasEs: [String: String] = [
        "Frame rate cap": "Límite de fotogramas",
        "Game language": "Idioma del juego",
        "Frame generation floor": "Suelo de generación de fotogramas",
        "RAM saver": "Ahorro de RAM",
        "Motion sensitivity": "Sensibilidad de movimiento",
        "GPU timing": "Temporización de GPU",
        "Rumble": "Vibración",
        "Classic render passes": "Pasadas de render clásicas",
        "GPU driver": "Driver de GPU",
        "Texture cache limit": "Límite de caché de texturas",
        "Memory pressure guard": "Guardia de presión de memoria",
        "Instanced draws": "Dibujos instanciados",
        "Mesh prepass workaround": "Arreglo de la prepasada de mallas",
        "Background pipelines": "Pipelines en segundo plano",
        "Soft textures": "Texturas suaves",
        "Soft texture levels": "Niveles de textura suave",
        "Full vegetation": "Vegetación completa",
    ]
    var titulo: String {
        if let traducida = Self.etiquetasEs[etiqueta] { return traducida }
        return etiqueta.isEmpty ? nombre : etiqueta
    }

    // Áreas en español una vez (r162-07.4):
    // el diccionario literal se construía
    // y hasheaba por fila y render.
    private static let areasEs: [String: String] = [
        "Diagnostics": "Diagnóstico", "Graphics": "Gráficos",
        "Game": "Juego", "Performance": "Rendimiento",
        "Memory": "Memoria", "Packing": "Construcción",
        "Input": "Controles", "Audio": "Audio",
    ]
    var areaEs: String {
        Self.areasEs[area] ?? area
    }

    /// Explicación genérica en español según el área, en vez del
    /// significado en inglés del original.
    var explicacionEs: String {
        switch area {
        case "Graphics":
            return "Interruptor de gráficos del motor. En Auto decide la app o el perfil del juego; fijarlo solo tiene sentido si buscas un efecto concreto de dibujo o de shaders."
        case "Performance":
            return "Interruptor de rendimiento del motor (ritmo de fotogramas, hilos o tiempos). En Auto decide la app o el perfil del juego."
        case "Memory":
            return "Interruptor de memoria del motor (reservas, cachés o límites). Un valor malo puede cerrar el juego; en Auto decide la app."
        case "Input":
            return "Interruptor de controles del motor (mando, táctil o movimiento). En Auto decide la app."
        case "Audio":
            return "Interruptor de audio del motor. En Auto decide la app."
        case "Packing":
            return "Interruptor de la construcción del juego (el packer), no del juego en marcha: en iPhone normalmente no hace nada al jugar."
        case "Game":
            return "Interruptor propio del juego o de su perfil. En Auto decide el perfil; fijarlo pisa lo que el perfil diga."
        default:
            return "Interruptor de diagnóstico del motor (registros y trazas para depurar). No cambia el juego; en Auto no se escribe nada."
        }
    }

    // MARK: Opciones del original, parseadas
    //
    // En el catálogo vienen como «Off=0;On=1» (etiqueta=valor,
    // separados por ;) o como rango con valores de ejemplo:
    // «0..120 fps» y «0,30,45,60» (también «min..max|presets»
    // en una sola entrada). Se guarda solo el valor; en
    // pantalla se muestra la etiqueta en español.
    struct Opcion: Identifiable {
        let etiqueta: String
        let valor: String
        // Id una vez (r168-07.10): la
        // concatenación se rehacía en cada
        // acceso del ForEach por render.
        let id: String
        init(etiqueta: String, valor: String) {
            self.etiqueta = etiqueta
            self.valor = valor
            self.id = valor + "|" + etiqueta
        }
    }

    private static func etiquetaEs(_ etiqueta: String) -> String {
        switch etiqueta {
        case "Off": return "Apagado"
        case "On": return "Encendido"
        default:
            // Sin « level» no hay nada que traducir
            // (r165-07.6): los dos replacingOccurrences
            // copiaban la etiqueta en cada opción
            // parseada aunque no llevara nivel.
            guard etiqueta.contains(" level")
            else { return etiqueta }
            // La segunda solo si queda « level»
            // (r168-07.10): con solo « levels» la
            // primera ya lo tradujo y la segunda
            // copiaba la etiqueta entera.
            let niveles = etiqueta
                .replacingOccurrences(of: " levels", with: " niveles")
            return niveles.contains(" level")
                ? niveles.replacingOccurrences(
                    of: " level", with: " nivel")
                : niveles
        }
    }

    // Recorte solo con blanco en un borde
    // (r168-07.6): trimmingCharacters copiaba
    // cada trozo/parte/etiqueta/valor por
    // render del editor aunque ya viniera
    // recortado, que es lo normal.
    private static func recortarEspacios(
        _ texto: Substring) -> String {
        // Blancos por valor (r194-07.7):
        // CharacterSet.whitespaces se pedía
        // por borde de cada trozo y por
        // blanco inicial del valor DM_COOP
        // al compartir. Es tab y los Zs.
        func esBlanco(_ escalar: Unicode.Scalar)
            -> Bool {
            switch escalar.value {
            case 0x09, 0x20, 0xA0, 0x1680,
                 0x2000...0x200A, 0x202F,
                 0x205F, 0x3000:
                return true
            default:
                return false
            }
        }
        if let primero = texto.unicodeScalars.first,
           let ultimo = texto.unicodeScalars.last,
           esBlanco(primero) || esBlanco(ultimo) {
            return texto.trimmingCharacters(in: .whitespaces)
        }
        return String(texto)
    }

    var trozosOpciones: [String] {
        var trozos: [String] = []
        // Por índices (r202-07.10): el for
        // copiaba cada entrada de opciones
        // por render del editor.
        for indice in opciones.indices {
            for trozo in opciones[indice]
                .split(separator: ";") {
                for parte in trozo.split(separator: "|") {
                    let limpio = Self.recortarEspacios(parte)
                    if !limpio.isEmpty { trozos.append(limpio) }
                }
            }
        }
        return trozos
    }

    /// Rango «min..max unidad», si el original lo declara.
    var rango: (minimo: String, maximo: String, unidad: String)? {
        rango(de: trozosOpciones)
    }

    // Con los trozos ya partidos
    // (r162-07.5): rango, valoresEjemplo y
    // opcionesParseadas repartían y
    // recortaban las opciones cada uno, y
    // el editor los pedía todos (rango dos
    // veces) en cada render/tecla.
    func rango(de trozos: [String])
        -> (minimo: String, maximo: String,
            unidad: String)? {
        // Por índices (r203-07.1): el for
        // copiaba cada trozo por render
        // del editor para juzgarlo.
        for indice in trozos.indices {
            // Sin contains previo (r168-07.6):
            // escaneaba el trozo entero y el
            // range de abajo lo repetía.
            // Sin components ni map (r165-07.7):
            // materializaba todos los lados y copiaba
            // máximo/unidad por render del editor; solo
            // vale con un único «..», como count == 2,
            // y el split del resto da los mismos trozos.
            guard let corte = trozos[indice].range(of: ".."),
                  trozos[indice].range(
                      of: "..",
                      range: corte.upperBound
                          ..< trozos[indice].endIndex) == nil
            else { continue }
            let resto = trozos[indice][corte.upperBound...]
                .split(separator: " ", maxSplits: 1)
            guard let maximo = resto.first else { continue }
            return (Self.recortarEspacios(
                        trozos[indice][..<corte.lowerBound]),
                    String(maximo),
                    resto.count > 1 ? String(resto[1]) : "")
        }
        return nil
    }

    /// Valores de ejemplo de un rango («0,30,45,60»).
    var valoresEjemplo: [String] {
        valoresEjemplo(de: trozosOpciones)
    }

    func valoresEjemplo(de trozos: [String]) -> [String] {
        var valores: [String] = []
        // Por índices (r203-07.2): el for
        // copiaba cada trozo por render
        // del editor para juzgarlo.
        for indice in trozos.indices {
            // Marcas en una pasada (r168-07.6):
            // tres contains escaneaban el trozo
            // cada uno por render del editor.
            var hayComa = false, hayIgual = false
            var hayDoblePunto = false
            var previo: Unicode.Scalar?
            for escalar in trozos[indice].unicodeScalars {
                if escalar == "," { hayComa = true }
                if escalar == "=" { hayIgual = true }
                if escalar == ".", previo == "." {
                    hayDoblePunto = true
                }
                previo = escalar
            }
            guard hayComa, !hayIgual, !hayDoblePunto
            else { continue }
            // Sin map+filter (r165-07.7): dos arrays
            // intermedios por trozo y render del editor.
            for parte in trozos[indice].split(separator: ",") {
                let limpio = Self.recortarEspacios(parte)
                if !limpio.isEmpty { valores.append(limpio) }
            }
        }
        return valores
    }

    /// Opciones etiqueta=valor ya parseadas (sin rangos ni
    /// valores de ejemplo, que van aparte).
    var opcionesParseadas: [Opcion] {
        opcionesParseadas(de: trozosOpciones)
    }

    func opcionesParseadas(de trozos: [String]) -> [Opcion] {
        var lista: [Opcion] = []
        // Por índices (r203-07.3): el for
        // copiaba cada trozo por render
        // del editor para juzgarlo.
        for indice in trozos.indices {
            // Marcas en una pasada (r168-07.6),
            // como en valoresEjemplo.
            var hayComa = false, hayDoblePunto = false
            var previo: Unicode.Scalar?
            for escalar in trozos[indice].unicodeScalars {
                if escalar == "," { hayComa = true }
                if escalar == ".", previo == "." {
                    hayDoblePunto = true
                }
                previo = escalar
            }
            guard !hayDoblePunto, !hayComa else { continue }
            if let corte = trozos[indice].firstIndex(of: "=") {
                // Recorte sobre el trozo (r165-07.7):
                // String(...) copiaba y el recorte otra
                // vez, por opción y render del editor.
                let etiqueta = Self.recortarEspacios(
                    trozos[indice][..<corte])
                let valor = Self.recortarEspacios(
                    trozos[indice][trozos[indice].index(after: corte)...])
                if !valor.isEmpty {
                    lista.append(Opcion(etiqueta: Self.etiquetaEs(etiqueta),
                                        valor: valor))
                }
            } else {
                lista.append(Opcion(etiqueta: Self.etiquetaEs(trozos[indice]),
                                    valor: trozos[indice]))
            }
        }
        return lista
    }

    /// Claves que el catálogo declara `toggle` pero cuyo
    /// lector no es booleano (r21-motor): ofrecer solo
    /// Apagado/Encendido emitía `DM_FPS_LIMIT=1` (1 fps),
    /// `DM_LANG=1` (caía a en-US), `DM_NVN_GPU_TS=1`
    /// (segmento con aviso) o `DM_MOTION_SENS=0` (ignorado),
    /// y esa línea va tras la amable y la pisaba. Sus
    /// opciones reales son estas; el valor propio se valida
    /// contra el mismo formato y un valor guardado que no
    /// lo cumple no sale en el env.txt (ver `envTxt`).
    var opcionesDelMotor: [Opcion]? {
        func ops(_ pares: [(String, String)]) -> [Opcion] {
            pares.map { Opcion(etiqueta: $0.0, valor: $0.1) }
        }
        switch nombre {
        case "DM_FPS_LIMIT", "DM_FPS_TARGET":
            return ops(CatalogoInterruptores.valoresFps(clave: nombre).map {
                ($0 == "0" ? "El del juego" : "\($0) fps", $0)
            })
        case "DM_LANG":
            return IdiomasConsola.lista.map {
                Opcion(etiqueta: "\($0.1) (\($0.0))", valor: $0.0)
            }
        case "DM_MOTION_SENS":
            // Valor de máquina, con punto siempre: sin locale
            // «%.2f» sigue el idioma del teléfono («0,75» en
            // español) y el setter en vivo de PuenteMotor
            // parseaba con Float(), que solo acepta punto:
            // la sensibilidad en vivo no se aplicaba (r50).
            // El motor acepta la coma al arrancar (r21), pero
            // lo guardado/emitido va con punto, como el editor
            // ya normalizaba al guardar a mano.
            return SensibilidadMovimiento.pasos.map {
                Opcion(etiqueta: SensibilidadMovimiento.texto($0),
                       valor: formatoJava($0, 2, coma: false)) }
        case "DM_NVN_GPU_TS":
            return ops([("Por segmento", "segment"),
                        ("Por envío", "submission")])
        case "DM_VK_PSO_ASYNC":
            return ops([("Apagado", "0")]
                + [1, 2, 3, 4].map {
                    ($0 == 1 ? "1 hilo" : "\($0) hilos", "\($0)") })
        case "DM_VK_DRIVER":
            return ops([("Del sistema", "system")])
        default:
            return nil
        }
    }

    /// Nota de formato para el editor, solo en las claves
    /// de arriba: el tipo del catálogo miente y hay que
    /// decir qué espera el lector de verdad.
    var notaValorEs: String? {
        switch nombre {
        case "DM_FPS_LIMIT":
            return "No es un interruptor: es un límite en fps. "
                + "Un 1 guardado por una versión anterior no "
                + "se emite; elige un valor de la lista o Auto."
        case "DM_FPS_TARGET":
            return "Elige un objetivo compatible con el perfil. "
                + "Los juegos con paso de fotograma fijo solo "
                + "admiten 0, 30 o 60 para ese paso."
        case "DM_LANG":
            return "No es un interruptor: es el código de "
                + "idioma de la consola (es, en-US, ja…)."
        case "DM_MOTION_SENS":
            return "Escribe un factor de giro positivo que quepa en "
                + "31 caracteres y se pueda representar en precisión "
                + "simple. El 50 % equivale a 0,50."
        case "DM_NVN_GPU_TS":
            return "No es un interruptor: segment (por "
                + "segmento) o submission (por envío)."
        case "DM_VK_PSO_ASYNC":
            return "No es un interruptor: hilos de pipelines "
                + "en segundo plano, de 0 a 4 (sin lector en "
                + "iOS, como el resto de DM_VK_*)."
        case "DM_VK_DRIVER":
            return "No es un interruptor: la carpeta o el "
                + ".so de un driver Vulkan, o system (sin "
                + "lector en iOS: Metal no usa drivers)."
        default:
            return nil
        }
    }

    // Sin textoValor de instancia (r165-07.10): la
    // fila usa el de CatalogoInterruptores por
    // índice (r162-07.3) y este no tenía llamadores;
    // reparseaba las opciones en cada llamada.
}

enum CatalogoInterruptores {
    static let todos: [InterruptorAvanzado] = {
        guard let url = Bundle.main.url(forResource: "interruptores", withExtension: "json"),
              let datos = try? Data(contentsOf: url),
              // Por elemento, como el catálogo de juegos: una
              // fila rota no vacía los 662 interruptores (con
              // la lista vacía el editor no enseña nada y
              // envTxt pierde la prioridad y los numéricos).
              let lista = try? JSONDecoder().decode(
                  ListaTolerante<InterruptorAvanzado>.self,
                  from: datos).elementos
        else { return [] }
        // Sin nombres repetidos ni vacíos: nombre es la
        // identidad del ForEach y la clave del diccionario
        // de búsqueda, como en Catalogo.cargar (r32).
        // Por índices (r201-07.6): filter
        // copiaba cada interruptor (662,
        // con sus opciones) para leer su
        // nombre y sinDuplicados volvía a
        // copiarlo; la copia solo entra si
        // es nuevo y tiene nombre.
        var vistos: Set<String> = []
        vistos.reserveCapacity(lista.count)
        var salida: [InterruptorAvanzado] = []
        salida.reserveCapacity(lista.count)
        for indice in lista.indices
        where !lista[indice].nombre.isEmpty
            && vistos.insert(
                lista[indice].nombre).inserted {
            salida.append(lista[indice])
        }
        return salida
    }()

    /// Nombres del catálogo, una vez: la prioridad de
    /// envTxt y del decode de interruptores (r31/r32).
    static let nombres: Set<String> = Set(todos.map { $0.nombre })

    /// Texto de búsqueda sin acentos ni mayúsculas por
    /// interruptor, una vez: «graficos» encuentra
    /// «Gráficos», como el buscador de Ajustes. Plegar
    /// 662 filas en cada tecla y render era el coste.
    // Alineada con todos (r161-07.2): el
    // diccionario hasheaba el nombre de
    // cada fila (662) en cada tecla para
    // leer su texto de búsqueda.
    /// Plegado del buscador de Avanzado
    /// (r252-07.3): el folding solo no translitera
    /// ß/æ/ø/œ/ł/đ/þ/ð ni las ligaduras, y una
    /// fila con «Straße»/«Æsop» en su texto no
    /// salía buscando «strasse»/«aesop», mientras
    /// el buscador de Ajustes sí las baja así
    /// desde r115. Mismo plegado en el índice y
    /// en la consulta, o no casan entre sí.
    static func plegadoBusqueda(
        _ texto: String) -> String {
        if texto.utf8.allSatisfy({ $0 < 128 }) {
            return texto.lowercased()
        }
        var ancho = ""
        ancho.reserveCapacity(texto.utf8.count)
        for escalar in texto.unicodeScalars {
            switch escalar.value {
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
            case 0x017F: ancho.append("s")
            default:
                ancho.unicodeScalars.append(escalar)
            }
        }
        return ancho.folding(
            options: [.diacriticInsensitive,
                      .caseInsensitive], locale: nil)
    }

    static let busquedaPlana: [String] = todos.map { i in
        // El hay de AdvancedTable.visible (nombre,
        // etiqueta, pruebaSi y área) más el título y
        // el área en español: sin pruebaSi, buscar por
        // el síntoma («black screen») no encontraba
        // aquí lo que allí sí (r58).
        plegadoBusqueda(
            [i.nombre, i.titulo, i.etiqueta,
             i.pruebaSi, i.area, i.areaEs]
                .joined(separator: " "))
    }

    /// Hay ASCII alineado (r198-07.7):
    /// con palabra e hay ASCII el
    /// contains de la búsqueda va por
    /// KMP de bytes; fuera de ASCII
    /// manda el contains de siempre.
    static let busquedaPlanaASCII: [Bool] =
        busquedaPlana.map {
            $0.utf8.allSatisfy({ $0 < 128 })
        }

    /// Título y área en español alineados
    /// (r195-07.5): la fila hasheaba
    /// etiqueta y área en los diccionarios
    /// por render y tecla. Mismos textos;
    /// el editor sigue con titulo/areaEs.
    static let titulos: [String] =
        todos.map { $0.titulo }
    static let areasEs: [String] =
        todos.map { $0.areaEs }

    /// Nombre en minúsculas alineado, para la
    /// fila developer que se encuentra por su
    /// nombre exacto sin bajarlo por tecla.
    static let nombresMinusculas: [String] =
        todos.map { $0.nombre.lowercased() }

    /// Juicio fijo de visibles por fila, una
    /// vez (r172-07.3): cada render y tecla
    /// comparaba nivel/ambito como cadenas y
    /// hasPrefix PN_/NX en las 662 filas, y
    /// el reparto volvia a comparar nivel.
    /// Alineado con todos: excluido es
    /// internal o PN_/NX, grupo es 0/1/2 de
    /// friendly/advanced/developer y -1 si
    /// el nivel no es ninguno (cuenta en el
    /// total y no entra en grupo, como el
    /// switch de antes).
    static let juicioVisible:
        [(excluido: Bool, esJuego: Bool,
          esDesarrollador: Bool, grupo: Int)] =
        todos.map { i in
            (excluido: i.nivel == "internal"
                || i.nombre.hasPrefix("PN_")
                || i.nombre.hasPrefix("NX"),
             esJuego: i.ambito == "game",
             esDesarrollador: i.nivel == "developer",
             grupo: i.nivel == "friendly" ? 0
                : i.nivel == "advanced" ? 1
                : i.nivel == "developer" ? 2 : -1)
        }

    /// env.txt equivalente: una línea CLAVE=valor por interruptor fijado.
    /// «Auto» (ausente) no se escribe: decide la app o el perfil, como el original.
    /// Un valor con saltos de línea no puede colar claves extra: se
    /// aplana a espacios (las claves extra van en «Entorno extra»,
    /// donde el arranque ya filtra protegidas y online).
    /// Interruptores de tipo número, para la coma decimal.
    private static let numericos: Set<String> = Set(
        todos.filter { $0.tipo == "number" }.map { $0.nombre })

    /// Ámbito solo-por-juego, una vez
    /// (r164-07.4): se reconstruía filtrando
    /// los 662 en cada envTxt de arranque.
    private static let ambitoJuego: Set<String> = Set(
        todos.filter { $0.ambito == "game" }.map { $0.nombre })

    /// Índice por nombre y rango numérico
    /// alineado, una vez (r253-07.1): juzgar
    /// un valor guardado contra su tipo al
    /// emitir el env buscaba la fila y
    /// reparseaba su rango por clave.
    /// `todos` ya viene sin nombres
    /// repetidos del cargador.
    private static let indicePorNombre:
        [String: Int] = Dictionary(
            uniqueKeysWithValues: todos.enumerated()
                .map { ($1.nombre, $0) })
    private static let rangosNumericos:
        [(minimo: Double, maximo: Double)?] =
        todos.map { interruptor in
            guard interruptor.tipo == "number",
                  let rango = interruptor.rango,
                  let minimo = Double(rango.minimo),
                  let maximo = Double(rango.maximo)
            else { return nil }
            return (minimo, maximo)
        }

    /// Las `toggle` cuyo lector no es booleano (ver
    /// `InterruptorAvanzado.opcionesDelMotor`).
    static let clavesNoBooleanas: Set<String> = [
        "DM_FPS_LIMIT", "DM_FPS_TARGET", "DM_LANG",
        "DM_MOTION_SENS", "DM_NVN_GPU_TS", "DM_VK_PSO_ASYNC",
        "DM_VK_DRIVER",
    ]

    // Los dos lectores de hle_fpslock.c admiten listas distintas.
    // El selector y la validación deben aceptar los mismos valores.
    // Listas una vez (r165-07.5): el literal y la suma
    // se construían en cada valorDelMotor/textoValor.
    private static let valoresFpsComunes =
        ["0", "15", "20", "30", "40", "45", "60"]
    private static let valoresFpsLimite =
        valoresFpsComunes + ["90", "120"]

    static func valoresFps(clave: String) -> [String] {
        clave == "DM_FPS_LIMIT"
            ? valoresFpsLimite : valoresFpsComunes
    }

    /// Valor normalizado de una clave no booleana, o nil si
    /// no cumple el formato de su lector. Las demás claves
    /// devuelven nil también: quien llama distingue con
    /// `clavesNoBooleanas`.
    static func valorDelMotor(clave: String,
                              valor: String) -> String? {
        // Con saltos también: un valor guardado «60\n»
        // (estado editado/importado) lo aplanaba envTxt a
        // «60 » y salía, pero la fusión global+juego y el
        // aviso «manual» de la página lo leían crudo, lo
        // daban por fuera de formato y el global ganaba
        // en silencio (r33). El editor sigue sin dejar
        // escribir saltos.
        // trim() de Java: con .whitespaces un valor
        // guardado «\u{00A0}60» valía aquí y salía al
        // env, donde el lector lo lee como 0.
        // Recorte por trozo (r192-07.2):
        // recortarJava copiaba entero un
        // valor guardado de megas con
        // blanco en un extremo antes de
        // que el switch/lo topes lo
        // rechazaran por largo, en cada
        // fila/render y al emitir el env.
        // El trozo dice lo mismo; solo el
        // valor válido (corto, o el driver
        // sin recortar) se materializa.
        let v = ModKits.recortarJavaTrozo(valor[...])
        switch clave {
        case "DM_FPS_LIMIT", "DM_FPS_TARGET":
            // Sin recorrer ni hashear un
            // valor guardado de megas
            // (r191-07.4): el válido más
            // largo mide 3 bytes y el
            // switch compara por largo
            // antes que por contenido.
            // Mismos valores aceptados.
            switch v {
            case "0", "15", "20", "30", "40",
                 "45", "60":
                return String(v)
            case "90", "120":
                return clave == "DM_FPS_LIMIT"
                    ? String(v) : nil
            default:
                return nil
            }
        case "DM_LANG":
            // Código de consola o etiqueta BCP-47, que el
            // lector mapea (fr-FR es fr); 0/1 no es idioma.
            // Tope antes de copiar (r165-07.4):
            // reemplazar «_» y partir copiaban una
            // etiqueta de megas antes de la guarda de
            // 31 bytes, y el reemplazo no cambia el
            // largo en bytes. Sin «_» no se copia.
            // Tope por prefijo (r174-07.8):
            // utf8.count recorría un valor
            // guardado de megas entero en
            // cada fila/render para
            // rechazarlo por pasar de 31.
            guard v.utf8.prefix(32).count <= 31
            else { return nil }
            let texto = String(v)
            // «_» por byte (r197-07.9):
            // contains buscaba por grafemas
            // en cada fila/render; el byte
            // 95 solo es «_».
            let etiqueta = texto.utf8.contains(95)
                ? texto.replacingOccurrences(of: "_", with: "-")
                : texto
            var partes = etiqueta.split(separator: "-", omittingEmptySubsequences: false)
            // Extensión BCP-47 (r263-07.1): el
            // singleton y su cola no son idioma
            // ni región, como ya cortan el
            // teléfono y su emisión; a mano se
            // rechazaba la etiqueta entera.
            if let corte = partes.indices.first(
                where: { partes[$0].utf8.count == 1 }),
               corte > 0 {
                partes = Array(partes[..<corte])
            }
            // Por bytes (r196-07.10): count
            // y allSatisfy por grafemas en
            // cada fila/render; con todo
            // letra/dígito ASCII el largo
            // en bytes es el de grafemas y
            // lo demás ya caía por clase.
            guard let primera = partes.first,
                  (2...3).contains(primera.utf8.count),
                  primera.utf8.allSatisfy({
                      ($0 >= 65 && $0 <= 90)
                          || ($0 >= 97 && $0 <= 122) }),
                  partes.dropFirst().allSatisfy({
                      (2...8).contains($0.utf8.count)
                          && $0.utf8.allSatisfy({
                              ($0 >= 65 && $0 <= 90)
                                  || ($0 >= 97 && $0 <= 122)
                                  || ($0 >= 48 && $0 <= 57) })
                  })
            else { return nil }
            // Una etiqueta desconocida haría que el lector saltara
            // a en-US y pisase una elección válida de la pantalla.
            guard codigoTelefono(etiqueta) != nil
            else { return nil }
            // La etiqueta entera, no el código de
            // consola (r252-07.1): devolver
            // codigoTelefono normalizaba «en-AU» a
            // «en-GB», «es-MX» a «es-419» y «zh-CN» a
            // «zh-Hans», y la región que el jugador
            // escribió se perdía al emitir DM_LANG,
            // mientras la vía «Idioma del teléfono»
            // sí escribe la etiqueta entera para que
            // GetRegionCode lea la región real
            // (r245). El lector mapea la etiqueta al
            // código, como dice el comentario de
            // arriba; se emite en su caja BCP-47
            // (idioma en minúsculas, escritura con
            // inicial, región en mayúsculas) para
            // no depender de la caja tecleada.
            return partes.enumerated().map { indice, parte in
                if indice == 0 { return parte.lowercased() }
                if parte.utf8.count == 4 {
                    return parte.prefix(1).uppercased()
                        + parte.dropFirst().lowercased()
                }
                if parte.utf8.count == 2 {
                    return parte.uppercased()
                }
                return parte.lowercased()
            }.joined(separator: "-")
        case "DM_MOTION_SENS":
            // Tope antes de copiar (r165-07.4), como
            // DM_LANG: la coma y el punto miden lo
            // mismo y sin coma no hay copia.
            guard v.utf8.prefix(32).count <= 31
            else { return nil }
            let texto = String(v)
            // Coma por byte (r197-07.9),
            // como el «_» de DM_LANG.
            let conPunto = texto.utf8.contains(44)
                ? texto.replacingOccurrences(of: ",", with: ".")
                : texto
            // hle_hid.c usa un búfer de 32 bytes y un float.
            // Un Double finito aún puede convertirse en infinito
            // o cero al llegar al sensor.
            guard let factor = Float(conPunto),
                  factor.isFinite, factor > 0
            else { return nil }
            return conPunto
        case "DM_NVN_GPU_TS":
            // Por switch (r191-07.4): el
            // Set hasheaba entero un valor
            // guardado de megas en cada
            // fila/render y al emitir el
            // env. Mismos valores.
            switch v {
            case "segment", "submission",
                 "segment_gaps",
                 "segment_submit_gaps":
                return String(v)
            default:
                return nil
            }
        case "DM_VK_PSO_ASYNC":
            switch v {
            case "0", "1", "2", "3", "4":
                return String(v)
            default:
                return nil
            }
        case "DM_VK_DRIVER":
            // 0/1 era el «Apagado/Encendido» de la versión
            // anterior, no una carpeta de driver.
            if v.isEmpty || v == "0" || v == "1" {
                return nil
            }
            // Sin recorte, el propio valor
            // comparte almacenamiento; con
            // recorte se materializa el
            // trozo, como recortarJava.
            return v.startIndex == valor.startIndex
                && v.endIndex == valor.endIndex
                ? valor : String(v)
        default:
            return nil
        }
    }

    private static let clavesInternet: Set<String> = [
        "DM_COOP_INTERNET", "DM_COOP_ROOM", "DM_COOP_RELAY",
    ]

    private static func claveDeJugador(_ clave: String) -> Bool {
        // Tope por prefijo (r174-07.8),
        // como valorDelMotor: una clave de
        // megas se contaba entera antes
        // del allSatisfy que ya la acota.
        !clave.isEmpty
            && clave.utf8.prefix(129).count <= 128
            // Por bytes (r196-07.9):
            // allSatisfy por grafemas en
            // cada clave del env (miles);
            // letra/dígito ASCII o «_» es
            // byte en esos rangos y un
            // grafema con marca trae bytes
            // fuera, como antes.
            && clave.utf8.allSatisfy {
                ($0 >= 65 && $0 <= 90)
                    || ($0 >= 97 && $0 <= 122)
                    || ($0 >= 48 && $0 <= 57)
                    || $0 == 95
            }
            && !protegidas.contains(clave)
            && !clavesInternet.contains(clave)
            && !clave.hasPrefix("PN_ONLINE")
            && !clave.hasPrefix("PN_NEXTENDO_")
    }

    /// Saltos a espacios sin partir si no hay ninguno
    /// (r165-07.2): components+joined copiaban cada
    /// valor (hasta 4 096 de 4 096 bytes) en cada
    /// envTxt, también sin saltos, que es lo normal.
    /// Sin escalares de .newlines el aplanado es el
    /// propio texto; con ellos, el de siempre.
    private static func aplanarSaltos(
        _ texto: String) -> String {
        // Saltos por valor (r194-07.2):
        // CharacterSet.newlines se pedía por
        // escalar de cada valor (hasta 4 096
        // valores de 4 096 en envTxt). Son
        // U+000A–U+000D, U+0085 y U+2028/29.
        func esSalto(_ valor: UInt32) -> Bool {
            switch valor {
            case 0x0A...0x0D, 0x85, 0x2028, 0x2029:
                return true
            default:
                return false
            }
        }
        guard texto.unicodeScalars.contains(where: {
            esSalto($0.value)
        }) else { return texto }
        // Por tramos (r197-07.8): con
        // saltos, components asignaba el
        // array de trozos y joined
        // copiaba otra vez cada valor
        // (hasta 4 096 de 4 096 en
        // envTxt). Cada escalar de salto
        // es un espacio, como el
        // components+joined de antes
        // (CRLF son dos espacios).
        var salida = ""
        salida.reserveCapacity(texto.utf8.count)
        var inicioTramo = texto.startIndex
        var indice = texto.unicodeScalars.startIndex
        while indice < texto.unicodeScalars.endIndex {
            if esSalto(
                texto.unicodeScalars[indice].value) {
                salida.append(contentsOf:
                    texto[inicioTramo..<indice])
                salida.append(" ")
                inicioTramo = texto.unicodeScalars
                    .index(after: indice)
            }
            indice = texto.unicodeScalars
                .index(after: indice)
        }
        salida.append(contentsOf:
            texto[inicioTramo...])
        return salida
    }

    /// Valor de catálogo listo para el env,
    /// o nil si no cumple lo que el editor
    /// exige al guardarlo (r253-07.1): solo
    /// las siete no booleanas se juzgaban
    /// al emitir, y un valor restaurado o
    /// editado fuera de tipo (toggle «2»,
    /// choice ajena, número fuera de rango
    /// o no finito, vacío o con controles)
    /// salía crudo y pisaba la línea amable
    /// con algo que el lector leía como
    /// otra cosa. Mismo juicio que
    /// `errorValor`: recorte de Java, coma
    /// decimal a punto en number, sufijo
    /// f/F/d/D y hexadecimal solo con «p».
    /// Las claves que no son del catálogo
    /// no pasan por aquí: son el entorno
    /// manual del jugador y salen como
    /// hasta ahora. Los saltos se aplanan
    /// antes, como en el resto del env.
    private static func valorDeCatalogoValido(
        clave: String, valor: String) -> String? {
        guard let indice = indicePorNombre[clave]
        else { return nil }
        let interruptor = todos[indice]
        let v = ModKits.recortarJavaTrozo(
            aplanarSaltos(
                textoAcotado(valor, maximo: 4096))[...])
        guard !v.isEmpty,
              !v.unicodeScalars.contains(where: {
                  switch $0.value {
                  case 0...0x1F, 0x7F...0x9F:
                      return true
                  default:
                      return false
                  }
              })
        else { return nil }
        switch interruptor.tipo {
        case "toggle":
            return v == "0" || v == "1"
                ? String(v) : nil
        case "number":
            // Con punto, como lo guarda el
            // editor; el sufijo se queda, que
            // es lo que el jugador fijó.
            // Agrupado enseñado (r266-07.1):
            // un «10.000,5» guardado/restaurado
            // no parseaba y no salía.
            let crudo = numeroAgrupadoEnEspanol(
                String(v)) ?? (v.utf8.contains(44)
                ? v.replacingOccurrences(
                    of: ",", with: ".")
                : String(v))
            var sinSufijo = crudo[...]
            if let ultimo = crudo.utf8.last,
               ultimo == 102 || ultimo == 70
                || ultimo == 100 || ultimo == 68,
               crudo.utf8.count > 1 {
                sinSufijo = crudo.dropLast()
            }
            let sinSigno = sinSufijo.utf8.first == 43
                || sinSufijo.utf8.first == 45
                ? sinSufijo.dropFirst() : sinSufijo
            let bytes = Array(sinSigno.utf8.prefix(2))
            let hexSinP = bytes.count == 2
                && bytes[0] == 48
                && (bytes[1] == 120 || bytes[1] == 88)
                && !sinSigno.utf8.contains(112)
                && !sinSigno.utf8.contains(80)
            guard !hexSinP,
                  let n = Double(String(sinSufijo)),
                  n.isFinite
            else { return nil }
            if let rango = rangosNumericos[indice],
               n < rango.minimo || n > rango.maximo {
                return nil
            }
            return crudo
        case "choice":
            // Sin opciones parseadas el
            // editor acepta cualquier valor:
            // aquí igual, no se inventa una
            // lista que el catálogo no trae.
            return opcionesTexto[indice].isEmpty
                || etiquetasTexto[indice][String(v)]
                    != nil
                ? String(v) : nil
        default:
            return String(v)
        }
    }

    /// El valor tal cual saldría en el env
    /// para esta clave, o nil si no sale
    /// (r253-07.4): la huella Local, el
    /// detector de manual que manda y el
    /// aviso de DM_PAD_MAP espejan envTxt
    /// y cada uno repetía su mitad del
    /// juicio; con el catálogo juzgado al
    /// emitir, un fijado corrupto contaba
    /// en la huella y en los avisos sin
    /// correr. Fuera del catálogo sale
    /// como hasta ahora, aplanado y
    /// acotado.
    static func valorQueSale(
        clave: String, valor: String) -> String? {
        if valor.utf8.contains(0) { return nil }
        if clavesNoBooleanas.contains(clave) {
            return valorDelMotor(
                clave: clave,
                valor: aplanarSaltos(
                    textoAcotado(valor, maximo: 4096)))
        }
        if nombres.contains(clave) {
            return valorDeCatalogoValido(
                clave: clave, valor: valor)
        }
        return aplanarSaltos(
            textoAcotado(valor, maximo: 4096))
    }

    /// Cuántos fijados salen de verdad al
    /// env (r256-07.4): «Fijados» contaba
    /// todo el diccionario, también un
    /// valor no válido que la fila ya
    /// enseña «(no válido)» y no sale, una
    /// clave protegida que envTxt tira y,
    /// en global, una de ámbito solo-por-
    /// juego que fuera del juego no
    /// existe. El botón de restablecer
    /// sigue saliendo con cualquier
    /// fijado, válido o no.
    static func cuentaQueSalen(
        _ valores: [String: String],
        esGlobal: Bool) -> Int {
        var cuenta = 0
        for indice in valores.indices
        where claveDeJugador(valores[indice].key)
            && !(esGlobal && ambitoJuego.contains(
                valores[indice].key))
            && valorQueSale(
                clave: valores[indice].key,
                valor: valores[indice].value)
                != nil {
            cuenta += 1
        }
        return cuenta
    }

    static func envTxt(_ valores: [String: String]) -> String {
        // Una clave guardada por una versión anterior no puede
        // colar líneas: solo claves [A-Z0-9_] y nunca las que
        // pone el launcher ni las online (ArranqueHost también
        // las salta, pero no deben ni salir de aquí).
        // Topes: el diccionario guardado puede traer miles
        // de claves o un valor de MiB y el env.txt entero
        // viajaba al arranque y a compartir. El catálogo
        // real tiene 662 interruptores, y sus claves van
        // primero: con el orden alfabético a secas, miles
        // de claves basura tempranas (estado editado o
        // importado) empujaban fuera del tope interruptores
        // reales fijados por el jugador (r31).
        // Filtrar antes de recortar, no solo priorizar
        // el catálogo: claves protegidas, en línea o con
        // valor fuera de formato ocupaban hueco del tope
        // y empujaban fuera claves válidas que no son
        // del catálogo (r32, continuación de r31).
        // Una pasada (r164-07.2): el filtro
        // aplanaba el valor y valorDelMotor lo
        // juzgaba, y la emisión repetía el
        // aplanado y el juicio por clave (hasta
        // 4 096 valores de 4 096). El aplanado
        // solo hace falta en las no booleanas
        // (valorDelMotor da nil en el resto,
        // que son justo las de clavesNoBooleanas);
        // las demás se aplanan al emitir, solo
        // las que entran en el tope, como antes.
        // Catálogo y resto partidos al recoger
        // (r164-07.3): el comparador hasheaba
        // las dos claves contra nombres en cada
        // comparación; ordenar cada grupo por
        // clave da el mismo orden (catálogo
        // primero, A-Z dentro de cada grupo).
        typealias Entrada = (clave: String, crudo: String,
                             normalizado: String?)
        var delCatalogo: [Entrada] = []
        var resto: [Entrada] = []
        // Por índices (r204-07.1): el for
        // sobre el diccionario copiaba
        // clave y valor de cada entrada
        // (hasta 4 096, valor de hasta
        // 1 MiB) también de las que el
        // where rechazaba; se juzga en
        // el sitio y la copia solo entra
        // si la entrada pasa. Mismo
        // orden de juicio y mismas
        // entradas.
        for indice in valores.indices
        where claveDeJugador(valores[indice].key)
            && !valores[indice].value.utf8
                .contains(0) {
            let clave = valores[indice].key
            let crudo = valores[indice].value
            var normalizado: String?
            if clavesNoBooleanas.contains(clave) {
                // Toggle no booleano con valor fuera
                // de formato (el «Encendido»=1 de
                // una versión anterior): no sale.
                // Emitirlo pisaba la línea amable y
                // el lector lo rechazaba o lo leía
                // como otra cosa.
                guard let delMotor = valorDelMotor(
                    clave: clave,
                    valor: aplanarSaltos(
                        textoAcotado(crudo, maximo: 4096)))
                else { continue }
                normalizado = delMotor
            } else if nombres.contains(clave) {
                // El resto del catálogo, con el
                // mismo juicio que el editor
                // (r253-07.1): fuera de tipo no
                // sale ni ocupa hueco del tope,
                // como las no booleanas.
                guard let valido =
                    valorDeCatalogoValido(
                        clave: clave, valor: crudo)
                else { continue }
                normalizado = valido
            }
            if nombres.contains(clave) {
                delCatalogo.append((clave, crudo, normalizado))
            } else {
                resto.append((clave, crudo, normalizado))
            }
        }
        delCatalogo.sort { $0.clave < $1.clave }
        resto.sort { $0.clave < $1.clave }
        // Sin concatenar ni mapear (r165-07.3): la
        // suma copiaba los dos grupos enteros antes
        // del prefijo de 4 096 y map+joined
        // materializaba las 4 096 líneas para
        // unirlas otra vez. Mismo orden y tope:
        // catálogo primero y el resto hasta llenar.
        var salida = ""
        var emitidas = 0
        // Por índices (r201-07.7): el for
        // copiaba cada entrada (clave,
        // crudo y normalizado, hasta
        // 4 096) al emitir el env de
        // arranque; se lee en el sitio.
        func emitir(_ lista: [Entrada],
                    _ indice: Int) {
            var valor = lista[indice].normalizado
                ?? aplanarSaltos(
                    textoAcotado(lista[indice].crudo,
                                 maximo: 4096))
            // Un número guardado con coma decimal por una
            // versión anterior llegaba al motor como su
            // parte entera («1,5» = 1): con punto al salir.
            if Self.numericos.contains(
                lista[indice].clave),
               valor.utf8.contains(44) {
                valor = valor.replacingOccurrences(
                    of: ",", with: ".")
            }
            if emitidas > 0 { salida += "\n" }
            salida += "\(lista[indice].clave)=\(valor)"
            emitidas += 1
        }
        for indice in delCatalogo.indices
        where indice < 4096 {
            emitir(delCatalogo, indice)
        }
        if emitidas < 4096 {
            // Tope fijado antes, como el
            // prefix de antes: emitidas
            // crece al emitir.
            let limiteResto = 4096 - emitidas
            for indice in resto.indices
            where indice < limiteResto {
                emitir(resto, indice)
            }
        }
        return salida
    }

    /// env.txt efectivo de un juego: global heredado, el juego gana,
    /// como la herencia de ajustes del original. Las claves de
    /// ámbito solo-por-juego (`scope=game`) no se toman del
    /// global aunque una versión anterior las fijara ahí: fuera
    /// del juego no existen, como en el original.
    static func envTxt(global: [String: String],
                       juego: [String: String]) -> String {
        // Fusión en una pasada (r164-07.4):
        // dos filter y un merging copiaban los
        // dos diccionarios enteros por arranque.
        // El juego gana, como merging.
        var fusion: [String: String] = [:]
        fusion.reserveCapacity(global.count + juego.count)
        // Por índices (r204-07.2): los for
        // sobre los diccionarios copiaban
        // clave y valor de cada entrada
        // también de las rechazadas (ámbito
        // solo-por-juego en el global, NUL
        // o fuera de formato en el juego);
        // se juzga en el sitio y la copia
        // solo entra en la fusión. Misma
        // fusión y mismo orden de juicio.
        for indice in global.indices
        where !ambitoJuego.contains(
            global[indice].key) {
            fusion[global[indice].key] =
                global[indice].value
        }
        // Un «Encendido» antiguo en una opción que ya no es
        // booleana tampoco debe tapar la elección global válida.
        // Ni un valor de catálogo fuera de tipo por juego
        // (r253-07.4): tapaba el global válido en la
        // fusión y luego envTxt lo descartaba, perdiendo
        // los dos.
        for indice in juego.indices
        where valorQueSale(
            clave: juego[indice].key,
            valor: juego[indice].value) != nil {
            fusion[juego[indice].key] =
                juego[indice].value
        }
        return envTxt(fusion)
    }

    /// Líneas CLAVE=valor de un archivo env del jugador en
    /// Documents/Peanuts, como `GameActivity.envLines` del
    /// original: sin líneas vacías, sin comentarios (#) y solo
    /// con «=» tras la clave. Si el archivo no existe, nada.
    private static func lineasArchivoEnv(_ nombreArchivo: String) -> [String] {
        // Con tope y solo archivo regular: un env.txt de
        // gigas (o un FIFO) en Documents/Peanuts tumbaba o
        // colgaba cada arranque del juego.
        guard let documentos = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask).first
        else { return [] }
        let carpeta = documentos.appendingPathComponent(
            "Peanuts", isDirectory: true)
        let archivo = carpeta.appendingPathComponent(nombreArchivo)
        // Peanuts/ o el env enlazados: las líneas salían
        // de otra carpeta/archivo como si fueran del
        // jugador (r28 lo nombró; r29 lo cierra).
        guard !PartidasJuegoView.esEnlace(carpeta),
              !PartidasJuegoView.esEnlace(archivo),
              let datos = archivo.datosSiNoPasaDe(1 << 20)
        else { return [] }
        // Con reemplazo U+FFFD, como el envLines del
        // original (`new String(bytes, UTF_8)`): un byte
        // Latin-1 en un comentario tiraba aquí las líneas
        // manuales enteras y en Android corrían (r51-
        // datos). Los detectores de la huella Local
        // (paresEnvManual y valoresEnv) decodifican igual
        // desde r52-datos: si uno volviera a estricto, la
        // huella contaría otra cosa que lo que corre.
        // Sin quitar el BOM, como allí y en los
        // detectores: su primera línea no manda.
        return lineasManuales(ModKits.textoJavaUTF8(datos))
    }

    /// Claves que los env.txt del jugador (general y de
    /// este juego) dejan pasar al motor, con el mismo
    /// filtro que fusionando: la página del juego las
    /// necesita para no prometer su límite/forma encima
    /// de una línea manual de archivo, que manda igual
    /// que la del entorno extra (r35 solo miraba esa).
    static func clavesManualesEnArchivos(
        titleID: String) -> Set<String> {
        var claves: Set<String> = []
        var nombres = ["env.txt"]
        if !titleID.isEmpty,
           // Solo ASCII: un title ID con letras Unicode
           // se interpolaba en el nombre y dos ids que
           // solo difieren en normalización caían en el
           // mismo env-<id>.txt en APFS (env de otro
           // juego); los reales y SINID-… son ASCII.
           // Por bytes (r196-07.9), como
           // claveDeJugador.
           titleID.utf8.allSatisfy({
               ($0 >= 65 && $0 <= 90)
                   || ($0 >= 97 && $0 <= 122)
                   || ($0 >= 48 && $0 <= 57)
                   || $0 == 45 || $0 == 95
           }) {
            nombres.append("env-\(titleID).txt")
        }
        // Por índices (r203-07.4): los for
        // copiaban cada línea de los env.txt
        // (hasta 1 MiB por archivo) al
        // aparecer la página, para leer
        // solo su clave.
        for indiceNombre in nombres.indices {
            let lineas = lineasArchivoEnv(
                nombres[indiceNombre])
            for indiceLinea in lineas.indices {
                if let corte = lineas[indiceLinea]
                    .firstIndex(of: "=") {
                    // Recorte explícito también aquí:
                    // lineasManuales ya reescribe
                    // «CLAVE =valor» sin el espacio, pero
                    // esta función no debe depender de
                    // eso —insertar «CLAVE » dejaba a la
                    // página prometiendo su límite/forma
                    // encima del manual que sí manda al
                    // arrancar (r43-datos, r44).
                    // Recorte por trozo
                    // (r192-07.9): String +
                    // recortarJava copiaban la
                    // clave dos veces por línea
                    // de los env.txt al aparecer
                    // la página. Mismas claves.
                    claves.insert(String(ModKits
                        .recortarJavaTrozo(
                            lineas[indiceLinea][..<corte])))
                }
            }
        }
        return claves
    }

    // Mismo filtro para archivos, texto pegado y todas las vías
    // de arranque. Un NUL cortaría el resto de env.txt al pasar a C.
    private static func lineasManuales(_ texto: String) -> [String] {
        // Solo \n y trim() de Java, como envLines del
        // original: isNewline partía también por CR
        // suelto/VT/FF/NEL/U+2028/U+2029 (una segunda
        // clave dentro del valor corría aquí y no
        // allí) y .whitespaces recortaba el NBSP
        // inicial (la clave mandaba aquí y no allí)
        // pero no U+0001 (al revés) (r69).
        // Por trozos (r164-07.5): String(linea)
        // y recortarJava copiaban cada línea
        // del env (hasta 1 MiB) antes de
        // juzgarla; el trozo recortado dice lo
        // mismo sin copiar.
        // Por índices y NUL al final
        // (r169-07.5): split materializaba los
        // trozos del env entero (1 MiB) y el
        // escaneo de NUL recorría cada línea
        // antes de rechazarla por comentario,
        // sin «=» o clave inválida. Mismas
        // líneas y mismo rechazo: el NUL de
        // la clave lo rechaza claveDeJugador
        // y el del valor se mira antes de
        // emitir.
        var salida: [String] = []
        var desde = texto.startIndex
        while desde < texto.endIndex {
            let finLinea = texto[desde...]
                .firstIndex(of: "\n") ?? texto.endIndex
            let linea = texto[desde..<finLinea]
            desde = finLinea < texto.endIndex
                ? texto.index(after: finLinea)
                : texto.endIndex
            let limpia = ModKits.recortarJavaTrozo(linea)
            guard !limpia.hasPrefix("#"),
                  let corte = limpia.firstIndex(of: "=")
            else { continue }
            // «CLAVE =valor» vale en el original (envLines
            // pasa la línea y has() recorta la clave): aquí
            // la clave con el espacio final no pasaba
            // claveDeJugador y la línea se tiraba en
            // silencio, p. ej. un env.txt traído de Android
            // (r35). Se reescribe sin el espacio; el valor
            // va tal cual tras el «=», como en el original.
            let clave = ModKits.recortarJavaTrozo(
                limpia[..<corte])
            // Tope antes de copiar (r164-07.5):
            // claveDeJugador ya rechaza >128
            // bytes, pero String(clave) copiaba
            // una clave de megas para eso.
            guard clave.utf8.prefix(129).count <= 128
            else { continue }
            let claveTexto = String(clave)
            guard claveDeJugador(claveTexto),
                  !limpia.utf8.contains(0)
            else { continue }
            salida.append(
                claveTexto + String(limpia[corte...]))
        }
        return salida
    }

    /// Env del jugador en el orden del original
    /// (`GameActivity.start`): primero PN_AMIIBO si el amiibo
    /// está encendido para este juego —solo se escribe =1, como
    /// `AmiiboSwitch.env`; apagado no escribe nada y el motor
    /// usa su bloque sin amiibo— y antes de cualquier línea del
    /// jugador, que gana si repite clave. Después el catálogo
    /// fijado (`env`, global+juego), el env.txt del jugador, el
    /// «Entorno extra» del juego y por último env-<titleID>.txt.
    /// Los archivos se leen de Documents/Peanuts solo si el
    /// llamador pasa el titleID. El llamador pasa ya el amiibo
    /// efectivo (`ajustes.amiiboEfectivo(global:)`).
    static func fusionando(entornoExtra: String, sobre env: String,
                           amiibo: Bool = false,
                           titleID: String? = nil) -> String {
        // Unido una vez (r169-07.6): cada
        // grupo se unía y el resultado se
        // volvía a unir, copiando los env
        // enteros (1 MiB por archivo) dos
        // veces por arranque. Mismo orden y
        // mismos saltos entre líneas.
        var salida = ""
        func anade(_ parte: String) {
            if parte.isEmpty { return }
            if !salida.isEmpty { salida += "\n" }
            salida += parte
        }
        if amiibo { anade("PN_AMIIBO=1") }
        anade(env)
        if titleID != nil {
            // Por índices (r203-07.5): los for
            // copiaban cada línea del env
            // (hasta 1 MiB por archivo y el
            // entorno extra) al arrancar.
            let lineasArchivo = lineasArchivoEnv("env.txt")
            for indice in lineasArchivo.indices {
                anade(lineasArchivo[indice])
            }
        }
        let lineasExtra = lineasManuales(entornoExtra)
        for indice in lineasExtra.indices {
            anade(lineasExtra[indice])
        }
        if let titleID,
           !titleID.isEmpty,
           // También SINID-… (con guion): su env-<id>.txt
           // nunca se leía. Sin barra ni puntos: el nombre
           // no sale de Documents/Peanuts.
           // Solo ASCII: un title ID con letras Unicode
           // se interpolaba en el nombre y dos ids que
           // solo difieren en normalización caían en el
           // mismo env-<id>.txt en APFS (env de otro
           // juego); los reales y SINID-… son ASCII.
           // Por bytes (r196-07.9), como
           // claveDeJugador.
           titleID.utf8.allSatisfy({
               ($0 >= 65 && $0 <= 90)
                   || ($0 >= 97 && $0 <= 122)
                   || ($0 >= 48 && $0 <= 57)
                   || $0 == 45 || $0 == 95
           }) {
            let lineasJuego = lineasArchivoEnv(
                "env-\(titleID).txt")
            for indice in lineasJuego.indices {
                anade(lineasJuego[indice])
            }
        }
        return salida
    }

    // MARK: ¿Lo honra el motor iOS?
    //
    // Cadena real: lo fijado aquí forma el env.txt que
    // ArranqueJuego.preparar pasa a ArranqueHost.c, que lo aplica
    // con setenv (la última línea gana) antes de la precarga del
    // host; el motor lo lee con getenv/vka_env_str al arrancar o
    // al primer uso. Pero no todo el catálogo tiene lector en el
    // motor iOS compilado (494 fuentes de
    // engine/manifests/fuentes-motor.txt): la mayoría de DM_VK_*
    // es del backend Vulkan/Android/Turnip, que aquí no se
    // compila (Metal), y otro tanto es del packer de escritorio.
    // Esas claves se pasan igual en el env.txt —como en el
    // original, que también las escribe— pero la pantalla dice
    // que en iPhone no hacen nada y por qué, sin fingir.
    // `conLector` es la lista medida buscando el literal
    // "CLAVE" en las fuentes compiladas
    // (engine/manifests/fuentes-motor.txt) y sus cabeceras,
    // menos las que solo salen en la lista de protegidas de
    // ArranqueHost.c, que nadie lee (r22: DM_GUEST_VULKAN y
    // DM_PROFILE_PAIRS/MANIFEST/PROGRAMS salieron por eso;
    // su veredicto ya era el de protegida). 246 de 662 (r109-13: +20 con lector en DmGamepad/haptics/stick_deadzone/pad_switch2/memstat que salian «sin efecto» teniendolo: DM_RUMBLE_MIN, DM_STICK_DEADZONE_L/R, DM_PAD_MERGE/PRESS_TO_JOIN, DM_SW2_*, DM_MEMSTAT*, DM_THRCPU, DM_TOUCH_HAPTICS, DM_MENU_BUTTON, DM_SAVED_CHOICES, DM_CTRL_PROMPT_TEXT).
    // Regenerarla es repetir esa búsqueda; si el motor gana
    // un lector, su clave entra aquí. Ojo con las 24 de
    // r21-motor (DM_AUDIO_FEED/STALL_MS, DM_AV1_MC_FAIL,
    // DM_DAV1D_*, 13 DM_DBFZ_*, DM_DIRTY_BLOCK_AT/KB,
    // DM_DIRTY_FAULT_RUN_KB/SITES, DM_MOVIE_RGBA_NEON,
    // DM_SPARSE3D_STD): sus lectores están en los duplicados
    // Android excluidos del manifiesto (hle_audio.c,
    // hle_movie*.c, nvn_dirty.c, nvn_tex.c de peanuts/) o en
    // mods/dbfz, que no se compila; la pieza Apple que entra
    // no las lee, así que «sin efecto en iOS» es lo veraz y
    // no entran hasta que un lector compilado las lea.

    /// Claves que solo pone el launcher (ArranqueHost.c
    /// clave_protegida, como GameActivity.PROTECTED y más): una
    /// línea del jugador no las pisa, se salta con nota en el log.
    static let protegidas: Set<String> = [
        "DM_SAVE", "DM_ROMFS", "DM_TEMP", "DM_ROOT", "DM_AOC_DIR",
        "DM_GUEST_VULKAN", "HOME", "DM_PROFILE_PATH",
        "DM_PROFILE_SEED", "DM_PROFILE_PAIRS", "DM_PROFILE_PROGRAMS",
        "DM_PROFILE_MANIFEST", "DM_NX_KEYS", "DM_MSL_DIR",
        "DM_NVN_SHMAP", "PN_SPV_DIR", "TMPDIR",
    ]

    /// Claves con lector literal en el motor iOS compilado.
    static let conLector: Set<String> = Set("""
        DM_ALIAS_SIZE DM_ALIAS_WINDOWS DM_ALLOC_BIG_ALIGN DM_AOC_DIR DM_AOC_OWNED DM_APP_POOL_MB
        DM_ASPECT_PLAN DM_AUDIO DM_AUDIO_CLOCK DM_AUDIO_DUMP DM_AUDIO_MUTE DM_AUDREN_TRACE
        DM_AUDREN_WAIT DM_AV1_DAV1D DM_AVC_LOW_LATENCY DM_BOOTPROF DM_CHEATS DM_CHEATS_ANY_BUILD
        DM_CHEATS_DEBUG DM_CHEATS_ON DM_CODEC_STATS DM_CODEC_THREAD DM_COOP DM_COOP_DISCOVERY
        DM_COOP_INTERNET DM_COOP_JOIN DM_COOP_MODS DM_COOP_RELAY DM_COOP_ROOM DM_COOP_TCP
        DM_CORE_LOCK_SECS DM_CORE_PREEMPT DM_CTL DM_CTRL_PROMPT_TEXT DM_DBG DM_DBG_AU_FRAMES DM_DETCLOCK
        DM_DETCLOCK_PACE DM_DEVTOOLS DM_DRS DM_DRS_FLOOR_ROWS DM_DYNAMIC_RESOLUTION DM_EOS_STANDIN
        DM_FASTBOOT DM_FD_LOG DM_FIXED_TIME DM_FONT_DIR DM_FORCE_STRICT DM_FPSLOCKER
        DM_FPSLOCKER_INTERVAL DM_FPSLOCKER_OWNED DM_FPSLOCKER_PLAN DM_FPS_DECOUPLE DM_FPS_ELAPSED_STEP DM_FPS_HOLD
        DM_FPS_HOLD60 DM_FPS_LIMIT DM_FPS_LOCK_ROWS DM_FPS_TARGET DM_FS DM_FSLOG
        DM_FSLOG_HASH DM_GAME_ARGS_ADD DM_GAME_ENV DM_GLSLC_CAPTURE DM_GRAPHICS_SCALE DM_GUEST_SPAWN_TEST
        DM_HITCH_DUMP DM_HLECOUNT DM_HLECOUNT_AT DM_IMPORTS DM_KBD
        DM_KEYS DM_LANG DM_LAUNCH_PARAM DM_LOADHASH DM_LONGFRAME DM_MAIN_HANDOFF_NOTIFY
        DM_MARK_DRAWS DM_MARK_KEYS_STOP DM_MEM_CAP_GB DM_MEM_MAP_LIMIT DM_MEMSTAT DM_MEMSTAT_DUMP DM_MEMSTAT_WALK DM_MENU_BUTTON DM_MIC DM_MII_DB DM_MII_MODEL
        DM_MODULE_ARENA DM_MOD_INIT_ARRAY DM_MOD_LIBS DM_MOTION DM_MOTION_ACC_SIGN DM_MOTION_AXES
        DM_MOTION_LOG DM_MOTION_SENS DM_MOVIE_SKIP DM_MOVIE_TRACE DM_NRO DM_NSP_ROMFS
        DM_NUP_CACHE_MB DM_NUP_DISK_MB DM_NVN_API DM_NVN_CAPTURE DM_NVN_CBLOG DM_NVN_CMDSTAT
        DM_NVN_FRAMES DM_NVN_GPU_TS DM_NVN_LOG DM_NVN_POOLS DM_NVN_PROF DM_NVN_PROGTRACE
        DM_NVN_REPORT_VALUE_TS DM_NVN_SHDUMP DM_NVN_TEXINFO DM_NVN_TEXPOOL_RANGE DM_NVN_TSV DM_NVN_TSV_CALLS
        DM_NVN_VLOG DM_NX_KEYS DM_OE_SCRIPT DM_OODLE_JOB DM_OODLE_SERVE DM_OPMODE
        DM_OPTION_PATCHES DM_OPUS_DUMP DM_OPUS_SDK DM_PAD_LABELLED DM_PAD_MAP DM_PAD_MERGE DM_PAD_PRESS_TO_JOIN DM_PATCH_VARIANT
        DM_PHONE_MOTION DM_PRELOAD DM_PRESENT_HZ DM_PRESENT_INTERVAL DM_PREV_PROGRAM DM_PROBE
        DM_PROBE_DUMP DM_PROBE_EVERY DM_PROBE_HEAP DM_PROBE_HEAPFRAME DM_PROBE_HEAPNAME DM_PROBE_LIMIT
        DM_PROBE_LIVE DM_PROBE_POLL DM_PROBE_WATCH DM_PROFILE_PATH DM_PROFILE_SEED DM_PROGRAM_ID
        DM_QOS_EDGES DM_QOS_MAP DM_REC
        DM_REGIONS DM_RENDER_COND DM_RENDER_SCALE DM_ROMFS DM_ROMFS_OVERLAY DM_ROMFS_SUBST
        DM_ROMFS_ZSTD_CHECK DM_ROOT DM_RT DM_RT_VALUES DM_RUMBLE DM_RUMBLE_GAIN
        DM_RUMBLE_LOG DM_RUMBLE_MIN DM_SAVE DM_SAVE_DUMP_AFTER DM_SAVE_SYNC DM_SAVE_WATCH DM_SAVED_CHOICES DM_SDCARD
        DM_SDCARD_OVERLAY DM_SF_TRACE DM_SHAKE_G DM_SHARED_FONT DM_SHARED_FONT_EXT DM_SLOWFRAME
        DM_SPIN DM_STALL_DUMP DM_STICK_DEADZONE_L DM_STICK_DEADZONE_R DM_SVC DM_SW2 DM_SW2_GYRO_DPS DM_SW2_HOST DM_SW2_MAP DM_SW2_MOTION DM_SW2_MOTION_SIDE DM_SW2_VERBOSE DM_SWKBD_INLINE_DELAY DM_SYMCHECK DM_TEMP
        DM_TEST_FS_FAIL DM_TEST_FS_FAILAT DM_TEST_KEYRACE DM_TEST_KILL_AT DM_TEST_PRESENT_LAG DM_TEST_SWKBD_HOLD_MS DM_THRCPU DM_TOUCH_HAPTICS
        DM_TEST_SWKBD_LAG_MS DM_THERMAL_CAP DM_THR DM_TIME DM_TIME_OFFSET DM_TOUCH_LOG
        DM_UE_FREE_CHECK DM_UE_MALLOC DM_UE_TEXTURE_POOL DM_UID DM_USER DM_USERS
        DM_USER_IMAGES DM_VK_B2T_MIRROR DM_VK_PICTURE_ASPECT DM_VK_PLACE_SHADER_POOLS DM_VK_SHPOOL_LOG DM_VK_TBUF
        DM_VSYNC_HZ DM_WATCH DM_WATCH_STALL DM_WINDOW_SIZE DM_XBOX_LABELS NXIMPORT_THREADS
        NXIMPORT_TMPDIR NX_AES_PORTABLE NX_DEBUG NX_SHA_PORTABLE PN_AMIIBO PN_AUDIO_FOLLOW
        PN_BUILD_ID PN_COMPANION PN_GPU_FLOOR_BEAT PN_GPU_FLOOR_BEAT_MS PN_LOCK_SPIN PN_NET_TRACE
        PN_NEXTENDO_COUNTRY PN_NEXTENDO_NAT PN_NEXTENDO_PID PN_NEXTENDO_PIN PN_NEXTENDO_SERVER PN_NEXTENDO_TOKEN
        PN_ONLINE
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    /// Veredicto en español de una clave, para la fila y el editor.
    /// nil = se aplica al arrancar sin más que decir.
    static func motivoNoHonrado(_ nombre: String) -> String? {
        if clavesInternet.contains(nombre) {
            return "Local solo admite partidas en la red local. "
                + "La app omite esta clave de juego por internet."
        }
        if protegidas.contains(nombre) {
            return "La pone la app (ruta del pack/contenedor): "
                + "tu línea no la pisa, se salta al arrancar."
        }
        if nombre.hasPrefix("PN_ONLINE") || nombre.hasPrefix("PN_NEXTENDO_") {
            return "Clave en línea: solo la pone la app con una "
                + "cuenta Nextendo; de un archivo no se toma."
        }
        if conLector.contains(nombre) { return nil }
        if nombre.hasPrefix("DM_VK_") || nombre.hasPrefix("DMSH_VK_")
            || nombre == "NXHOST_VK_SELFTEST" {
            return "Del backend Vulkan/Android (Turnip): en iPhone el "
                + "motor dibuja con Metal y nadie lee esta clave."
        }
        if nombre.hasPrefix("DM_LSFG") || nombre == "DM_FG_BACKEND" {
            return "Generación de fotogramas con Lossless.dll "
                + "(Android/Windows): en iOS es DM_FRAMEGEN, el "
                + "interruptor «Generación de fotogramas» del juego."
        }
        if nombre.hasPrefix("DMSH_") || nombre.hasPrefix("NXPACK")
            || nombre.hasPrefix("NXIMPORT") || nombre.hasPrefix("DM_SPLIT_")
            || nombre.hasPrefix("DM_REWRITE") || nombre.hasPrefix("DM_OODLE")
            || nombre.hasPrefix("DM_UE_") || nombre.hasPrefix("DM_NRO")
            || nombre.hasPrefix("DM_GAME") || nombre.hasPrefix("DM_PACK")
            || nombre == "DM_CRA_LIB" || nombre == "DM_ZBIC_LIB"
            || nombre == "DM_NUP_FD" || nombre == "DM_NVN_SHDUMP_DIR"
            || nombre == "DM_TABLES_STORE" || nombre == "DM_BUILD_COMMIT"
            || nombre == "DM_IN_PROCESS" || nombre.hasPrefix("DM_TEST_")
            || nombre == "NX_EXIT_RECORD" {
            return "Del packer/construcción (escritorio o Android): "
                + "el motor iOS en marcha no la lee."
        }
        // Sin literal (r195-07.8): el array
        // de once claves se construía y se
        // recorría por llamada (662 al
        // montar honrados, y al abrir el
        // editor). Mismo veredicto.
        switch nombre {
        case "DM_AUDIO_FEED", "DM_AUDIO_STALL_MS",
             "DM_AV1_MC_FAIL", "DM_DAV1D_FRAME_DELAY",
             "DM_DAV1D_THREADS", "DM_DIRTY_BLOCK_AT",
             "DM_DIRTY_BLOCK_KB", "DM_DIRTY_FAULT_RUN_KB",
             "DM_DIRTY_FAULT_SITES", "DM_MOVIE_RGBA_NEON",
             "DM_SPARSE3D_STD":
            return "La lee la pieza Android de esa parte del "
                + "motor; en iPhone entra la pieza Apple "
                + "equivalente, que no lee esta clave."
        default:
            break
        }
        if nombre.hasPrefix("DM_DBFZ_") {
            return "De un mod de juego concreto que en iOS aún no "
                + "se compila como librería aparte."
        }
        if nombre.hasPrefix("DM_MEM_FILEBACK") {
            return "Ahorro de RAM de Android (pools en archivo, "
                + "vka_mem.c): en iOS esa pieza está vacía."
        }
        if nombre == "DM_RES_SCALE" || nombre == "DM_RES_SCALE_POT" {
            return "Escala de resolución de Android (vka_resscale): "
                + "en iOS bajar de 1× es DM_RENDER_SCALE (0,5–1) y "
                + "subir de 1× no tiene lector."
        }
        if nombre == "DM_OVERLAY" {
            return "La lee esta app, no el motor: 0 esconde la "
                + "superposición sobre el juego y 1 la muestra, "
                + "por encima del ajuste «Superposición» "
                + "(también con el ajuste Personalizado)."
        }
        if nombre == "PN_SHADERWATCH" {
            return "Aprender shaders de Android: en iOS la caché "
                + "Metal (DM_MSL_DIR/PSO) no lee esta clave."
        }
        return "Sin lector en el motor iOS compilado: se pasa en "
            + "el env.txt, pero nada la lee en iPhone (en Android "
            + "sí puede tener efecto)."
    }

    /// true si fijarla cambia algo en iPhone (o lo decide la app).
    static func seHonra(_ nombre: String) -> Bool {
        motivoNoHonrado(nombre) == nil || nombre == "DM_OVERLAY"
    }

    /// Honrado alineado con todos (r161-07.2):
    /// cada fila construía el motivo entero
    /// (cadenas, array literal y prefijos)
    /// solo para saber si enseñaba «Sin
    /// efecto en iOS», en cada render.
    static let honrados: [Bool] =
        todos.map { seHonra($0.nombre) }

    /// Opciones de textoValor alineadas
    /// (r162-07.3): cada fila visible (50)
    /// parseaba sus opciones (trozos,
    /// recortes, etiquetaEs) o construía
    /// las del motor (idiomas, fps,
    /// sensibilidad) en cada render y
    /// tecla del buscador, solo para
    /// enseñar la etiqueta del valor
    /// fijado. Son fijas del catálogo.
    private static let opcionesTexto:
        [[InterruptorAvanzado.Opcion]] =
        todos.map {
            $0.opcionesDelMotor ?? $0.opcionesParseadas
        }
    private static let opcionesSonDelMotor: [Bool] =
        todos.map { $0.opcionesDelMotor != nil }
    // Etiqueta por valor, una vez
    // (r172-07.4): textoValor buscaba lineal
    // en las opciones de cada fila visible
    // (50) en cada render y tecla. El
    // primero gana, como first(where:).
    private static let etiquetasTexto:
        [[String: String]] = opcionesTexto.map {
            opciones in
            var salida: [String: String] = [:]
            for opcion in opciones
            where salida[opcion.valor] == nil {
                salida[opcion.valor] = opcion.etiqueta
            }
            return salida
        }

    // Largo mayor de valor con etiqueta
    // por fila (r192-07.6): el
    // diccionario hasheaba entero un
    // valor guardado de megas en cada
    // fila visible y render antes de
    // no encontrarlo. Pasado el mayor
    // valor real de la fila no hay
    // etiqueta, como en la búsqueda.
    private static let largosEtiquetasTexto: [Int] =
        etiquetasTexto.map {
            $0.keys.map { $0.utf8.count }.max() ?? -1
        }

    /// textoValor por posición en el
    /// catálogo, con las opciones ya
    /// parseadas de arriba. Misma
    /// etiqueta y mismo «no válido».
    static func textoValor(indice: Int,
                           valor: String) -> String {
        let interruptor = todos[indice]
        let largoMaximo =
            largosEtiquetasTexto[indice]
        // Etiqueta del valor que sale, no del
        // crudo (r261-07.5): la etiqueta se
        // buscaba con el guardado tal cual y
        // un « 60 »/« 0 » de fps, un « 1 » de
        // toggle o una choice con blanco en
        // los bordes salían como número/clave
        // cruda aunque al env va el valor
        // normalizado que sí tiene etiqueta
        // en español («60 fps», «El del
        // juego», «Encendido»).
        if opcionesSonDelMotor[indice] {
            // Lo que sale, no lo crudo
            // (r255-07.2): un « es_mx » o un
            // « 0,75 » se enseñaban tal cual
            // aunque al env va la etiqueta
            // normalizada / el factor con
            // punto (y aquí, con coma).
            guard let delMotor = valorDelMotor(
                clave: interruptor.nombre,
                valor: valor) else {
                return "\(valor) (no válido)"
            }
            if delMotor.utf8.prefix(largoMaximo + 1)
                .count <= largoMaximo,
               let etiqueta =
                etiquetasTexto[indice][delMotor] {
                return etiqueta
            }
            return interruptor.nombre == "DM_MOTION_SENS"
                ? decimalEnEspanol(delMotor) : delMotor
        }
        // Valor propio con el juicio de la
        // emisión (r255-07.2): r253 dejó de
        // emitir toggle/choice/number fuera
        // de tipo, pero la fila los enseñaba
        // como fijados buenos («2» en un
        // toggle, una choice ajena, un
        // número fuera de rango), sin el
        // «no válido» de las claves del
        // motor. El válido se enseña como
        // sale (recortado; number con coma,
        // r252-07.2).
        guard let valido = valorDeCatalogoValido(
            clave: interruptor.nombre,
            valor: valor) else {
            return "\(valor) (no válido)"
        }
        if valido.utf8.prefix(largoMaximo + 1).count
            <= largoMaximo,
           let etiqueta =
            etiquetasTexto[indice][valido] {
            return etiqueta
        }
        if interruptor.tipo == "toggle" {
            if valido == "1" { return "Encendido" }
            if valido == "0" { return "Apagado" }
        }
        return interruptor.tipo == "number"
            ? decimalEnEspanol(valido) : valido
    }

    // MARK: Ajustes amables → env (settingsEnv del original)
    //
    // En Android GameActivity.settingsEnv traduce los ajustes de
    // la página del juego a líneas DM_* ANTES del env.txt del
    // jugador, que gana si repite clave. Aquí igual: estas líneas
    // van primero y el catálogo/entorno extra las pisan. Solo se
    // emite lo que un lector del motor iOS honra de verdad; lo
    // que no tiene lector en iPhone no se emite fingiendo y se
    // declara en pantalla (menú rápido y audit):
    // escala >1× (DM_RES_SCALE es Android), nitidez (DM_VK_NDSR_
    // SHARP), vecino más cercano, ahorro de RAM (DM_MEM_FILEBACK
    // stub), núcleos rápidos (el host ya pone QoS interactivo,
    // hle_thread.c), dibujos instanciados/pasadas clásicas/
    // pipelines (DM_VK_*), filtro CRT (DM_VK_CRT).
    // `hzPantalla` capa DM_PRESENT_HZ/DM_VSYNC_HZ de un límite
    // 90/120 a lo que la pantalla da, como limitRate del original.

    /// Líneas de fps de un estado de ajustes, tal cual
    /// salen al arrancar. El menú en el juego las reusa
    /// en vivo: aplicar solo DM_FPS_LIMIT dejaba el
    /// present/target/hz del arranque anterior (volver a
    /// «El del juego» en Animal Crossing quitaba el
    /// límite pero dejaba el present a tick de pantalla
    /// sin tope, el fallo que r23 cerró al arrancar).
    static func lineasFps(juego: AjustesJuego,
                          catalogo: JuegoCatalogo?,
                          global: AjustesApp,
                          hzPantalla: Int)
        -> [(clave: String, valor: String)] {
        var lineas: [(clave: String, valor: String)] = []
        func pon(_ clave: String, _ valor: String) {
            lineas.append((clave, valor))
        }
        // Límite de fps: DM_FPS_LIMIT (hle_fpslock.c). Sin
        // elección manda el defecto del perfil (fps_limit,
        // o 60 en los solo-presenta/fps_owned_default, como
        // Prefs.paceCap): en iOS el motor ignora el
        // fps_limit del perfil (solo Android lo aplica) y
        // sin esta línea 111 juegos limitados arrancaban
        // sin su límite y Animal Crossing sin su variante
        // 60 por defecto. El perfil gana al global, como en
        // el original. Sin defecto de perfil ni global no
        // se escribe: manda fps_target de profile.bin o el
        // juego tal cual. 90/120 necesitan present y vsync
        // a ese ritmo, capados a la pantalla.
        let limite = catalogo?.limiteFpsEfectivo(
            eleccion: juego.limiteFps,
            global: global.limiteFpsGlobal)
            ?? juego.limiteFps ?? global.limiteFpsGlobal
        if let limite, limite > 0 {
            // FrameRateCaps.onScreen del original: un 90/120
            // guardado corre a lo que la pantalla da (120 en
            // una de 60 corre a 60); antes DM_FPS_LIMIT salía
            // 120 con present/vsync a 60 y el ritmo interno
            // paceaba contra un límite imposible (r62).
            let limite = limite > 60 && hzPantalla > 0
                ? max(60, min(limite, hzPantalla)) : limite
            pon("DM_FPS_LIMIT", "\(limite)")
            if limite > 60 {
                pon("DM_PRESENT_HZ", "\(limite)")
                pon("DM_VSYNC_HZ", "\(limite)")
            }
            // Solo-presenta: presents al tick de pantalla,
            // como el original (optInPresentRate); sin esto
            // el intervalo del juego paceaba contra el
            // límite y el ritmo salía a saltos.
            if let catalogo, catalogo.fpsSoloPresenta,
               catalogo.fpsLimitePerfil == 0 {
                pon("DM_PRESENT_INTERVAL", "display")
            }
            // Modos nativos sin plan locker: el objetivo del
            // motor sigue al modo (fpsModeTarget), si no el
            // paso interno quedaba al fps_target del perfil
            // contra un límite de otro ritmo.
            if let catalogo, !catalogo.fpsModos.isEmpty,
               !catalogo.tienePlanFpsLocker {
                pon("DM_FPS_TARGET",
                    limite == 120 ? "0"
                        : limite == 30 ? "30" : "60")
            }
        } else if limite == 0, let catalogo,
                  catalogo.esLimitadoPerfil
                    || catalogo.fpsObjetivoPerfil > 0
                    || catalogo.fpsSoloPresenta {
            // «El del juego» efectivo (elección del juego o
            // global, o defecto ownedBefore sin modos) es el
            // Game owned del original: sin límite ni
            // objetivo y presents como el juego los pide.
            // No escribir nada dejaba el present_interval
            // display del perfil sin límite que lo capara, y
            // en un no limitado con fps_target el objetivo
            // del perfil seguía paceando contra el «El del
            // juego» expreso.
            pon("DM_FPS_LIMIT", "0")
            pon("DM_FPS_TARGET", "0")
            pon("DM_PRESENT_INTERVAL", "game")
            pon("DM_PRESENT_HZ", "60")
            pon("DM_VSYNC_HZ", "60")
            pon("DM_FPS_DECOUPLE", "0")
        } else if limite == nil,
                  (catalogo?.fpsObjetivoPerfil ?? 0) == 0 {
            // Juego de objetivo sin elección, sin global
            // y sin fps_target de perfil: el original
            // emite DM_FPS_TARGET=60 (targetDefault);
            // aquí no salía nada y el host quedaba a su
            // defecto sin decirlo (r63). Con fps_target
            // de perfil no se emite: manda el perfil.
            pon("DM_FPS_TARGET", "60")
        }
        return lineas
    }

    static func lineasAjustes(juego: AjustesJuego,
                              catalogo: JuegoCatalogo? = nil,
                              global: AjustesApp,
                              hzPantalla: Int) -> [String] {
        var lineas: [String] = []
        func pon(_ clave: String, _ valor: String) {
            lineas.append("\(clave)=\(valor)")
        }
        // Modo consola (ScreenMode.env): sin línea si
        // el efectivo es el del perfil o el juego es
        // portátil fijo; el defecto always/low_ram sí
        // escribe, y una elección Sobremesa ya no pisa
        // un juego que necesita portátil (r71).
        if let catalogo {
            let modo = catalogo.modoConsolaEfectivo(
                eleccion: juego.modoConsola,
                global: global.modoConsolaGlobalEleccion)
            if modo != catalogo.modoConsolaDelPerfil {
                pon("DM_OPMODE", modo == .sobremesa ? "1" : "0")
            }
        } else if let modo = juego.modoConsola
            ?? global.modoConsolaGlobalEleccion {
            pon("DM_OPMODE", modo == .sobremesa ? "1" : "0")
        }
        // Escala de resolución: bajar es DM_RENDER_SCALE (loader.c,
        // 0,5–1, vistas 3D a esa fracción); 1× no escribe nada y
        // >1× no tiene lector en iOS (declarado en pantalla).
        let escala = EscalaResolucion.ajustada(
            juego.escalaResolucion ?? global.escalaResolucionGlobal)
        if escala < 1 {
            pon("DM_RENDER_SCALE",
                formatoJava(max(0.5, escala), 2,
                            coma: false))
        }
        // Reescalador: MetalFX es DM_PRESENT_UPSCALE (present) y
        // DM_UPSCALER (sustituye el upscaler propio del juego si
        // su mapa de shaders lo trae); Nativo/Bilineal dejan el
        // present bilineal del motor y el upscaler del juego.
        switch juego.reescalador ?? global.reescaladorGlobal {
        case .metalFX:
            pon("DM_PRESENT_UPSCALE", "metalfx")
            pon("DM_UPSCALER", "metalfx")
        case .nativo, .bilineal, .vecino:
            pon("DM_PRESENT_UPSCALE", "off")
            pon("DM_UPSCALER", "game")
        }
        // Relación de aspecto: la honran los juegos con
        // aspect_plan en su perfil (loader.c asp_shape, que
        // lee DM_ASPECT_PLAN: sin emitirlo la forma elegida
        // no hacía nada en los 39 juegos con plan), los de
        // cámara del host (filas aspect) y la variante
        // nativa; para el resto la línea queda sin efecto,
        // como en el original sin variante. Solo una forma
        // de las ofrecidas: una guardada fuera de la lista
        // no se emite a ciegas con su plan.
        let aspecto = catalogo?.relacionAspectoValida(
            juego.relacionAspecto)
            ?? juego.relacionAspecto.flatMap {
                ["16:9", "4:3", "21:9"].contains($0) ? $0 : nil
            }
        // «screen» sale como la forma real de la ventana
        // (ScreenShape.ratio); cerca de 16:9 no sale nada
        // y el juego queda tal cual, como el original (r62).
        let aspectoReal = aspecto == "screen"
            ? JuegoCatalogo.formaPantalla() : aspecto
        if let aspectoReal {
            pon("DM_VK_PICTURE_ASPECT", aspectoReal)
        }
        // El plan viaja siempre que el perfil lo trae,
        // como el original: sin elección, con 16:9 o con
        // una forma manual en env.txt (que gana después)
        // antes no salía y la forma manual no actuaba
        // en los juegos con plan (r63).
        if let plan = catalogo?.planAspecto, !plan.isEmpty {
            pon("DM_ASPECT_PLAN", plan)
        }
        for (clave, valor) in lineasFps(juego: juego,
                                        catalogo: catalogo,
                                        global: global,
                                        hzPantalla: hzPantalla) {
            pon(clave, valor)
        }
        if juego.mantener60 { pon("DM_FPS_HOLD60", "1") }
        // Velocidad completa apagada = sin desacoplar la velocidad
        // del intervalo de present (DM_FPS_DECOUPLE, defecto 1).
        if !juego.velocidadCompleta { pon("DM_FPS_DECOUPLE", "0") }
        // Resolución dinámica: solo actúa en juegos con filas
        // drs_floor verificadas (hle_fpslock.c); en el resto la
        // línea no cambia nada.
        let dinamica = juego.resolucionDinamica
            ?? global.resolucionDinamicaGlobal
        pon("DM_DYNAMIC_RESOLUTION", dinamica ? "1" : "0")
        // Generación de fotogramas de Metal (nvn_fg.inc): fotograma
        // intermedio en juegos a 30 fps; sin Lossless.dll. La
        // elección del juego manda sobre la global, también para
        // apagarla en un juego con el global encendido.
        if juego.generacionFotogramasEleccion
            ?? global.generacionFotogramasGlobal {
            pon("DM_FRAMEGEN", "1")
        }
        // Temporización de GPU (nvn_mtl.m): la elección de
        // este juego, por segmento o por envío; sin elección
        // no se escribe y manda el perfil, como Prefs.gpuTs.
        if let ts = juego.temporizacionGPUEleccion {
            pon("DM_NVN_GPU_TS", ts)
        }
        // Vibración y sensibilidad de movimiento (hle_hid.c,
        // haptics_apple.m; ambas también en vivo).
        pon("DM_RUMBLE", juego.vibracion ? "1" : "0")
        // Etiquetas Xbox: fila eliminada upstream; un valor
        // guardado antiguo ya no se emite (paridad 100p).
        pon("DM_MOTION_SENS",
            formatoJava(juego.sensibilidadMovimiento, 2,
                        coma: false))
        // Idioma (GameLanguage del original): la elección del
        // juego, si la hay, manda sobre la de la consola;
        // «Idioma del teléfono» se mapea al código de consola
        // más cercano y, si la consola no tiene ese idioma, no
        // se escribe nada y el host da en-US (hle_oe.c). Una
        // línea DM_LANG del jugador va después y gana.
        if let codigo = codigoIdioma(juego.idiomaJuego
                                     ?? global.idiomaConsola) {
            pon("DM_LANG", codigo)
        }
        // Hora del día: no va aquí. La fecha concreta global la
        // emite LineasArranqueParidad (DM_TIME, TimeOfDay del
        // original) antes de las líneas del jugador; los presets
        // de la versión anterior se descartan al leer el estado.
        // Overlay: DM_OVERLAY lo lee esta app al presentar la
        // ventana (0 lo esconde aunque el ajuste lo muestre;
        // Personalizado también lo muestra). «Mostrar fps»
        // solo apaga la línea de fps de la píldora, como la
        // línea fps del original: no apaga la píldora entera
        // ni enciende el contador propio del front
        // (DM_SHOW_FPS queda apagado para no duplicarla, salvo
        // que el jugador lo encienda en el catálogo/entorno
        // extra, que van después).
        pon("DM_OVERLAY", global.overlay == "Apagado" ? "0" : "1")
        pon("DM_SHOW_FPS", "0")
        // Tamaño/posición de imagen: viewport personalizado del
        // front (DmLayout.h, escala 0,6–1, Y -1 arriba/1 abajo).
        // El tamaño va en los pasos del original (50–100 % de
        // 5 en 5, PictureFit); por debajo del 60 % el front lo
        // deja en 60 %, y la fila lo declara. La forma
        // Estirar/Rellenar no tiene lector en iOS: Rellenar
        // además solo existe en juegos con plan de aspecto.
        // Display por juego (PictureFit): su elección o el
        // Predeterminado global de Ajustes › Pantallas.
        let tamanoImagen = TamanoImagen.normalizado(
            juego.tamanoPantallaEleccion ?? global.tamanoPantalla)
        let posicionImagen = juego.posicionPantallaEleccion
            ?? global.posicionPantalla
        if tamanoImagen < 1 || posicionImagen != "Centro" {
            pon("DM_VIEWPORT_CUSTOM", "1")
            pon("DM_VIEWPORT_SCALE",
                formatoJava(max(0.6, tamanoImagen), 2,
                            coma: false))
            pon("DM_VIEWPORT_Y", posicionImagen == "Arriba"
                ? "-1" : posicionImagen == "Abajo" ? "1" : "0")
        }
        return lineas
    }

    /// Códigos de consola del original (`GameLanguage.CODES`).
    private static let codigosIdioma: Set<String> = [
        "en-US", "en-GB", "ja", "fr", "fr-CA", "de", "it", "es",
        "es-419", "nl", "pt", "pt-BR", "ru", "ko", "zh-Hans",
        "zh-Hant", "pl", "th",
    ]

    /// Etiqueta de «Idioma del teléfono» con el idioma ya
    /// resuelto, como `GameLanguage.label` del original: sin
    /// él no se sabía si el juego saldría en español o en
    /// inglés por no ser idioma de consola (r62).
    // Cacheada por etiqueta del
    // sistema (r191-07.7): cada render
    // de Idioma (Ajustes, página del
    // juego y buscador) releía
    // preferredLanguages y repartía y
    // bajaba la etiqueta. Si el
    // idioma del teléfono cambia, la
    // etiqueta leída ya no casa y se
    // remonta. Misma etiqueta.
    private static let cerrojoEtiquetaTelefono =
        NSLock()
    nonisolated(unsafe) private static var
        etiquetaTelefonoCacheada:
            (etiqueta: String, texto: String)?
    static var etiquetaTelefono: String {
        // r240 (r238 01-4): iOS da una lista ordenada; si la
        // primera no es de consola (catalan) y la segunda si
        // (espanol), manda la primera que la consola tiene,
        // como hace el sistema al elegir idioma de una app.
        // r245 (01-4): la clave de cache era solo la lista,
        // pero si ninguna preferencia es de consola el texto
        // sale de Locale.current: ese tambien va en la clave
        // o un cambio suyo sin tocar la lista servia el
        // texto viejo. Misma etiqueta enseñada.
        let preferencias = Locale.preferredLanguages
        let etiqueta = preferencias.joined(separator: "|")
            + "|" + Locale.current.identifier
        cerrojoEtiquetaTelefono.lock()
        let cacheada = etiquetaTelefonoCacheada
        cerrojoEtiquetaTelefono.unlock()
        if let cacheada,
           cacheada.etiqueta == etiqueta {
            return cacheada.texto
        }
        let texto: String
        if let codigo = preferencias.lazy
            .compactMap(codigoTelefono).first
            ?? codigoTelefono(Locale.current.identifier) {
            texto = "Idioma del teléfono · "
                + IdiomasConsola.nombre(codigo)
        } else {
            texto = "Idioma del teléfono · no es de consola, "
                + "Inglés (EE. UU.)"
        }
        cerrojoEtiquetaTelefono.lock()
        etiquetaTelefonoCacheada = (etiqueta, texto)
        cerrojoEtiquetaTelefono.unlock()
        return texto
    }

    /// Código de consola de una elección guardada: un código tal
    /// cual, un nombre de la versión anterior, o «Idioma del
    /// teléfono» mapeado como `GameLanguage.code`. nil = no se
    /// escribe DM_LANG (el host da en-US).
    private static func codigoIdioma(_ eleccion: String) -> String? {
        // Tope antes de hashear
        // (r191-07.10): una elección
        // guardada de megas se hasheaba
        // entera en el Set y otra vez en
        // el switch, en cada arranque y
        // etiqueta. La válida más larga
        // («Español (Latinoamérica)»)
        // mide 24 bytes. Mismo código.
        guard eleccion.utf8.prefix(33).count <= 32
        else { return nil }
        if codigosIdioma.contains(eleccion) { return eleccion }
        switch eleccion {
        case "Español": return "es"
        case "Español (Latinoamérica)": return "es-419"
        case "Inglés": return "en-US"
        case "Francés": return "fr"
        case "Alemán": return "de"
        case "Italiano": return "it"
        case "Portugués": return "pt"
        case "Japonés": return "ja"
        case "Idioma del teléfono", "El de la consola":
            // r240 (r238 01-4/01-5): primera preferencia que la
            // consola tiene, y se escribe su etiqueta entera
            // (en-AU, zh-CN): dm_lang_code la mapea al mismo
            // codigo de antes (en-GB, zh-Hans) y GetRegionCode
            // ya puede leer la region real de la etiqueta
            // (Australia/China) en vez de deducirla del codigo.
            for etiqueta in Locale.preferredLanguages
            where codigoTelefono(etiqueta) != nil {
                return etiquetaEmitible(etiqueta)
            }
            let actual = Locale.current.identifier
            return codigoTelefono(actual) != nil
                ? etiquetaEmitible(actual) : nil
        default:
            return nil
        }
    }

    /// Etiqueta del teléfono lista para emitir
    /// (r255-07.1): r252-07.4 cortó la cola
    /// «@…» y la extensión al parsear, pero la
    /// emisión seguía escribiendo la etiqueta
    /// cruda («es_MX@calendar=…» de
    /// Locale.current, «es-ES-u-nu-latn» de las
    /// preferencias) y el lector recibía eso,
    /// no la región limpia que el parseo sí
    /// veía. Se emite idioma/escritura/región
    /// en caja BCP-47, como el DM_LANG manual
    /// de r252-07.1; la región real se conserva.
    private static func etiquetaEmitible(
        _ etiqueta: String) -> String {
        var partes: [String] = []
        for parteCruda in etiqueta.split(
            whereSeparator: { $0 == "-" || $0 == "_" }) {
            let parte = parteCruda.split(separator: "@")
                .first ?? ""
            if parte.count == 1 { break }
            if !parte.isEmpty {
                partes.append(String(parte))
            }
        }
        return partes.enumerated().map { indice, parte in
            if indice == 0 { return parte.lowercased() }
            if parte.utf8.count == 4 {
                return parte.prefix(1).uppercased()
                    + parte.dropFirst().lowercased()
            }
            if parte.utf8.count == 2 {
                return parte.uppercased()
            }
            return parte.lowercased()
        }.joined(separator: "-")
    }

    /// `GameLanguage.code` del original, tal cual: de una
    /// etiqueta BCP-47 (fr-FR, zh-Hant-TW) al código de consola,
    /// o nil si la consola no tiene ese idioma.
    private static func codigoTelefono(_ etiqueta: String) -> String? {
        // Por trozos (r164-07.8): reemplazar
        // «_» copiaba la etiqueta y el map
        // cada parte, y lowercased bajaba
        // también las partes que ni son
        // escritura ni región. Partir por
        // «-» o «_» da las mismas partes que
        // reemplazar y partir por «-».
        let partes = etiqueta.split(
            whereSeparator: { $0 == "-" || $0 == "_" })
        guard let primera = partes.first else { return nil }
        // Sin la cola «@…» de Locale.current
        // (r252-07.4): con calendario budista u
        // otra palabra clave el identificador es
        // «es_MX@calendar=buddhist» y la parte
        // «MX@calendar=buddhist» no mide 2 ni 3,
        // así que la región se perdía y un
        // teléfono en español de México caía a
        // «es» (España) y uno en inglés británico
        // a «en-US». La cola no es idioma ni
        // región: se corta en cada parte.
        let idioma = primera.split(separator: "@")
            .first?.lowercased() ?? ""
        var escritura = ""
        var region = ""
        for parteCruda in partes.dropFirst() {
            let parte = parteCruda.split(separator: "@")
                .first ?? ""
            // Extensión BCP-47 (r252-07.4): tras el
            // singleton («u», «t», «x») ya no hay
            // escritura ni región, y su valor de
            // dos letras («es-ES-u-nu-latn» trae
            // «nu») se tomaba por región y mandaba
            // el español de España a Latinoamérica.
            if parte.count == 1 { break }
            if parte.count == 4 && escritura.isEmpty && region.isEmpty {
                escritura = parte.lowercased()
            } else if (parte.count == 2 || parte.count == 3)
                        && region.isEmpty {
                region = parte.lowercased()
            }
        }
        switch idioma {
        case "ja": return "ja"
        case "en":
            return region.isEmpty || region == "us" || region == "ca"
                || region == "ph" ? "en-US" : "en-GB"
        case "fr": return region == "ca" ? "fr-CA" : "fr"
        case "de": return "de"
        case "it": return "it"
        case "es":
            return region.isEmpty || region == "es" ? "es" : "es-419"
        case "nl": return "nl"
        case "pt": return region == "br" ? "pt-BR" : "pt"
        case "ru": return "ru"
        case "ko": return "ko"
        case "pl": return "pl"
        case "th": return "th"
        case "zh":
            return escritura == "hant"
                || (escritura.isEmpty
                    && (region == "tw" || region == "hk" || region == "mo"))
                ? "zh-Hant" : "zh-Hans"
        default: return nil
        }
    }

    /// env completo de arranque: ajustes amables primero,
    /// líneas de paridad (DM_TIME, DM_VK_CRT, DM_DRS),
    /// luego PN_AMIIBO, catálogo global+juego, env.txt,
    /// entorno extra y el env del juego (lo último gana,
    /// como settingsEnv + líneas del jugador en el
    /// original). Sin las de paridad esta vía perdía la
    /// hora, el CRT y la resolución dinámica que las
    /// vías reales de Vistas/PaginaJuego sí anteponen
    /// (r30).
    static func envArranque(juego: JuegoBiblioteca, global: AjustesApp,
                            hzPantalla: Int) -> String {
        // Unión sin concatenar los arrays
        // (r167-07.10): la suma copiaba las
        // dos listas de líneas antes del
        // joined en cada arranque. Mismo
        // texto, línea a línea con su \n
        // entre ellas (también si una línea
        // es vacía: manda la bandera, no si
        // lo acumulado está vacío).
        var ajustes = ""
        var primeraLinea = true
        for linea in lineasAjustes(
            juego: juego.ajustes,
            catalogo: juego.catalogo,
            global: global, hzPantalla: hzPantalla) {
            if !primeraLinea { ajustes += "\n" }
            primeraLinea = false
            ajustes += linea
        }
        for linea in LineasArranqueParidad.lineas(
            juego: juego.ajustes, global: global) {
            if !primeraLinea { ajustes += "\n" }
            primeraLinea = false
            ajustes += linea
        }
        let resto = fusionando(
            entornoExtra: juego.ajustes.entornoExtra,
            sobre: envTxt(global: global.interruptoresGlobales,
                          juego: juego.ajustes.interruptores),
            amiibo: juego.ajustes.amiiboEfectivo(global: global.amiiboGlobal),
            titleID: juego.catalogo.titleID)
        return ajustes.isEmpty ? resto : ajustes + "\n" + resto
    }
}

/// Editor de interruptores avanzados, global o por juego, como el original:
/// buscador por nombre llano o por nombre DM_, valor «Auto» por defecto,
/// grupos Experimental (advanced) y Desarrollador tras su interruptor,
/// Restablecer todo. Lo fijado forma el env.txt que al jugar se aplica
/// al motor antes de la precarga (ArranqueHost); las claves sin lector
/// en iPhone se marcan «Sin efecto en iOS» con el motivo exacto.
struct InterruptoresView: View {
    @EnvironmentObject var tienda: Tienda // r265-07.3
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.3
    // Claves que no salen al compartir env.txt,
    // una vez (r163-07.10).
    private static let clavesNoCompartidas: Set<String> = [
        "DM_UID", "DM_USER", "DM_USERS",
        "DM_COOP_JOIN", "DM_COOP_ROOM", "DM_COOP_RELAY",
        // r248 (05-1/06-2): rutas y nombres de
        // mods/trucos, huella de mods, carpeta de nube
        // elegida y rutas de datos del jugador salían
        // en el env.txt compartido; la redacción del
        // registro (PuenteMotor) ya las oculta y esta
        // hoja promete lo mismo («sin tu ID ni tu
        // nombre»). DM_AOC_OVERLAY_<n> va por prefijo
        // en el filtro.
        "DM_CHEATS", "DM_CHEATS_ON", "DM_MOD_LIBS",
        "DM_ROMFS_OVERLAY", "DM_SDCARD_OVERLAY",
        "DM_COOP_MODS", "DM_SAVE_SYNC", "DM_MII_DB",
        // r250 (05-2): gemela de los overlay en
        // emitir() (rutas escenificadas con nombre
        // de mod); fuera de la lista r248 salía en
        // el env.txt compartido.
        "DM_EXEFS_PATCHES",
        "DM_USER_IMAGES",
        // r254 (05-1/05-4/06-1): claves de ruta que
        // salían en el env.txt compartido si el
        // jugador las fijó: sdcard de mods, álbum,
        // fuentes, RomFS/DLC/claves y las protegidas
        // del launcher (partida, raíz, temp, perfil,
        // HOME/TMPDIR). La redacción del registro
        // (PuenteMotor) oculta las mismas;
        // DM_ROMFS_PROGRAM_<n> va por prefijo en el
        // filtro, como DM_AOC_OVERLAY_<n>.
        "DM_SDCARD", "DM_ALBUM_DIR", "DM_FONT_DIR",
        "DM_ROMFS", "DM_AOC_DIR", "DM_NX_KEYS",
        "DM_SAVE", "DM_ROOT", "DM_TEMP",
        "DM_PROFILE_PATH", "DM_PROFILE_SEED",
        "DM_PROFILE_PAIRS", "DM_PROFILE_PROGRAMS",
        "DM_PROFILE_MANIFEST", "DM_MSL_DIR",
        "DM_NVN_SHMAP", "PN_SPV_DIR",
        "DM_GUEST_VULKAN", "HOME", "TMPDIR",
        // r255 (05-1/06-1): las mismas gemelas de
        // ruta que la redacción del registro
        // (PuenteMotor) ahora oculta, y
        // DM_SW2_HOST/DM_LAN_PEERS, que el registro
        // ya ocultaba (r200) pero esta lista no:
        // la MAC Bluetooth del anfitrión y las IP
        // de los peers salían en el env.txt
        // compartido si el jugador las fijó.
        "DM_SHARED_FONT", "DM_SHARED_FONT_EXT",
        "DM_PROGRAMS", "DM_MII_MODEL",
        "DM_LAUNCH_PARAM", "DM_AUDIO_DUMP",
        "DM_OPUS_DUMP", "DM_GLSLC_CAPTURE",
        "DM_SW2_HOST", "DM_LAN_PEERS",
        // r261 (05-2/05-3): las mismas gemelas de
        // ruta y de valor libre/anidado que la
        // redacción del registro (PuenteMotor)
        // ahora oculta: salían en el env.txt
        // compartido si el jugador las fijó, y
        // DM_GAME_ENV podía llevar un DM_UID
        // anidado que el filtro por clave
        // superior no veía.
        "DM_FSLOG", "DM_REC", "DM_PROBE_DUMP",
        "DM_GL_CAPTURE", "DM_GL_CAPTURE_COMPILER",
        "DM_GL_CAPTURE_PYTHON", "DM_NVN_CAPTURE",
        "NXIMPORT_TMPDIR", "DM_GAME_ENV",
        "DM_GAME_ARGS_ADD", "DM_CTRL_PROMPT_TEXT",
        // r264 (05-1/05-2/05-3): las mismas claves
        // de ruta/spec/guion que la redaccion del
        // registro (PuenteMotor) ahora oculta:
        // salian en el env.txt compartido si el
        // jugador las fijo.
        "DM_VK_CAPTURE", "DM_NVN_TSV",
        "DM_NVN_VSDUMP", "DM_NSP_ROMFS",
        "DM_ROMFS_SUBST", "DM_KEYS", "DM_CTL",
        // r265 (05-1): las mismas de texto/ruta/
        // nombre que la redaccion del registro
        // (PuenteMotor) ahora oculta: el texto
        // del teclado, la ruta de traspaso, el
        // nombre del dispositivo de audio y la
        // spec con archivo salian en el env.txt
        // compartido si el jugador las fijo.
        "DM_KBD", "DM_EXEC_OUT",
        "DM_AUDIO_DEVICE", "PNRT_FAKE_TEXTURE",
        // r270 (05-1, restaurado en el cierre
        // desde la copia r269): rutas de
        // construccion/librerias gemelas de los
        // dump y de memoria/regiones/hilos.
        "DM_NVN_SHDUMP_DIR", "DM_TABLES_STORE",
        "DM_CRA_LIB", "DM_ZBIC_LIB", "DM_MEMSTAT", "DM_PROBE_HEAPNAME", // r274 (10-1)
        "DM_REGIONS", "DM_THRCPU",
        // r296 (02-2): las mismas guion/spec/
        // mapa/fecha que la redaccion del
        // registro (PuenteMotor) ahora oculta:
        // salian en el env.txt compartido si
        // el jugador las fijo.
        "DM_OE_SCRIPT", "DM_ASPECT_PLAN",
        "DM_FPSLOCKER_PLAN", "DM_OPTION_PATCHES",
        "DM_PAD_MAP", "DM_SW2_MAP", "DM_TIME",
        "DM_FIXED_TIME",
    ]
    let titulo: String
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r255-07.5
    @Binding var valores: [String: String]
    var mostrarDesarrollador: Bool = false
    /// true en Ajustes globales: los de ámbito solo-por-juego
    /// (`scope=game`) no existen fuera de un juego y no salen.
    var esGlobal: Bool = false
    @State private var busqueda = ""
    @State private var editando: InterruptorAvanzado?
    @State private var exportandoEnv = false
    @State private var confirmarRestablecer = false
    /// Foco VoiceOver de Avanzado
    /// (r251-07.4): «Limpiar búsqueda»
    /// desaparece al tocarlo y
    /// «Restablecer todo» se va con
    /// sus botones al confirmar; el
    /// foco va a «Fijados», que queda
    /// siempre arriba, sin abrir el
    /// teclado del buscador.
    @AccessibilityFocusState
    private var focoVozAvanzado: String?

    /// Grupos enseñados por índice en el
    /// catálogo, enseñados y total: el corte
    /// en 50 era mudo (r94) y una búsqueda
    /// ancha parecía no tener la fila buscada.
    // Por índices en una pasada (r161-07.2):
    // el filter copiaba las 662 filas y el
    // reparto en grupos las copiaba otra
    // vez en cada render y tecla, y cada
    // fila hasheaba su nombre en el
    // diccionario de búsqueda. Mismas
    // filas, orden, corte y total.
    private var visibles: (grupos: [[Int]],
                           ensenados: Int,
                           total: Int) {
        // AdvancedTable.visible: trim() de Java, palabras
        // por \s ASCII y cada palabra en el hay (aquí
        // plegado, por el español), no la frase entera;
        // un NBSP entre palabras no parte allí y aquí
        // partía con .whitespaces/isWhitespace. Nombre
        // exacto encuentra su fila developer sin el
        // interruptor, y la búsqueda para en 50
        // (SEARCH_MAX) (r58).
        // Sin bajar lo ya bajo (r175-07.10):
        // lowercased copiaba la consulta ASCII
        // ya en minúsculas, que es lo normal,
        // en cada render y tecla; igual el
        // texto de Biblioteca. Mismo q.
        let recortadaQ = ModKits.recortarJava(
            consultaAcotada(busqueda))
        let q = recortadaQ.utf8.allSatisfy({
                $0 < 128 && !(65...90).contains($0)
            }) ? recortadaQ : recortadaQ.lowercased()
        // ASCII sin folding y sin repetidas
        // (r167-07.9): cada palabra se
        // plegaba con ICU por tecla, también
        // las ASCII ya en minúsculas (q viene
        // bajada: su folding es ella misma) y
        // las repetidas («a a a…» de la
        // consulta acotada), y allSatisfy
        // buscaba cada repetida en las 662
        // filas. Mismo veredicto: contiene
        // todas las únicas = contiene todas.
        // Dedup sobre el trozo ASCII
        // (r199-07.8): compactMap copiaba
        // cada trozo a String antes de
        // saber si era repetida, por tecla;
        // la ASCII ya es su plegada y solo
        // se copia la que entra. Fuera de
        // ASCII manda el folding de siempre.
        var palabrasSinOrdenar: [String] = []
        for trozo in q.split(whereSeparator: {
            // Separador por switch (r175-07.10):
            // contains recorría la cadena de
            // separadores por carácter.
            switch $0 {
            case " ", "\t", "\n", "\u{B}", "\u{C}", "\r":
                return true
            default:
                return false
            }
        }) {
            if trozo.utf8.allSatisfy({ $0 < 128 }) {
                // Ya vista sin copiarla: las
                // únicas son como mucho las de
                // la consulta acotada y la
                // comparación para en el primer
                // byte distinto, también contra
                // una plegada no ASCII igual.
                var yaVista = false
                for indiceVista
                    in palabrasSinOrdenar.indices
                where palabrasSinOrdenar[
                        indiceVista][...] == trozo {
                    yaVista = true
                    break
                }
                if !yaVista {
                    palabrasSinOrdenar.append(
                        String(trozo))
                }
            } else {
                let plegada = CatalogoInterruptores
                    .plegadoBusqueda(String(trozo))
                if !palabrasSinOrdenar.contains(
                        plegada) {
                    palabrasSinOrdenar.append(plegada)
                }
            }
        }
        // Largas primero (r170-07.10):
        // allSatisfy buscaba las palabras en
        // orden de consulta en las 662 filas
        // por tecla, y una corta común («de»)
        // casaba en casi todas antes de que
        // la larga que descarta se mirara.
        // Contiene todas es el mismo
        // veredicto en cualquier orden.
        // Largos una vez (r173-07.6): el
        // comparador recontaba los bytes de
        // las dos palabras en cada
        // comparacion por tecla. Mismo
        // orden, empates incluidos (sorted
        // es estable en las dos pasadas).
        // Sin ordenar cero/una (r174-07.7):
        // map/sorted/map asignaban tres
        // arrays en cada render y tecla
        // también sin búsqueda o con una
        // sola palabra, que es lo normal.
        // Mismo orden.
        // Orden en el sitio (r198-07.8):
        // map/sorted/map asignaban tres
        // arrays por tecla con varias
        // palabras; los pares se ordenan
        // donde están. Mismo orden.
        let palabras: [String]
        if palabrasSinOrdenar.count > 1 {
            var pares = palabrasSinOrdenar.map {
                (largo: $0.utf8.count, palabra: $0)
            }
            pares.sort { $0.largo > $1.largo }
            palabras = pares.map { $0.palabra }
        } else {
            palabras = palabrasSinOrdenar
        }
        // Patrones KMP una vez por tecla
        // (r198-07.7): hay.contains por
        // palabra y fila (662) buscaba
        // por grafemas y reescaneaba en
        // el peor caso; con palabra e
        // hay ASCII el KMP de bytes da
        // el mismo veredicto. Patrón
        // vacío = palabra no ASCII, y
        // manda el contains de siempre.
        var patrones: [(palabra: String,
                        patron: [UInt8],
                        fallo: [Int])] = []
        patrones.reserveCapacity(palabras.count)
        // Por índices (r203-07.6): el for
        // copiaba cada palabra por tecla
        // para montar su patrón; la copia
        // solo entra en el patrón.
        for indicePalabra in palabras.indices {
            if palabras[indicePalabra].utf8
                .allSatisfy({ $0 < 128 }) {
                let patron = Array(
                    palabras[indicePalabra].utf8)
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
                patrones.append((palabras[indicePalabra],
                                 patron, fallo))
            } else {
                patrones.append((palabras[indicePalabra],
                                 [], []))
            }
        }
        func contieneBytes(
            _ hay: String, _ patron: [UInt8],
            _ fallo: [Int]) -> Bool {
            if patron.isEmpty { return true }
            var estado = 0
            for byte in hay.utf8 {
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
        var grupos: [[Int]] = [[], [], []]
        var total = 0
        var ensenados = 0
        // Por indices (r172-07.3): enumerated
        // copiaba cada fila (662) por render
        // y tecla para no leerla ya.
        for indice in CatalogoInterruptores
            .todos.indices {
            // Juicio fijo ya hecho (r172-07.3):
            // internal y PN_*/NX fuera del
            // editor, como en el original.
            let juicio = CatalogoInterruptores
                .juicioVisible[indice]
            if juicio.excluido { continue }
            if esGlobal && juicio.esJuego {
                continue
            }
            if juicio.esDesarrollador
                && !mostrarDesarrollador
                && (q.isEmpty
                    || q != CatalogoInterruptores
                        .nombresMinusculas[indice]) {
                continue
            }
            if !patrones.isEmpty {
                let hay = CatalogoInterruptores
                    .busquedaPlana[indice]
                let hayASCII = CatalogoInterruptores
                    .busquedaPlanaASCII[indice]
                // Por índices (r203-07.7):
                // allSatisfy copiaba cada tupla
                // palabra/patrón/fallo por fila
                // (662) y tecla para juzgarla.
                var casa = true
                for indicePatron in patrones.indices
                where !(hayASCII
                        && !patrones[indicePatron]
                            .patron.isEmpty
                    ? contieneBytes(
                        hay,
                        patrones[indicePatron].patron,
                        patrones[indicePatron].fallo)
                    : hay.contains(
                        patrones[indicePatron]
                            .palabra)) {
                    casa = false
                    break
                }
                if !casa { continue }
            }
            total += 1
            // Sin búsqueda se enseñan todas;
            // con ella, las 50 primeras, como
            // el prefix de antes.
            if palabras.isEmpty || ensenados < 50 {
                ensenados += 1
                if juicio.grupo >= 0 {
                    grupos[juicio.grupo]
                        .append(indice)
                }
            }
        }
        return (grupos, ensenados, total)
    }

    private static let niveles = ["friendly",
                                  "advanced",
                                  "developer"]

    var body: some View {
        let resultado = visibles
        let grupos = resultado.grupos
        return List {
            Section {
                Text("Valor «Auto» por defecto: no se escribe nada y decide la app o el perfil del juego. Lo que fijes forma el env.txt y al jugar se aplica al motor antes de que cargue (la última línea gana; después van tu env.txt de Documents/Peanuts, el entorno extra del juego y env-<ID del juego>.txt). Las claves PN_ y NX las pone la app y no se editan aquí. Las marcadas «Sin efecto en iOS» se pasan igual, pero en iPhone nadie las lee: toca una para ver el motivo.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                LabeledContent("Fijados", value: "\(CatalogoInterruptores.cuentaQueSalen(valores, esGlobal: esGlobal))")
                    .accessibilityFocused(
                        $focoVozAvanzado,
                        equals: "fijados")
                LabeledContent("Motor", value: PuenteMotor.estadoTexto)
                if !valores.isEmpty {
                    // Bajo demanda: envTxt de miles de valores
                    // (hasta ~16 MB con los topes) se construía
                    // entero en cada render y cada tecla.
                    Button {
                        exportandoEnv = true
                    } label: {
                        Label("Compartir env.txt",
                              systemImage: "square.and.arrow.up")
                    }
                    // AdvancedPage del original confirma
                    // (confirmDanger): aquí un toque borraba
                    // todos los interruptores fijados, global
                    // o de este juego, sin vuelta atrás.
                    Button("Restablecer todo", role: .destructive) {
                        confirmarRestablecer = true
                    }
                    .confirmationDialog(
                        "¿Restablecer todo?",
                        isPresented: $confirmarRestablecer,
                        titleVisibility: .visible) {
                        Button("Seguir sin restablecer",
                               role: .cancel) {}
                        Button("Restablecer todo",
                               role: .destructive) {
                            valores = [:]
                            focoVozAvanzado = "fijados"
                        }
                    } message: {
                        // También caen las claves sin fila
                        // (protegidas o fuera de catálogo que
                        // vinieran en el estado): el texto de
                        // antes solo hablaba de las filas de
                        // Avanzado y «Fijados» las cuenta
                        // todas (r35).
                        Text(esGlobal
                             ? "Cada fila que fijaste en Avanzado vuelve a Auto, para todos los juegos, y también se quitan las claves fijadas que no tienen fila."
                             : "Cada fila que fijaste para este juego vuelve a Auto, y también se quitan las claves fijadas que no tienen fila.")
                    }
                }
            }
            ForEach(0..<3, id: \.self) { indiceNivel in
                let nivel = Self.niveles[indiceNivel]
                let grupo = grupos[indiceNivel]
                if !grupo.isEmpty {
                    Section(nivel == "developer" ? "Desarrollador"
                            : nivel == "advanced" ? "Experimental" : "Principales") {
                        ForEach(grupo, id: \.self) { indice in
                            let i = CatalogoInterruptores
                                .todos[indice]
                            Button { editando = i } label: {
                                // En columna en
                                // tamaños accesibles
                                // (r255-07.5): título
                                // y valor en fila se
                                // repartían el ancho
                                // y ambos partían su
                                // texto, como las
                                // etiquetas de
                                // r254-07.5.
                                let disposicionFila =
                                    tamanoTexto
                                        .isAccessibilitySize
                                    ? AnyLayout(
                                        VStackLayout(
                                            alignment:
                                                .leading,
                                            spacing: 4))
                                    : AnyLayout(
                                        HStackLayout())
                                disposicionFila {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(CatalogoInterruptores.titulos[indice]).foregroundStyle(tema.texto) // r265-07.3
                                        Text("\(i.nombre) · \(CatalogoInterruptores.areasEs[indice])")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(tema.texto2) // r265-07.3
                                        if !CatalogoInterruptores
                                            .honrados[indice] {
                                            Text("Sin efecto en iOS")
                                                .font(.caption2)
                                                .foregroundStyle(TemaPeanuts.aviso)
                                        }
                                    }
                                    if !tamanoTexto
                                        .isAccessibilitySize {
                                        Spacer()
                                    }
                                    // Valor una vez (r160-07.4):
                                    // dos hash del nombre por
                                    // fila y render.
                                    let fijado = valores[i.nombre]
                                    Text(fijado.map {
                                            CatalogoInterruptores
                                                .textoValor(
                                                    indice: indice,
                                                    valor: $0)
                                        } ?? "Auto")
                                        .foregroundStyle(fijado == nil
                                                         ? tema.texto2 : tema.texto) // r265-07.3
                                        .font(.callout)
                                }
                            }
                        }
                    }
                }
            }
            if resultado.total > resultado.ensenados {
                Text("Se enseñan los \(resultado.ensenados) primeros de \(resultado.total): afina la búsqueda para ver el resto.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
            }
            if resultado.total == 0 {
                Text("Sin resultados. Los de desarrollador se muestran con «Mostrar opciones de desarrollador» en Ajustes › Desarrollador.")
                    .foregroundStyle(tema.texto2) // r265-07.3
                if !busqueda.isEmpty {
                    Button("Limpiar búsqueda") {
                        busqueda = ""
                        focoVozAvanzado = "fijados"
                    }
                }
            }
        }.temaFormulario()
        .navigationTitle(titulo)
        .searchable(text: $busqueda, prompt: "Nombre o DM_…")
        // Sin autocorrección ni mayúscula inicial
        // (r252-07.5), como el buscador propio de
        // Biblioteca: el del sistema corregía y
        // capitalizaba lo tecleado, y una clave
        // DM_ o un nombre de juego no es una
        // palabra del diccionario español.
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onChange(of: busqueda) { _, nuevo in
            if nuevo.utf8.prefix(257).count > 256 {
                busqueda = textoAcotado(nuevo, maximo: 256)
            }
        }
        .sheet(item: $editando) { i in
            EditorInterruptor(interruptor: i, valores: $valores)
        }
        .sheet(isPresented: $exportandoEnv) {
            NavigationStack {
                Form {
                    // Sin ID/nombre ni coop/nextendo: el env
                    // de arranque sí los lleva si el jugador
                    // los fijó, pero el compartido no los
                    // necesita para diagnosticar nada. Sin
                    // distinguir caja y con DM_COOP_JOIN:
                    // claveDeJugador acepta minúsculas y el
                    // filtro exacto dejaba salir dm_uid o la
                    // dirección de unión (r74).
                    ShareLink(
                        item: CatalogoInterruptores.envTxt(
                            valores.filter { entrada in
                                // Clave en mayúsculas una
                                // vez (r163-07.10): se
                                // reconstruía tres veces
                                // por entrada (hasta
                                // 4 096) y el literal de
                                // claves excluidas se
                                // construía en cada una.
                                let clave = mayusculasASCII(
                                    entrada.key)
                                if Self.clavesNoCompartidas
                                    .contains(clave) {
                                    return false
                                }
                                // Todo PN_NEXTENDO_* (r80):
                                // SERVER/COUNTRY/NAT salían
                                // con solo token/pin/pid.
                                if clave.hasPrefix(
                                    "PN_NEXTENDO_") {
                                    return false
                                }
                                // r248 (05-1): overlay de
                                // DLC con índice, como en
                                // la redacción del registro.
                                if clave.hasPrefix(
                                    "DM_AOC_OVERLAY_") {
                                    return false
                                }
                                // r254 (05-4): RomFS de
                                // programa con índice,
                                // ruta/spec del juego.
                                if clave.hasPrefix(
                                    "DM_ROMFS_PROGRAM_") {
                                    return false
                                }
                                // DM_COOP=join:<IP> lleva la
                                // dirección del anfitrión
                                // (r77). Sin recortar ni
                                // bajar el valor entero
                                // (r163-07.10): trimming +
                                // lowercased copiaban un
                                // valor de hasta 1 MiB
                                // para mirar «join:»; el
                                // plegado ASCII dice lo
                                // mismo para ese prefijo.
                                if clave == "DM_COOP" {
                                    let escalares =
                                        entrada.value
                                            .unicodeScalars
                                    var inicio =
                                        escalares.startIndex
                                    // Tab/Zs por valor
                                    // (r194-07.7).
                                    func esBlancoDM(
                                        _ valor: UInt32)
                                        -> Bool {
                                        switch valor {
                                        case 0x09, 0x20,
                                             0xA0, 0x1680,
                                             0x2000...0x200A,
                                             0x202F, 0x205F,
                                             0x3000:
                                            return true
                                        default:
                                            return false
                                        }
                                    }
                                    while inicio
                                        < escalares.endIndex,
                                        esBlancoDM(
                                            escalares[inicio]
                                                .value) {
                                        inicio = escalares
                                            .index(after: inicio)
                                    }
                                    // «join:» por bytes
                                    // (r195-07.10):
                                    // prefix(5) por
                                    // grafemas copiaba y
                                    // minusculasASCII
                                    // reescaneaba. Solo
                                    // casan j/J o/O i/I
                                    // n/N y «:», como el
                                    // plegado ASCII.
                                    var bytesResto =
                                        entrada.value[inicio...]
                                            .utf8
                                            .makeIterator()
                                    func byteEs(
                                        _ minuscula: UInt8)
                                        -> Bool {
                                        guard let b =
                                            bytesResto.next()
                                        else { return false }
                                        return b == minuscula
                                            || b == minuscula - 32
                                    }
                                    if byteEs(106), byteEs(111),
                                       byteEs(105), byteEs(110),
                                       bytesResto.next() == 58 {
                                        return false
                                    }
                                }
                                return true
                            }) {
                        Label("Compartir env.txt",
                              systemImage: "square.and.arrow.up")
                    }
                    Text("Lleva los interruptores que fijaste, sin "
                         + "tu ID ni tu nombre de jugador. "
                         + "Compártelo solo con quien quieras que "
                         + "lo vea.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                }.temaFormulario()
                .navigationTitle("Compartir env.txt")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") { exportandoEnv = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }
}

private struct EditorInterruptor: View {
    @EnvironmentObject var tienda: Tienda // r265-07.3
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.3
    let interruptor: InterruptorAvanzado
    // Del interruptor fijo de la hoja,
    // una vez al nacer (r191-07.1):
    // trozos, rango, opciones
    // parseadas y rápidas, motivo y
    // nota se reparseaban y
    // remontaban en cada render y
    // tecla del editor, y errorValor
    // reparseaba el rango otra vez por
    // tecla en las filas number.
    // Mismas opciones, motivo y nota.
    private let rangoInterruptor:
        (minimo: String, maximo: String,
         unidad: String)?
    // Rango numérico una vez
    // (r193-07.8): errorValor parseaba
    // minimo/maximo con Double() en
    // cada tecla de las filas number.
    // Mismo rango y mismo rechazo.
    private let rangoNumerico:
        (minimo: Double, maximo: Double)?
    private let parseadas:
        [InterruptorAvanzado.Opcion]
    private let opciones:
        [InterruptorAvanzado.Opcion]
    private let motivo: String?
    private let nota: String?
    @Binding var valores: [String: String]
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r254-07.3
    @Environment(\.dismiss) private var cerrar
    @FocusState private var editandoValor: Bool
    @State private var texto: String

    init(interruptor: InterruptorAvanzado,
         valores: Binding<[String: String]>) {
        self.interruptor = interruptor
        self._valores = valores
        // Sembrado al nacer, no en onAppear: si la hoja
        // reaparecía (p. ej. tras un aviso) el onAppear
        // pisaba lo que el jugador ya había tecleado con
        // el valor guardado (r35; menor nombrado en r34).
        self._texto = State(
            initialValue: valores.wrappedValue[interruptor.nombre] ?? "")
        let trozos = interruptor.trozosOpciones
        let rango = interruptor.rango(de: trozos)
        let parseadas =
            interruptor.opcionesParseadas(de: trozos)
        self.rangoInterruptor = rango
        if let rango,
           let minimo = Double(rango.minimo),
           let maximo = Double(rango.maximo) {
            self.rangoNumerico = (minimo, maximo)
        } else {
            self.rangoNumerico = nil
        }
        self.parseadas = parseadas
        self.opciones = Self.opcionesRapidas(
            interruptor: interruptor,
            trozos: trozos, rango: rango,
            parseadas: parseadas)
        self.motivo = CatalogoInterruptores
            .motivoNoHonrado(interruptor.nombre)
        self.nota = interruptor.notaValorEs
    }

    /// Valor guardado comparable con las opciones: un
    /// DM_MOTION_SENS guardado con coma decimal por una
    /// versión anterior («0,75») es la opción «0.75» de
    /// ahora y sin normalizar perdía su checkmark (r50).
    private func valorComparable(
        de guardado: String?) -> String? {
        guard let v = guardado else { return nil }
        // Y en toda fila number: una guardada «1,5» por
        // una versión anterior perdía su checkmark
        // contra la opción «1.5» (r60).
        // Coma por byte (r193-07.9):
        // contains(",") buscaba por
        // grafemas en el valor guardado
        // por render/tecla y en el de
        // Guardar; el byte 44 solo es
        // la coma.
        if interruptor.tipo == "number",
           let agrupado = numeroAgrupadoEnEspanol(v) {
            return agrupado // r266-07.1
        }
        return (interruptor.nombre == "DM_MOTION_SENS"
            || interruptor.tipo == "number")
            && v.utf8.contains(44)
            ? v.replacingOccurrences(of: ",", with: ".") : v
    }

    var body: some View {
        // Una vez por render: errorValor escaneaba el texto
        // entero tres veces (disabled, aviso y Guardar).
        // trim() de Java, como el edit() del original:
        // .whitespaces quitaba un NBSP alrededor que allí
        // queda y el valor no se acepta (r59).
        // Trozos/rango/opciones/comparable
        // una vez (r162-07.5): rango se
        // parseaba dos veces, opcionesRapidas
        // repartía las opciones tres veces y
        // valorComparable (con su copia por
        // coma) se rehacía dos veces por
        // opción en cada render/tecla.
        // Guardado una vez (r191-07.9):
        // el diccionario se hasheaba
        // para el comparable y dos
        // veces más para el checkmark
        // de Auto y sus rasgos, en cada
        // render y tecla.
        let guardado = valores[interruptor.nombre]
        let sinValor = guardado == nil
        let comparable =
            valorComparable(de: guardado)
        let errorActual = errorValor(
            ModKits.recortarJava(texto),
            parseadas: parseadas)
        return NavigationStack {
            Form {
                Section {
                    LabeledContent("Clave", value: interruptor.nombre)
                    if !interruptor.area.isEmpty {
                        LabeledContent("Área", value: interruptor.areaEs)
                    }
                    if !interruptor.pruebaSi.isEmpty {
                        Text("El original lo recomienda solo en un caso concreto; si no es el tuyo, déjalo en Auto.")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                    }
                    if !interruptor.aviso.isEmpty {
                        Text("Aviso del original: puede afectar a la estabilidad, a la memoria o al aspecto del juego. Pruébalo solo si buscas ese efecto.")
                            .foregroundStyle(TemaPeanuts.aviso)
                    }
                    LabeledContent("Ámbito", value: interruptor.ambito == "game"
                                   ? "Solo por juego en el original"
                                   : "Global o por juego")
                    if let motivo {
                        Label(motivo, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(TemaPeanuts.aviso)
                    } else {
                        Label("Se aplica al motor al arrancar el juego.",
                              systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.3
                    }
                }
                Section("Valor") {
                    Button {
                        valores[interruptor.nombre] = nil; cerrar()
                    } label: {
                        HStack {
                            Text("Auto (predeterminado)")
                            Spacer()
                            if sinValor {
                                Image(systemName: "checkmark")
                                    .accessibilityHidden(true) // r258-07.4
                            }
                        }
                    }
                    // Elegido solo por el checkmark:
                    // VoiceOver no lo decía (r44).
                    .accessibilityAddTraits(
                        sinValor
                            ? AccessibilityTraits(
                                [.isButton, .isSelected])
                            : .isButton)
                    if let nota {
                        Text(nota)
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                    }
                    if let rango = rangoInterruptor {
                        Text("Valor entre \(decimalEnEspanol(rango.minimo)) y \(decimalEnEspanol(rango.maximo))\(rango.unidad.isEmpty ? "" : " \(rango.unidad)").")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                    }
                    ForEach(opciones) { opcion in
                        // Elegida una vez
                        // (r191-07.9), como el
                        // chip de r190: checkmark
                        // y rasgos la comparaban
                        // dos veces por opción.
                        let elegida =
                            comparable == opcion.valor
                        Button {
                            valores[interruptor.nombre] = opcion.valor
                            cerrar()
                        } label: {
                            HStack {
                                Text(opcion.etiqueta)
                                Spacer()
                                if elegida {
                                    Image(systemName: "checkmark")
                                        .accessibilityHidden(true) // r258-07.4
                                }
                            }
                        }
                        .accessibilityAddTraits(
                            elegida
                                ? AccessibilityTraits(
                                    [.isButton, .isSelected])
                                : .isButton)
                    }
                    // En columna en tamaños
                    // accesibles (r254-07.3):
                    // campo y «Guardar» en fila
                    // dejaban el valor en una
                    // franja; en el resto, la
                    // fila de siempre.
                    let disposicionValor =
                        tamanoTexto.isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout())
                    disposicionValor {
                        TextField("Valor propio", text: $texto)
                            .focused($editandoValor)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            // Fila number: teclado numérico
                            // decimal, como el
                            // TYPE_CLASS_NUMBER|DECIMAL del
                            // original; con el de texto se
                            // tecleaban letras que luego el
                            // error rechazaba (r59). Si el
                            // rango declarado admite
                            // negativos, el decimal no trae
                            // signo y ese valor válido no se
                            // podía teclear, solo pegar
                            // (r107-07.5): números y
                            // puntuación para esa fila.
                            .keyboardType(
                                interruptor.tipo == "number"
                                    ? (rangoInterruptor?.minimo
                                           .hasPrefix("-") == true
                                       ? .numbersAndPunctuation
                                       : .decimalPad)
                                    : .default)
                            .font(.body.monospaced())
                            .onChange(of: texto) { _, nuevo in
                                if nuevo.utf8.prefix(4097).count > 4096 {
                                    texto = textoAcotado(nuevo, maximo: 4096)
                                }
                            }
                        Button("Guardar") {
                            var v = textoAcotado(
                                ModKits.recortarJava(texto),
                                maximo: 4096)
                            // La coma decimal se acepta al
                            // validar (teclado en español),
                            // pero guardada tal cual el motor
                            // leía «1,5» como 1: se guarda con
                            // punto, que es lo que lee.
                            if interruptor.tipo == "number",
                               let agrupado =
                                numeroAgrupadoEnEspanol(v) {
                                // Lo enseñado agrupado
                                // (r266-07.1) se guarda
                                // plano, como lo lee
                                // el motor.
                                v = agrupado
                            } else if (interruptor.tipo == "number"
                                || interruptor.nombre
                                    == "DM_MOTION_SENS"),
                               v.utf8.contains(44) {
                                v = v.replacingOccurrences(
                                    of: ",", with: ".")
                            }
                            if errorValor(
                                v, parseadas: parseadas) == nil {
                                valores[interruptor.nombre] = v; cerrar()
                            }
                        }
                        // Objetivo 44 pt (r91): junto al
                        // campo en el HStack, solo el texto.
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .disabled(errorActual != nil)
                        // Apagado con su motivo
                        // (r240-07.8): con el campo
                        // vacío el error no se enseña
                        // (solo con texto) y
                        // «Guardar» en gris no decía
                        // que falta escribir un valor.
                        .accessibilityLabel(
                            errorActual.map {
                                "Guardar: " + $0
                            } ?? "Guardar")
                    }
                    if let error = errorActual, !texto.isEmpty {
                        Text(error).font(.caption).foregroundStyle(TemaPeanuts.aviso)
                    }
                }
                Section("Qué hace") {
                    Text(interruptor.explicacionEs).font(.caption)
                }
            }.temaFormulario()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(interruptor.titulo)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { cerrar() }
                }
                // El teclado decimal no trae tecla de
                // cierre y en horizontal tapaba Guardar:
                // sin esto solo quedaba cerrar la hoja
                // perdiendo lo tecleado (r87).
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Hecho") { editandoValor = false }
                }
            }
        }
    }

    /// Valor propio válido según el tipo del original: un
    /// interruptor solo 0/1, un número dentro de su rango si lo
    /// declara y una elección entre sus opciones. nil = vale.
    private func errorValor(
        _ v: String,
        parseadas: [InterruptorAvanzado.Opcion]) -> String? {
        if v.isEmpty { return "Escribe un valor o deja Auto." }
        // Por escalares (r193-07.7): el
        // contains por grafemas
        // segmentaba el valor (hasta
        // 4 096) y reabría sus escalares
        // por tecla del editor. Salto de
        // línea es control salvo
        // U+2028/U+2029, que se nombran;
        // mismo rechazo.
        // Controles por rango (r194-07.4):
        // CharacterSet.controlCharacters se
        // pedía por escalar y tecla; Cc es
        // U+0000–U+001F y U+007F–U+009F.
        if v.unicodeScalars.contains(where: {
            switch $0.value {
            case 0...0x1F, 0x7F...0x9F,
                 0x2028, 0x2029:
                return true
            default:
                return false
            }
        }) {
            return "El valor no puede llevar saltos de línea ni controles."
        }
        if CatalogoInterruptores.clavesNoBooleanas
            .contains(interruptor.nombre) {
            return CatalogoInterruptores.valorDelMotor(
                clave: interruptor.nombre, valor: v) == nil
                ? (nota
                   ?? "Valor fuera del formato del lector.")
                : nil
        }
        switch interruptor.tipo {
        case "toggle":
            return v == "0" || v == "1"
                ? nil : "Solo vale 0 (apagado) o 1 (encendido)."
        case "number":
            // Double.parseDouble del accepts() original:
            // sufijo f/F/d/D («60d» vale allí y Double()
            // lo rechazaba aquí) y hexadecimal solo con
            // exponente p. Double("nan")/("inf") parsean
            // y el rango no los caza (NaN no es < ni >):
            // iban crudos al motor (r59).
            // Sin copias si no hay coma
            // (r164-07.9): replacingOccurrences
            // copiaba el valor entero por tecla
            // del editor, dropFirst otra vez, y
            // lowercased dos veces para mirar el
            // «0x» y la «p». En ASCII los bytes
            // dicen lo mismo; fuera de ASCII,
            // el lowercased de siempre.
            var crudo = numeroAgrupadoEnEspanol(v)
                ?? (v.utf8.contains(44)
                ? v.replacingOccurrences(
                    of: ",", with: ".") : v)
            // Sufijo y signo por bytes en
            // ASCII (r197-07.10): last,
            // count y hasPrefix por
            // grafemas en cada tecla del
            // editor (valor hasta 4 096).
            // Fuera de ASCII manda el
            // grafema de siempre (una marca
            // tras el signo o el sufijo no
            // es ese grafema).
            let crudoASCII = crudo.utf8
                .allSatisfy({ $0 < 128 })
            if crudoASCII {
                if let ultimo = crudo.utf8.last,
                   ultimo == 102 || ultimo == 70
                    || ultimo == 100
                    || ultimo == 68,
                   crudo.utf8.count > 1 {
                    crudo = String(crudo.dropLast())
                }
            } else if let ultimo = crudo.last,
               "fFdD".contains(ultimo), crudo.count > 1 {
                crudo = String(crudo.dropLast())
            }
            let sinSigno: Substring
            if crudoASCII {
                sinSigno = crudo.utf8.first == 43
                    || crudo.utf8.first == 45
                    ? crudo.dropFirst() : crudo[...]
            } else {
                sinSigno = crudo.hasPrefix("+")
                    || crudo.hasPrefix("-")
                    ? crudo.dropFirst() : crudo[...]
            }
            let hexSinP: Bool
            if crudoASCII {
                let bytes = Array(sinSigno.utf8.prefix(2))
                hexSinP = bytes.count == 2
                    && bytes[0] == 48
                    && (bytes[1] == 120 || bytes[1] == 88)
                    && !sinSigno.utf8.contains(112)
                    && !sinSigno.utf8.contains(80)
            } else {
                let bajo = sinSigno.lowercased()
                hexSinP = bajo.hasPrefix("0x")
                    && !bajo.contains("p")
            }
            guard !hexSinP,
                  let n = Double(crudo), n.isFinite
            else { return "Tiene que ser un número." }
            if let rango = rangoInterruptor,
               let numerico = rangoNumerico,
               n < numerico.minimo
                   || n > numerico.maximo {
                return "Fuera del rango del original (\(decimalEnEspanol(rango.minimo))–\(decimalEnEspanol(rango.maximo)))."
            }
            return nil
        case "choice":
            // Por índices (r200-07.9): contains copiaba
            // cada Opcion (etiqueta y valor) por tecla
            // para comparar solo el valor.
            return parseadas.isEmpty
                || parseadas.indices.contains(where: {
                    parseadas[$0].valor == v
                })
                ? nil : "Elige una de las opciones del original."
        default:
            return nil
        }
    }

    /// Opciones rápidas con etiqueta en español; se guarda
    /// solo el valor. Los valores de ejemplo de un rango van
    /// con su unidad en la etiqueta.
    private static func opcionesRapidas(
        interruptor: InterruptorAvanzado,
        trozos: [String],
        rango: (minimo: String, maximo: String,
                unidad: String)?,
        parseadas: [InterruptorAvanzado.Opcion])
        -> [InterruptorAvanzado.Opcion] {
        if let delMotor = interruptor.opcionesDelMotor {
            return delMotor
        }
        var lista = parseadas
        if lista.isEmpty && interruptor.tipo == "toggle" {
            lista = [InterruptorAvanzado.Opcion(etiqueta: "Apagado",
                                                valor: "0"),
                     InterruptorAvanzado.Opcion(etiqueta: "Encendido",
                                                valor: "1")]
        }
        let unidad = rango?.unidad ?? ""
        // Por índices (r200-07.9): contains copiaba
        // cada Opcion por ejemplo buscado; solo se
        // compara el valor, en el mismo orden.
        for ejemplo in interruptor
            .valoresEjemplo(de: trozos)
        where !lista.indices.contains(where: {
            lista[$0].valor == ejemplo
        }) {
            lista.append(InterruptorAvanzado.Opcion(
                etiqueta: unidad.isEmpty
                    ? decimalEnEspanol(ejemplo)
                    : "\(decimalEnEspanol(ejemplo)) \(unidad)",
                valor: ejemplo))
        }
        return lista
    }
}

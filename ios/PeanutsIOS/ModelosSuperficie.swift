import Foundation

/// Valor guardado acotado a su rango (r225-07.1):
/// un NaN guardado caía al mínimo con min/max
/// (max(mínimo, NaN) da el mínimo en Swift), no
/// al defecto, como ya se corrigió para el panel
/// en r151-07.5. ±∞ sigue al extremo cercano.
private func acotadoGuardado(
    _ valor: Double?, defecto: Double,
    minimo: Double, maximo: Double) -> Double {
    guard let valor, !valor.isNaN else {
        return defecto
    }
    return min(maximo, max(minimo, valor))
}

/// Al paso que declara su deslizador (r239-07.1/2/3,
/// como el panel y la atenuación de r228): un valor
/// importado/restaurado fuera de la rejilla (opacidad
/// 47 %, sensibilidad 123 %) se enseñaba redondeado,
/// se aplicaba exacto y el primer toque del
/// deslizador lo saltaba al paso vecino. Cuantizado
/// al leer/importar, lo enseñado es lo aplicado.
func alPasoEditor(_ valor: Double, minimo: Double,
                  maximo: Double, paso: Double) -> Double {
    guard valor.isFinite else {
        return min(maximo, max(minimo, valor.isNaN
                               ? minimo : valor))
    }
    let acotado = min(maximo, max(minimo, valor))
    return min(maximo, max(minimo, minimo
        + ((acotado - minimo) / paso).rounded() * paso))
}

/// Id de fila guardado (r227, 06-1): truncarlo a 128 bytes
/// hacia colisionar dos ids que solo difieren tras el byte
/// 128 (y todos los vacios entre si), y sinDuplicados tiraba
/// la segunda fila antes del saneado; en mods el id truncado
/// ademas nombra la carpeta de staging compartida. Vacio o
/// de mas de 128 bytes: UUID nuevo, la fila se conserva.
/// Usuario no pasa por aqui: su saneado remapea foto y
/// referencias desde el id truncado.
private func idFilaGuardado(_ id: String?) -> String {
    guard let id, !id.isEmpty,
          id.utf8.prefix(129).count <= 128 else {
        return UUID().uuidString
    }
    return id
}

// MARK: - Mando táctil (touch/* del original)

/// Un paso de macro de un botón `.pnc` (macro del original):
/// botones que pulsa a la vez, cuánto los mantiene y la pausa
/// tras soltarlos, en ms. Nombres de pulsación del `.pnc`
/// («a», «zl», «plus»…), los mismos que lee FormatoPncV2.
struct PasoMacroTactil: Codable, Equatable {
    var pulsa: [String]
    var mantiene: Int = 80
    var pausa: Int = 50

    init(pulsa: [String], mantiene: Int = 80, pausa: Int = 50) {
        self.pulsa = pulsa
        self.mantiene = mantiene
        self.pausa = pausa
    }

    // Tolerante y en los topes del `.pnc`: un paso guardado
    // fuera de rango no deja la macro pulsando minutos.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pulsa = Array(sinDuplicados(
            c.decodeListaTolerante(String.self, forKey: .pulsa)
                .filter {
                    DocumentoControles.pulsaciones.contains($0)
                }).prefix(16))
        mantiene = min(10_000, max(10,
            c.decodeTolerante(Int.self, forKey: .mantiene) ?? 80))
        pausa = min(10_000, max(0,
            c.decodeTolerante(Int.self, forKey: .pausa) ?? 50))
    }
}

/// Un botón, stick o cruceta del mando en pantalla. Posición relativa
/// (0…1) sobre la zona de juego, como los layouts del original.
struct ElementoTactil: Codable, Equatable, Identifiable {
    var id: String            // L, ZL, R, ZR, L3, R3, A, B, X, Y, stickL, stickR, cruceta, menos, mas, home, capture
    var etiqueta: String
    var x: Double
    var y: Double
    var escala: Double = 1.0  // 0,5×–4×, como el original
    var visible: Bool = true
    var opacidad: Double = 1.0
    /// Opacidad propia («As the others» = nil, como el
    /// original): sustituye a la global, no multiplica
    /// (r62). Lo guardado antes con opacidad < 1 era la
    /// propia que el editor enseñaba.
    var opacidadPropia: Double? = nil
    var color: String = "Blanco"
    /// Turbo de un `.pnc`: pulsaciones repetidas mientras el
    /// dedo sigue puesto, `turbo` en `turboSegundos` (0 = sin
    /// turbo). Interruptor: un toque enclava y el siguiente
    /// suelta. Macro: secuencia de pasos al pulsar; como en
    /// el `.pnc`, una macro deja fuera turbo e interruptor.
    var turbo: Int = 0
    var turboSegundos: Int = 1
    var interruptor: Bool = false
    var macro: [PasoMacroTactil]? = nil
    /// Reasignación de un `.pnc` (`presses` distinto del
    /// propio botón): lo que pulsa de verdad, en nombres
    /// del `.pnc`. nil = pulsa por su id, como siempre.
    /// Sin esto el turbo/interruptor repetía el botón
    /// dibujado y no el asignado.
    var pulsa: [String]? = nil

    init(id: String, etiqueta: String, x: Double, y: Double,
         escala: Double = 1.0, visible: Bool = true,
         opacidad: Double = 1.0, color: String = "Blanco",
         opacidadPropia: Double? = nil,
         turbo: Int = 0, turboSegundos: Int = 1,
         interruptor: Bool = false,
         macro: [PasoMacroTactil]? = nil,
         pulsa: [String]? = nil) {
        self.id = id; self.etiqueta = etiqueta; self.x = x; self.y = y
        self.escala = escala; self.visible = visible
        self.opacidad = opacidad; self.color = color
        self.opacidadPropia = opacidadPropia
        self.turbo = turbo; self.turboSegundos = turboSegundos
        self.interruptor = interruptor; self.macro = macro
        self.pulsa = pulsa
    }

    // Tolerante: un JSON de una tanda anterior no pierde el elemento
    // por un campo nuevo que aún no traía.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let idDecodificado = c.decodeTolerante(String.self, forKey: .id)
            ?? UUID().uuidString
        // r254 (10-1): un id vacio guardado es el
        // centinela «fuera de la cara» de la vista de
        // toques: el elemento vivo contaba al bajar y
        // al soltar no descontaba (id vacio = ya
        // soltado), dejando su combinado pulsado sin
        // dedo. r255 (10-1): truncarlo a 128 bytes
        // resucitaba el vacio (un grafema de mas de
        // 128 bytes corta a «») y hacia colisionar
        // dos ids que solo difieren tras el byte
        // 128, y sinDuplicados tiraba la segunda
        // fila. idFilaGuardado tal cual (r227):
        // vacio o largo, UUID nuevo y la fila se
        // conserva con su etiqueta.
        id = idFilaGuardado(idDecodificado)
        // Id de serie: la etiqueta es la suya; una ajena
        // guardada pintaba «B» y pulsaba A (r75).
        etiqueta = DisposicionTactil.elementosPorDefecto
            .first { $0.id == id }?.etiqueta
            ?? textoAcotado(
                c.decodeTolerante(String.self, forKey: .etiqueta)
                    ?? idDecodificado, maximo: 128)
        // En los rangos del editor: un valor guardado fuera
        // (importado o de otra versión) dejaba el botón
        // fuera de pantalla o con tamaño imposible.
        x = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .x),
            defecto: 0.5, minimo: 0.02, maximo: 0.98)
        y = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .y),
            defecto: 0.5, minimo: 0.04, maximo: 0.96)
        escala = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .escala),
            defecto: 1.0, minimo: 0.5, maximo: 4)
        visible = c.decodeTolerante(Bool.self, forKey: .visible) ?? true
        // Mínimo 0,1 como el editor/importación: el 0,2
        // subía un botón al 10 % a 20 al reabrir (r60).
        opacidad = alPasoEditor(acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .opacidad),
            defecto: 1.0, minimo: 0.1, maximo: 1),
            minimo: 0.1, maximo: 1, paso: 0.1)
        // NaN como no guardada (r225-07.2): caía a
        // 0,1 expresa en vez de seguir a la global.
        opacidadPropia = c.decodeTolerante(
            Double.self, forKey: .opacidadPropia)
            .flatMap { $0.isNaN ? nil
                : alPasoEditor($0, minimo: 0.1,
                               maximo: 1, paso: 0.1) }
            ?? (opacidad < 1 ? opacidad : nil)
        color = opcionValida(
            c.decodeTolerante(String.self, forKey: .color)
                ?? "Blanco",
            en: ["Blanco", "Amarillo", "Verde", "Azul", "Rosa"],
            defecto: "Blanco")
        // Turbo/macro/interruptor en los topes que el `.pnc`
        // valida al importar (0–30 pulsaciones/s, macro de
        // 1–32 pasos que pulsan algo): lo guardado tocado no
        // repite ni secuencía fuera de eso al jugar.
        turboSegundos = min(60, max(1,
            c.decodeTolerante(Int.self, forKey: .turboSegundos) ?? 1))
        turbo = min(30 * turboSegundos, max(0,
            c.decodeTolerante(Int.self, forKey: .turbo) ?? 0))
        if turbo == 0 { turboSegundos = 1 }
        interruptor = c.decodeTolerante(
            Bool.self, forKey: .interruptor) ?? false
        let pasos = Array(c.decodeListaTolerante(
            PasoMacroTactil.self, forKey: .macro)
            .filter { !$0.pulsa.isEmpty }.prefix(32))
        macro = pasos.isEmpty ? nil : pasos
        if macro != nil {
            turbo = 0; turboSegundos = 1; interruptor = false
        }
        let asignadas = Array(sinDuplicados(
            c.decodeListaTolerante(String.self, forKey: .pulsa)
                .filter {
                    DocumentoControles.pulsaciones.contains($0)
                }).prefix(16))
        pulsa = asignadas.isEmpty ? nil : asignadas
    }
}

/// Sensación al pulsar (PressFeel del original): presets
/// y pasos propios de hasta 4, cada uno tipo, fuerza
/// 1–100 % y espera 0–300 ms antes de él (el primero sin
/// espera). Un paso que no se lee queda fuera, como allí.
enum SensacionVibracion {
    static let presets: [(String, String)] = [
        ("system", "El toque del teléfono (por defecto)"),
        ("tick", "Toque ligero"), ("soft", "Toque suave"),
        ("click", "Clic nítido"), ("heavy", "Golpe fuerte"),
        ("double", "Doble clic"), ("pop", "Pop"),
        ("own", "La tuya"),
    ]
    static let tipos: [(String, String)] = [
        ("tick", "Toque"), ("low_tick", "Toque suave"),
        ("click", "Clic"), ("thud", "Golpe"),
        ("quick_rise", "Subida rápida"),
        ("slow_rise", "Subida lenta"),
        ("quick_fall", "Bajada rápida"), ("spin", "Giro"),
    ]
    private static let pasosPreset: [String: String] = [
        "tick": "tick:100:0", "soft": "low_tick:100:0",
        "click": "click:100:0", "heavy": "thud:100:0",
        "double": "click:100:0,click:80:60",
        "pop": "quick_rise:50:0,click:100:0",
    ]
    struct Paso: Equatable {
        var tipo: String
        var fuerza: Int
        var espera: Int
    }
    static func pasosPropios(_ texto: String) -> [Paso] {
        var salida: [Paso] = []
        // Comas por índices (r177-07.5): split
        // materializaba cada parte de un texto propio
        // artesanal de megas aunque solo viajan 4
        // pasos. Mismas partes, mismo orden y parada.
        var inicioParte = texto.startIndex
        var quedanPartes = true
        while quedanPartes {
            if salida.count == 4 { break }
            let corteParte = texto[inicioParte...]
                .firstIndex(of: ",")
            let parte = corteParte.map {
                texto[inicioParte..<$0]
            } ?? texto[inicioParte...]
            if let corteParte {
                inicioParte = texto.index(after: corteParte)
            } else {
                quedanPartes = false
            }
            // PressFeel.parse: trim() de Java (con
            // .whitespaces un NBSP delante sonaba y un
            // U+0001 no), split(":") con vacíos de en
            // medio («:click:100:0» son 4 campos y queda
            // fuera; la cola vacía sí se tira, como
            // Java) y la espera del primer paso ni se
            // lee: «click:100:abc» suena allí y aquí el
            // paso se perdía. parseInt lee dígitos Nd.
            // Campos por trozo (r177-07.5):
            // recortar copiando y map(String.init)
            // copiaban cada campo de una parte de
            // megas antes de juzgarla.
            var campos = ModKits.recortarJavaTrozo(parte)
                .split(separator: ":",
                       omittingEmptySubsequences: false)
            while campos.count > 1, campos.last == "" {
                campos.removeLast()
            }
            guard campos.count == 3,
                  tipos.contains(where: {
                      $0.0[...] == campos[0]
                  }),
                  let fuerza = ModKits.enteroJava(
                      campos[1], bits: 32),
                  let espera = salida.isEmpty
                      ? 0 : ModKits.enteroJava(
                          campos[2], bits: 32)
            else { continue }
            salida.append(Paso(
                tipo: String(campos[0]),
                fuerza: min(100, max(1, Int(fuerza))),
                espera: min(300, max(0, Int(espera)))))
        }
        return salida
    }
    static func escribir(_ pasos: [Paso]) -> String {
        pasos.isEmpty ? "click:100:0" : pasos.map {
            "\($0.tipo):\($0.fuerza):\($0.espera)"
        }.joined(separator: ",")
    }
    /// Pasos que suenan: nil = el toque del teléfono.
    static func pasos(sensacion: String,
                      propia: String) -> [Paso]? {
        if sensacion == "own" {
            let propios = pasosPropios(propia)
            return propios.isEmpty
                ? pasosPropios("click:100:0") : propios
        }
        guard let preset = pasosPreset[sensacion]
        else { return nil }
        return pasosPropios(preset)
    }
    static func describir(_ pasos: [Paso]) -> String {
        pasos.enumerated().map { i, paso in
            var texto = tipos.first { $0.0 == paso.tipo }?.1
                ?? paso.tipo
            if i > 0 { texto = texto.lowercased() }
            if paso.fuerza < 100 {
                texto += " \(paso.fuerza) %"
            }
            if paso.espera > 0 {
                texto += " tras \(paso.espera) ms"
            }
            return texto
        }.joined(separator: ", luego ")
    }
}

/// Disposición completa del mando táctil: global o por juego, con herencia
/// global → juego igual que el original. Se comparte como `.pnc` en el
/// formato propio de esta traducción (JSON); importar el `.pnc` zip v2
/// del original queda pendiente.
struct DisposicionTactil: Codable, Equatable {
    var elementos: [ElementoTactil] = DisposicionTactil.elementosPorDefecto
    /// Opacidad del original (ControllerSettings.OPACITY
    /// 45 %): era 85 % y la de cada juego multiplicaba,
    /// así que el editor enseñaba 85 y el juego 38 (r63).
    var opacidadGlobal: Double = 0.45
    /// Marca de migración r63: sin ella un 85 % guardado
    /// era el defecto inventado y pasa a 45 %; con ella
    /// un 85 % elegido/importado se queda.
    var opacidadGlobalFijada: Bool = true
    var vibracion: Bool = true
    var fuerzaVibracion: Double = 1.0   // PressFeel.STRENGTH_DEFAULT (r60)
    var crucetaSeparada: Bool = false
    var sticksNacenBajoPulgar: Bool = false
    var stickDerechoCamara: Bool = false
    var invertirStickDerecho: Bool = false
    var sensibilidadDeslizar: Double = 1.0
    var ocultarTrasSegundos: Int = 0        // 0 = nunca
    var botonMostrarOcultar: Bool = true
    var rejilla: Bool = true
    var snap: Bool = true
    // «espaciado» guardado es el Tamaño global del
    // original (scale 60–250 %): escalaba el lado, no
    // separaba centros; se conserva tal cual (sin mover
    // disposiciones) y el espaciado de verdad va aparte
    // (spacing ±20 %, r61).
    var espaciado: Double = 1.0
    var espaciadoX: Double = 0
    var espaciadoY: Double = 0
    var desplazamientoX: Double = 0
    var desplazamientoY: Double = 0
    var tamanoRejilla: Int = 16
    var invertirStickDerechoX: Bool = false
    var toqueJuntoBotones: Bool = true
    /// Mostrar (AutoHide.mode): Automático se esconde
    /// con mando físico, Siempre no, Nunca no sale (r62).
    var mostrarMando: String = "Automático"
    /// Ajustar a pantalla (fit del original, defecto sí):
    /// en ventana corta (<340 pt de alto) todo encoge
    /// con ella; antes quedaba fuera al importar (r63).
    var ajustarPantalla: Bool = true
    /// Sensación al pulsar (PressFeel del original):
    /// preset y pasos propios «kind:fuerza:espera»;
    /// antes haptic_feel/own quedaban fuera (r63).
    var sensacionVibracion: String = "system"
    var vibracionPropia: String = "click:100:0"
    /// Spacing/offset verticales (@portrait del
    /// original): se guardan, viajan en el .pnc y mandan
    /// si la ventana va en vertical; antes fuera (r63).
    var espaciadoXVertical: Double = 0
    var espaciadoYVertical: Double = 0
    var desplazamientoXVertical: Double = 0
    var desplazamientoYVertical: Double = 0
    var skin: String = "Plano"              // Plano / Negrita
    var fondoEditor: String = "Oscuro"      // Oscuro / Último juego / Foto propia
    var botonesCombinados: [String] = []    // p. ej. "ZL+ZR"

    static let elementosPorDefecto: [ElementoTactil] = [
        ElementoTactil(id: "ZL", etiqueta: "ZL", x: 0.07, y: 0.10),
        ElementoTactil(id: "L", etiqueta: "L", x: 0.16, y: 0.10),
        ElementoTactil(id: "menos", etiqueta: "−", x: 0.30, y: 0.08),
        ElementoTactil(id: "mas", etiqueta: "+", x: 0.70, y: 0.08),
        ElementoTactil(id: "R", etiqueta: "R", x: 0.84, y: 0.10),
        ElementoTactil(id: "ZR", etiqueta: "ZR", x: 0.93, y: 0.10),
        ElementoTactil(id: "L3", etiqueta: "L3", x: 0.10, y: 0.54),
        ElementoTactil(id: "stickL", etiqueta: "◉", x: 0.10, y: 0.72, escala: 1.4),
        ElementoTactil(id: "cruceta", etiqueta: "✚", x: 0.22, y: 0.88, escala: 1.3),
        ElementoTactil(id: "capture", etiqueta: "▣", x: 0.34, y: 0.92, visible: false),
        ElementoTactil(id: "home", etiqueta: "⌂", x: 0.66, y: 0.92, visible: false),
        ElementoTactil(id: "R3", etiqueta: "R3", x: 0.68, y: 0.72),
        ElementoTactil(id: "stickR", etiqueta: "◉", x: 0.78, y: 0.88, escala: 1.4),
        ElementoTactil(id: "X", etiqueta: "X", x: 0.90, y: 0.58),
        ElementoTactil(id: "Y", etiqueta: "Y", x: 0.84, y: 0.70),
        ElementoTactil(id: "A", etiqueta: "A", x: 0.96, y: 0.70),
        ElementoTactil(id: "B", etiqueta: "B", x: 0.90, y: 0.82),
    ]

    init() {}

    // r283 (10-1): las mismas claves que sintetizaba el
    // compilador (solo almacenadas), enumerables para la
    // guardia de abajo; codificar no cambia.
    private enum CodingKeys: String, CodingKey,
        CaseIterable {
        case elementos, opacidadGlobal, opacidadGlobalFijada
        case vibracion, fuerzaVibracion, crucetaSeparada
        case sticksNacenBajoPulgar, stickDerechoCamara
        case invertirStickDerecho, sensibilidadDeslizar
        case ocultarTrasSegundos, botonMostrarOcultar
        case rejilla, snap, espaciado, espaciadoX
        case espaciadoY, desplazamientoX, desplazamientoY
        case tamanoRejilla, invertirStickDerechoX
        case toqueJuntoBotones, mostrarMando
        case ajustarPantalla, sensacionVibracion
        case vibracionPropia, espaciadoXVertical
        case espaciadoYVertical, desplazamientoXVertical
        case desplazamientoYVertical, skin, fondoEditor
        case botonesCombinados
    }

    // Tolerante a campos nuevos; los elementos por defecto que falten
    // en un JSON guardado (p. ej. L3/R3) se añaden sin tocar los demás.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // r283 (10-1): sin ninguna clave conocida ({}, o
        // cualquier JSON ajeno) no es una disposición
        // vieja: la importación legada lo aceptaba como
        // la de por defecto y pisaba la del jugador
        // diciendo «importada (formato propio anterior)».
        // Lanza; en superficie, la fila cae a la global.
        guard CodingKeys.allCases.contains(where: {
            c.contains($0)
                && !((try? c.decodeNil(forKey: $0))
                     ?? false)
        }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "disposición sin claves"))
        }
        // Tope de filas: el mando real tiene 17 elementos
        // (24 por pantalla en el .pnc); millones de filas
        // mínimas en una disposición importada congelaban
        // el editor y el mando. 239 + los 17 por defecto.
        // Por elemento, como la biblioteca: una fila que no
        // es un objeto tumbaba la disposición entera a la
        // de por defecto y se perdía la del jugador. Sin
        // filas (ausente o de otro tipo) el bucle de abajo
        // añade los 17 por defecto, como antes.
        // Dedup antes de recortar, como biblioteca/archivos
        // (r32): 239 copias del mismo botón empujaban los
        // elementos extra reales fuera del tope y se
        // perdían al reabrir (r49).
        var elementosDecodificados = Array(sinDuplicados(
            c.decodeListaTolerante(ElementoTactil.self,
                                   forKey: .elementos))
            .prefix(239))
        // Ids en conjunto y sin segunda
        // pasada (r174-07.9): cada defecto
        // (17) escaneaba los hasta 239
        // decodificados y sinDuplicados
        // los volvía a filtrar/copiar,
        // aunque ya venían sin duplicados
        // y los defectos añadidos no
        // estaban y son únicos entre sí.
        // Mismos elementos y orden.
        let idsDecodificados = Set(
            elementosDecodificados.map(\.id))
        for defecto in DisposicionTactil.elementosPorDefecto
        where !idsDecodificados.contains(defecto.id) {
            elementosDecodificados.append(defecto)
        }
        elementos = elementosDecodificados
        opacidadGlobalFijada = c.decodeTolerante(
            Bool.self, forKey: .opacidadGlobalFijada) ?? false
        let opacidadGuardada = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .opacidadGlobal),
            defecto: 0.45, minimo: 0.1, maximo: 1)
        opacidadGlobal = !opacidadGlobalFijada
            && opacidadGuardada == 0.85 ? 0.45 : opacidadGuardada
        vibracion = c.decodeTolerante(Bool.self, forKey: .vibracion) ?? true
        fuerzaVibracion = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .fuerzaVibracion),
            defecto: 1.0, minimo: 0.1, maximo: 1)
        crucetaSeparada = c.decodeTolerante(Bool.self, forKey: .crucetaSeparada) ?? false
        sticksNacenBajoPulgar = c.decodeTolerante(Bool.self, forKey: .sticksNacenBajoPulgar) ?? false
        stickDerechoCamara = c.decodeTolerante(Bool.self, forKey: .stickDerechoCamara) ?? false
        invertirStickDerecho = c.decodeTolerante(Bool.self, forKey: .invertirStickDerecho) ?? false
        // Sin clamp, una sensibilidad enorme importada daba
        // un eje NaN en modo cámara y Int32(NaN) crasheaba.
        sensibilidadDeslizar = acotadoGuardado(
            c.decodeTolerante(Double.self,
                              forKey: .sensibilidadDeslizar),
            defecto: 1.0, minimo: 0.25, maximo: 3)
        let ocultarGuardado = c.decodeTolerante(
            Int.self, forKey: .ocultarTrasSegundos) ?? 0
        // AutoHide.AFTER (0, 5, 10, 30); el 3 guardado por
        // la versión anterior se conserva tal cual.
        ocultarTrasSegundos = [0, 3, 5, 10, 30].contains(ocultarGuardado)
            ? ocultarGuardado : 0
        botonMostrarOcultar = c.decodeTolerante(Bool.self, forKey: .botonMostrarOcultar) ?? true
        rejilla = c.decodeTolerante(Bool.self, forKey: .rejilla) ?? true
        snap = c.decodeTolerante(Bool.self, forKey: .snap) ?? true
        espaciado = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .espaciado),
            defecto: 1.0, minimo: 0.6, maximo: 2.5)
        espaciadoX = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .espaciadoX),
            defecto: 0, minimo: -0.2, maximo: 0.2)
        espaciadoY = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .espaciadoY),
            defecto: 0, minimo: -0.2, maximo: 0.2)
        // Guardado en unidades de 5 %: el rango nuevo
        // ±4 llega al ±20 % del original sin mover lo
        // ya guardado (±1 era ±5 %).
        desplazamientoX = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .desplazamientoX),
            defecto: 0, minimo: -4, maximo: 4)
        desplazamientoY = acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .desplazamientoY),
            defecto: 0, minimo: -4, maximo: 4)
        let rejillaGuardada = c.decodeTolerante(
            Int.self, forKey: .tamanoRejilla) ?? 16
        tamanoRejilla = [8, 12, 16, 24, 32]
            .contains(rejillaGuardada) ? rejillaGuardada : 16
        invertirStickDerechoX = c.decodeTolerante(
            Bool.self, forKey: .invertirStickDerechoX) ?? false
        toqueJuntoBotones = c.decodeTolerante(
            Bool.self, forKey: .toqueJuntoBotones) ?? true
        mostrarMando = opcionValida(
            c.decodeTolerante(String.self, forKey: .mostrarMando)
                ?? "Automático",
            en: ["Automático", "Siempre", "Nunca"],
            defecto: "Automático")
        ajustarPantalla = c.decodeTolerante(
            Bool.self, forKey: .ajustarPantalla) ?? true
        sensacionVibracion = opcionValida(
            c.decodeTolerante(String.self,
                              forKey: .sensacionVibracion)
                ?? "system",
            en: SensacionVibracion.presets.map(\.0),
            defecto: "system")
        vibracionPropia = SensacionVibracion.escribir(
            SensacionVibracion.pasosPropios(
                c.decodeTolerante(String.self,
                                  forKey: .vibracionPropia)
                    ?? "click:100:0"))
        espaciadoXVertical = acotadoGuardado(
            c.decodeTolerante(Double.self,
                              forKey: .espaciadoXVertical),
            defecto: 0, minimo: -0.2, maximo: 0.2)
        espaciadoYVertical = acotadoGuardado(
            c.decodeTolerante(Double.self,
                              forKey: .espaciadoYVertical),
            defecto: 0, minimo: -0.2, maximo: 0.2)
        desplazamientoXVertical = acotadoGuardado(
            c.decodeTolerante(Double.self,
                              forKey: .desplazamientoXVertical),
            defecto: 0, minimo: -4, maximo: 4)
        desplazamientoYVertical = acotadoGuardado(
            c.decodeTolerante(Double.self,
                              forKey: .desplazamientoYVertical),
            defecto: 0, minimo: -4, maximo: 4)
        skin = opcionValida(
            c.decodeTolerante(String.self, forKey: .skin) ?? "Plano",
            en: ["Plano", "Negrita"], defecto: "Plano")
        fondoEditor = opcionValida(
            c.decodeTolerante(String.self, forKey: .fondoEditor)
                ?? "Oscuro",
            en: ["Oscuro", "Último juego", "Foto propia"],
            defecto: "Oscuro")
        // Vacío fuera y dedup antes de recortar (r32/r49):
        // un «» guardado salía como píldora sin texto que
        // robaba toques sin pulsar nada, y 128 repetidos
        // empujaban los combinados reales fuera del tope.
        // Etiqueta canónica en mayúsculas
        // ASCII (r224-07.5): «zl+zr» y
        // «ZL+ZR» guardados eran dos
        // píldoras que pulsan lo mismo,
        // porque el dedup casaba exacto y
        // bitsCombinado sube la etiqueta.
        botonesCombinados = primerosUnicos(
            c.decodeListaTolerante(String.self,
                                   forKey: .botonesCombinados),
            maximo: 128) { texto in
                let acotado = mayusculasASCII(
                    textoAcotado(texto, maximo: 64))
                return acotado.isEmpty ? nil : acotado
            }
        normalizarRejillaEditor()
    }

    /// Todos los deslizadores de la disposición a su
    /// rejilla (r239-07.1/2): al decodificar y al
    /// importar un .pnc, que asigna los campos sin
    /// pasar por el decode. Sin tocar el editor, un
    /// valor ya en rejilla no cambia.
    mutating func normalizarRejillaEditor() {
        opacidadGlobal = alPasoEditor(
            opacidadGlobal, minimo: 0.1, maximo: 1,
            paso: 0.05)
        fuerzaVibracion = alPasoEditor(
            fuerzaVibracion, minimo: 0.1, maximo: 1,
            paso: 0.05)
        sensibilidadDeslizar = alPasoEditor(
            sensibilidadDeslizar, minimo: 0.25,
            maximo: 3, paso: 0.05)
        espaciado = alPasoEditor(
            espaciado, minimo: 0.6, maximo: 2.5,
            paso: 0.05)
        espaciadoX = alPasoEditor(
            espaciadoX, minimo: -0.2, maximo: 0.2,
            paso: 0.01)
        espaciadoY = alPasoEditor(
            espaciadoY, minimo: -0.2, maximo: 0.2,
            paso: 0.01)
        espaciadoXVertical = alPasoEditor(
            espaciadoXVertical, minimo: -0.2,
            maximo: 0.2, paso: 0.01)
        espaciadoYVertical = alPasoEditor(
            espaciadoYVertical, minimo: -0.2,
            maximo: 0.2, paso: 0.01)
        desplazamientoX = alPasoEditor(
            desplazamientoX, minimo: -4, maximo: 4,
            paso: 0.2)
        desplazamientoY = alPasoEditor(
            desplazamientoY, minimo: -4, maximo: 4,
            paso: 0.2)
        desplazamientoXVertical = alPasoEditor(
            desplazamientoXVertical, minimo: -4,
            maximo: 4, paso: 0.2)
        desplazamientoYVertical = alPasoEditor(
            desplazamientoYVertical, minimo: -4,
            maximo: 4, paso: 0.2)
        for indice in elementos.indices {
            // r252 (10-4): x/y importados del .pnc
            // llegan en 0...1 y el decode los acota a
            // 0,02...0,98 / 0,04...0,96: sin acotar
            // aqui el deslizador del editor enseñaba
            // 0 %/100 % fuera de su rango y al reabrir
            // el elemento se movia al clamp. Solo
            // clamp, sin cuantizar al paso 0,01: el
            // arrastre libre guarda continuo y
            // cuantizarlo moveria botones al reabrir.
            elementos[indice].x = min(max(
                elementos[indice].x.isNaN
                    ? 0.5 : elementos[indice].x, 0.02), 0.98)
            elementos[indice].y = min(max(
                elementos[indice].y.isNaN
                    ? 0.5 : elementos[indice].y, 0.04), 0.96)
            if let propia = elementos[indice]
                .opacidadPropia {
                elementos[indice].opacidadPropia =
                    alPasoEditor(propia, minimo: 0.1,
                                 maximo: 1, paso: 0.1)
            }
            elementos[indice].opacidad = alPasoEditor(
                elementos[indice].opacidad,
                minimo: 0.1, maximo: 1, paso: 0.1)
            // La escala también (r246-07.1): era el
            // único deslizador del elemento fuera de
            // esta rejilla; un 1,25 guardado/importado
            // se enseñaba «1,3×», se aplicaba 1,25 y
            // el primer toque saltaba a 1,2/1,3.
            elementos[indice].escala = alPasoEditor(
                elementos[indice].escala,
                minimo: 0.5, maximo: 4, paso: 0.1)
        }
    }

    /// Nombre visible de un elemento, en español: los id
    /// internos `home`/`capture` no se enseñan tal cual
    /// (Inicio/Captura, como los botones de la consola).
    static func nombreVisible(id: String) -> String {
        switch id {
        case "home": return "Inicio"
        case "capture": return "Captura"
        case "menos": return "−"
        case "mas": return "+"
        case "stickL": return "Stick izquierdo"
        case "stickR": return "Stick derecho"
        case "cruceta": return "Cruceta"
        default: return id
        }
    }

    /// Cuántos botones se muestran de cuántos hay («15 de 17» del original).
    var textoMostrados: String {
        // shownLabel del original: con Inicio y Captura
        // apagados lo dice, no solo el recuento (r65).
        let base = "\(elementos.filter { $0.visible }.count) de \(elementos.count) botones mostrados"
        let inicio = elementos.first { $0.id == "home" }?.visible ?? true
        let captura = elementos.first { $0.id == "capture" }?.visible ?? true
        return !inicio && !captura
            ? base + ". Inicio y Captura están apagados" : base
    }
}

// MARK: - Usuarios y Miis (users/*, mii/*)

struct Usuario: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var nombre: String
    var color: String = "Ámbar"
    var miiID: String? = nil
    var tieneFoto: Bool = false

    init(id: String = UUID().uuidString, nombre: String,
         color: String = "Ámbar", miiID: String? = nil,
         tieneFoto: Bool = false) {
        self.id = id; self.nombre = nombre; self.color = color
        self.miiID = miiID; self.tieneFoto = tieneFoto
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = textoAcotado(
            c.decodeTolerante(String.self, forKey: .id)
                ?? UUID().uuidString, maximo: 128)
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "Jugador 1"
        color = Usuario.colorValido(
            c.decodeTolerante(String.self, forKey: .color)
                ?? "Ámbar")
        miiID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .miiID),
            maximo: 128)
        tieneFoto = c.decodeTolerante(Bool.self, forKey: .tieneFoto) ?? false
    }
}

extension Usuario {
    /// Los 8 fondos de foto del original
    /// (`UserPictures.BACKGROUND_NAMES`, en su orden), en
    /// español y con su tono exacto (RGB del original).
    static let colores: [(nombre: String, rojo: Double,
                          verde: Double, azul: Double)] = [
        ("Azul", 0x2E / 255, 0x4A / 255, 0x6B / 255),
        ("Verde", 0x2F / 255, 0x42 / 255, 0x28 / 255),
        ("Rosa", 0x5A / 255, 0x2A / 255, 0x37 / 255),
        ("Ámbar", 0x5A / 255, 0x40 / 255, 0x16 / 255),
        ("Violeta", 0x3B / 255, 0x35 / 255, 0x50 / 255),
        ("Marrón", 0x3A / 255, 0x2D / 255, 0x17 / 255),
        ("Turquesa", 0x1F / 255, 0x4A / 255, 0x4A / 255),
        ("Óxido", 0x4A / 255, 0x2F / 255, 0x20 / 255),
    ]

    /// Nombre de color guardado, ya en la lista de 8: los
    /// nombres de la versión anterior se traducen al fondo
    /// más cercano (Amarillo→Ámbar, Naranja→Óxido).
    // Fondos por nombre una vez
    // (r173-07.9): colorValido() recorria
    // los ocho colores y el avatar los
    // volvia a recorrer para el fondo, por
    // avatar y render. El primero gana,
    // como contains/first.
    static let fondoPorNombre:
        [String: (rojo: Double, verde: Double,
                  azul: Double)] = {
        var salida: [String: (rojo: Double,
                              verde: Double,
                              azul: Double)] = [:]
        for color in colores
        where salida[color.nombre] == nil {
            salida[color.nombre] = (color.rojo,
                                    color.verde,
                                    color.azul)
        }
        return salida
    }()

    static func colorValido(_ guardado: String) -> String {
        if fondoPorNombre[guardado] != nil {
            return guardado
        }
        // En otra caja ASCII (r224-07.2):
        // «azul» caía al Ámbar por defecto
        // en vez de a su fondo.
        let canonico = opcionValida(
            guardado, en: colores.map(\.nombre),
            defecto: "")
        if !canonico.isEmpty { return canonico }
        switch guardado.utf8.prefix(65).count <= 64
            ? minusculasASCII(guardado) : "" {
        case "amarillo": return "Ámbar"
        case "naranja": return "Óxido"
        default: return "Ámbar"
        }
    }

    /// Nombre como lo guarda la consola (`Users.clean` del
    /// original): sin saltos ni tabuladores, recortado y de
    /// 32 bytes UTF-8 como mucho, cortado por carácter.
    /// Vacío queda vacío: quien crea o renombra lo rechaza.
    static func nombreLimpio(_ texto: String) -> String {
        // En flujo parando a los 32 bytes: un nombre
        // guardado enorme se transformaba entero y el
        // recorte recalculaba su largo en cada carácter
        // (cuadrático) en cada pantalla que lo enseña.
        var limpio = ""
        var bytes = 0
        var examinados = 0
        // Por escalares, como Users.clean (trim() de
        // Java y corte a 32 bytes soltando el último
        // punto de código): por grafemas un «e» +
        // marca combinante a caballo del tope se
        // perdía entera aquí y allí queda la «e», y
        // .whitespaces recortaba el NBSP que allí se
        // conserva (un nombre solo NBSP vale allí)
        // (r69).
        for escalar in texto.unicodeScalars {
            // Megas de espacios/controles al principio
            // se recorrían enteros en cada pantalla:
            // pasado esto no hay nombre útil.
            examinados += 1
            if examinados > 8192 { break }
            // Invisibles/bidi también, como el nombre de
            // Mii: un nombre solo BOM/ZWJ pasaba el
            // «no vacío» y se pintaba vacío en «¿Quién
            // juega?» y en la sala, y un U+202E disfrazaba
            // el nombre de otro jugador.
            // Sin String por escalar (r175-07.9):
            // se asignaba un String y se contaba
            // dos veces por escalar (hasta 8 192)
            // en cada pantalla que enseña el
            // nombre. Coste por rango, como el
            // resto; mismo limpio.
            let esEspacio = CharacterSet
                    .controlCharacters.contains(escalar)
                || ModsYTrucosAplicados.esInvisible(escalar)
            if limpio.isEmpty, esEspacio { continue }
            let coste = esEspacio ? 1
                : escalar.value < 0x80 ? 1
                : escalar.value < 0x800 ? 2
                : escalar.value < 0x10000 ? 3 : 4
            if bytes + coste > 32 { break }
            if esEspacio {
                limpio += " "
            } else {
                limpio.unicodeScalars.append(escalar)
            }
            bytes += coste
        }
        return ModKits.recortarJava(limpio)
    }

    /// Contador del original (`NameHint`): «5 de 10». Los
    /// juegos enseñan hasta 10 caracteres; un nombre más
    /// largo se guarda igual (hasta 32 bytes) y el juego
    /// puede cortarlo.
    // Puntos de código, no grafemas: un emoji con ZWJ
    // contaba 1 de 10 y el juego lo corta mucho antes
    // (como el apodo amiibo, r59). Y como NameHint:
    // trim() de Java sobre el texto crudo, sin el
    // tope de 32 bytes de clean —un nombre de 40
    // contaba «32 de 10» aquí y «40 de 10» allí, y
    // uno con NBSP en los bordes contaba de menos
    // (r69).
    private static func caracteresNombre(
        _ texto: String) -> Int {
        // Sin copia del recorte (r176-07.2):
        // recortarJava copiaba el pegado de
        // megas con blancos en los bordes y
        // se contaba entero, dos veces por
        // render (contador y largo). Cuenta
        // de escalares entre el primer y el
        // último > U+0020, como el trim de
        // Java; mismo número.
        var desdePrimero = 0
        var hastaUltimo = 0
        for escalar in texto.unicodeScalars {
            if desdePrimero == 0, escalar.value <= 0x20 {
                continue
            }
            desdePrimero += 1
            if escalar.value > 0x20 {
                hastaUltimo = desdePrimero
            }
        }
        return hastaUltimo
    }

    static func contadorNombre(_ texto: String) -> String {
        "\(caracteresNombre(texto)) de 10"
    }

    static func nombreLargoParaJuegos(_ texto: String) -> Bool {
        // Parada al pasar de 10 (r176-07.2):
        // el largo contaba el pegado entero
        // solo para mirar si pasaba de 10.
        var desdePrimero = 0
        for escalar in texto.unicodeScalars {
            if desdePrimero == 0, escalar.value <= 0x20 {
                continue
            }
            desdePrimero += 1
            if escalar.value > 0x20, desdePrimero > 10 {
                return true
            }
        }
        return false
    }
}

/// Mii editable. El dibujo desde el firmware propio y el render exacto de
/// consola llegan con esa pieza; aquí van las opciones del editor y una
/// vista previa dibujada por la app, sin fingir el render del firmware.
struct Mii: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var nombre: String
    var piel: String = "Clara"
    var peloEstilo: String = "Corto"
    var peloColor: String = "Negro"
    var ojos: String = "Normales"
    var cejas: String = "Normales"
    var nariz: String = "Normal"
    var boca: String = "Sonrisa"
    var gafas: String = "Sin gafas"
    var barba: String = "Sin barba"
    var altura: Double = 0.5
    var complexion: Double = 0.5
    var colorFavorito: String = "Verde"
    var origen: String = "Creado aquí"   // Creado aquí / Importado
    /// CharInfo real (MiiStore del original): ID de creación en hex y los
    /// campos por clave; vacío = aún solo las opciones de la vista previa.
    var createID: String = ""
    var campos: [String: Int] = [:]

    init(id: String = UUID().uuidString, nombre: String,
         piel: String = "Clara", peloEstilo: String = "Corto",
         peloColor: String = "Negro", ojos: String = "Normales",
         cejas: String = "Normales", nariz: String = "Normal",
         boca: String = "Sonrisa", gafas: String = "Sin gafas",
         barba: String = "Sin barba", altura: Double = 0.5,
         complexion: Double = 0.5, colorFavorito: String = "Verde",
         origen: String = "Creado aquí") {
        self.id = id; self.nombre = nombre; self.piel = piel
        self.peloEstilo = peloEstilo; self.peloColor = peloColor
        self.ojos = ojos; self.cejas = cejas; self.nariz = nariz
        self.boca = boca; self.gafas = gafas; self.barba = barba
        self.altura = altura; self.complexion = complexion
        self.colorFavorito = colorFavorito; self.origen = origen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = idFilaGuardado(
            c.decodeTolerante(String.self, forKey: .id))
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "Mii"
        // Campos de la vista previa ya en sus opciones,
        // como colorFavorito abajo: un valor guardado fuera
        // de la lista dejaba su selector en blanco (r49).
        piel = opcionValida(
            c.decodeTolerante(String.self, forKey: .piel)
                ?? "Clara",
            en: ["Muy clara", "Clara", "Media", "Morena", "Oscura"], defecto: "Clara")
        peloEstilo = opcionValida(
            c.decodeTolerante(String.self, forKey: .peloEstilo)
                ?? "Corto",
            en: ["Corto", "Largo", "Rizado", "Cresta", "Calvo", "Coleta"], defecto: "Corto")
        peloColor = opcionValida(
            c.decodeTolerante(String.self, forKey: .peloColor)
                ?? "Negro",
            en: ["Negro", "Castaño", "Rubio", "Rojo", "Gris", "Azul", "Rosa"], defecto: "Negro")
        ojos = opcionValida(
            c.decodeTolerante(String.self, forKey: .ojos)
                ?? "Normales",
            en: ["Normales", "Grandes", "Pequeños", "Cerrados", "Guiño"], defecto: "Normales")
        cejas = opcionValida(
            c.decodeTolerante(String.self, forKey: .cejas)
                ?? "Normales",
            en: ["Normales", "Gruesas", "Finas", "Arqueadas"], defecto: "Normales")
        nariz = opcionValida(
            c.decodeTolerante(String.self, forKey: .nariz)
                ?? "Normal",
            en: ["Normal", "Pequeña", "Grande", "Redonda"], defecto: "Normal")
        boca = opcionValida(
            c.decodeTolerante(String.self, forKey: .boca)
                ?? "Sonrisa",
            en: ["Sonrisa", "Abierta", "Seria", "Pequeña"], defecto: "Sonrisa")
        gafas = opcionValida(
            c.decodeTolerante(String.self, forKey: .gafas)
                ?? "Sin gafas",
            en: ["Sin gafas", "Redondas", "Cuadradas", "De sol"], defecto: "Sin gafas")
        barba = opcionValida(
            c.decodeTolerante(String.self, forKey: .barba)
                ?? "Sin barba",
            en: ["Sin barba", "Bigote", "Barba corta", "Barba larga"], defecto: "Sin barba")
        // A la rejilla 1/127 del deslizador y del
        // CharInfo (r247-07.1): un 0,501 guardado se
        // enseñaba «64 de 127», se aplicaba el byte 64
        // y el primer toque saltaba al paso vecino,
        // como la escala del editor en r246-07.1.
        altura = (acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .altura),
            defecto: 0.5, minimo: 0, maximo: 1) * 127)
            .rounded() / 127
        complexion = (acotadoGuardado(
            c.decodeTolerante(Double.self, forKey: .complexion),
            defecto: 0.5, minimo: 0, maximo: 1) * 127)
            .rounded() / 127
        // Los 12 del CharInfo; los nombres viejos eran los
        // 8 fondos de avatar y se traducen al favorito
        // cercano (sin esto, «Rojo» guardado volvía «Ámbar»
        // al reabrir y el selector quedaba en blanco).
        let favoritoGuardado = c.decodeTolerante(
            String.self, forKey: .colorFavorito) ?? "Verde"
        // En otra caja ASCII o con blanco en
        // los bordes es el mismo color
        // (r263-07.5), como las demás opciones
        // guardadas; el exacto de antes caía a
        // Verde y el nombre viejo en minúscula
        // no migraba. Los acentos mandan.
        let favoritoCanonico = opcionValida(
            favoritoGuardado,
            en: MiiCharInfo.coloresFavoritos,
            defecto: "")
        let viejoCanonico = opcionValida(
            favoritoGuardado,
            en: ["Ámbar", "Violeta", "Turquesa",
                 "Óxido"],
            defecto: "")
        colorFavorito = !favoritoCanonico.isEmpty
            ? favoritoCanonico
            : ["Ámbar": "Naranja", "Violeta": "Morado",
               "Turquesa": "Azul claro",
               "Óxido": "Rojo"][viejoCanonico] ?? "Verde"
        origen = c.decodeTolerante(String.self, forKey: .origen) ?? "Creado aquí"
        createID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .createID)
                ?? "", maximo: 64)
        // Por valor: un campo de otro tipo vaciaba todos
        // los campos CharInfo del Mii, no solo esa clave.
        campos = [:]
        for (clave, valor) in c.decodeTolerante(
            [String: ValorTolerante<Int>].self,
            forKey: .campos) ?? [:] {
            if let valor = valor.valor { campos[clave] = valor }
        }
    }
}

// MARK: - amiibo virtual (amiibo/*)

/// amiibo virtual por software, sin NFC fingido: importado del jugador o
/// añadido por nombre. El área de aplicación la lee el juego con el motor.
struct AmiiboVirtual: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var nombre: String
    var serie: String = ""
    var origen: String = "Por nombre"    // Por nombre / Importado
    var nombreArchivo: String? = nil
    var bookmark: Data? = nil
    var tieneFoto: Bool = false
    /// ID de amiibo (16 hex, AmiiboDb) y UID de la etiqueta (14 hex):
    /// de la lista offline o de un .bin importado (AmiiboBin).
    var amiiboID: String? = nil
    var uid: String? = nil
    /// Área de aplicación que traía un volcado descifrado (access ID
    /// de 8 hex y sus 0xD8 bytes en hex); nil si no traía.
    var areaAccess: String? = nil
    var areaHex: String? = nil

    init(id: String = UUID().uuidString, nombre: String,
         serie: String = "", origen: String = "Por nombre",
         nombreArchivo: String? = nil, bookmark: Data? = nil,
         tieneFoto: Bool = false) {
        self.id = id; self.nombre = nombre; self.serie = serie
        self.origen = origen; self.nombreArchivo = nombreArchivo
        self.bookmark = bookmark; self.tieneFoto = tieneFoto
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = idFilaGuardado(
            c.decodeTolerante(String.self, forKey: .id))
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "amiibo"
        serie = c.decodeTolerante(String.self, forKey: .serie) ?? ""
        origen = c.decodeTolerante(String.self, forKey: .origen) ?? "Por nombre"
        nombreArchivo = c.decodeTolerante(String.self, forKey: .nombreArchivo)
        // r148 (06-8): gemelo de bookmarkAcotado; uno de
        // MiB no resuelve y viajaba entero en cada guardado.
        bookmark = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmark))
        tieneFoto = c.decodeTolerante(Bool.self, forKey: .tieneFoto) ?? false
        amiiboID = c.decodeTolerante(String.self, forKey: .amiiboID)
        uid = c.decodeTolerante(String.self, forKey: .uid)
        areaAccess = c.decodeTolerante(String.self, forKey: .areaAccess)
        areaHex = c.decodeTolerante(String.self, forKey: .areaHex)
    }
}

// MARK: - Partidas, mods y trucos (app/Save*, mods/*)

/// Copia de partida registrada con fecha, por juego y por usuario.
/// El archivo es del jugador (selector + bookmark); restaurarla sobre la
/// partida viva lo hace el motor, y la pantalla lo declara.
struct CopiaPartida: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var juegoID: String
    var usuarioID: String
    var fecha: Date = Date()
    var nombre: String
    var origen: String = "Importada"     // Importada / Copia manual / Copiada de otro usuario
    var nombreArchivo: String? = nil
    var bookmark: Data? = nil
    var tamanoBytes: Int? = nil
    var restauradaEl: Date? = nil

    init(id: String = UUID().uuidString, juegoID: String,
         usuarioID: String, fecha: Date = Date(), nombre: String,
         origen: String = "Importada", nombreArchivo: String? = nil,
         bookmark: Data? = nil, tamanoBytes: Int? = nil,
         restauradaEl: Date? = nil) {
        self.id = id; self.juegoID = juegoID; self.usuarioID = usuarioID
        self.fecha = fecha; self.nombre = nombre; self.origen = origen
        self.nombreArchivo = nombreArchivo; self.bookmark = bookmark
        self.tamanoBytes = tamanoBytes; self.restauradaEl = restauradaEl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = idFilaGuardado(
            c.decodeTolerante(String.self, forKey: .id))
        juegoID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .juegoID) ?? "",
            maximo: 128)
        usuarioID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .usuarioID)
                ?? "", maximo: 128)
        // Sin fecha es la más vieja, no la de hoy: una
        // copia sin fecha se ordenaba como la más
        // reciente y era la candidata a restaurar (r71,
        // gemelo de fechaAnadido).
        // Futura tampoco: ganaba siempre como la más
        // reciente a restaurar (r74).
        // r262 (06-1): el centinela sobrevive al
        // guardado, como fechaAnadido (r220-07.3):
        // distantPast codificado volvía del suelo
        // de 1970 de fechaAcotada como fecha real
        // de 1970 en la fila. Epoch o antes es
        // «sin fecha», no 1970.
        fecha = c.decodeTolerante(
            Date.self, forKey: .fecha)
            .flatMap { $0.timeIntervalSince1970 > 0
                ? fechaAcotada($0) : nil }
            ?? .distantPast
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "Copia"
        origen = c.decodeTolerante(String.self, forKey: .origen) ?? "Importada"
        nombreArchivo = c.decodeTolerante(String.self, forKey: .nombreArchivo)
        // r148 (06-8): gemelo de bookmarkAcotado; uno de
        // MiB no resuelve y viajaba entero en cada guardado.
        bookmark = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmark))
        // r256 (06-1): un tamaño negativo guardado
        // es desconocido, no cero: max(0) lo volvía
        // «0 bytes» en la fila y un 0 que la
        // deduplicación de previas comparaba como
        // tamaño real. El 0 explícito sí se queda.
        tamanoBytes = c.decodeTolerante(Int.self, forKey: .tamanoBytes)
            .flatMap { $0 >= 0 ? $0 : nil }
        // r262 (06-1): idem restauradaEl: epoch o
        // antes salía «Restaurada el 1 ene 1970»
        // en vez de no haber restauración fechada.
        restauradaEl = c.decodeTolerante(
            Date.self, forKey: .restauradaEl)
            .flatMap { $0.timeIntervalSince1970 > 0
                ? fechaAcotada($0) : nil }
    }
}

struct ModJuego: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var juegoID: String
    var nombre: String
    var tipo: String                     // romfs / exefs / .pchtxt / IPS / Trucos / .mncf / zip / Carpeta
    var activado: Bool = true
    var nombreArchivo: String? = nil
    var bookmark: Data? = nil
    /// Disposición detectada al añadirlo (ModImporter del original):
    /// Atmosphère / Yuzu-Eden / Ryujinx / carpeta propia / SD / DLC.
    var disposicion: String? = nil
    /// Mod kit que lo convierte (ModKits) y su versión, si lo hay.
    var kitPort: String? = nil
    var kitVersion: String? = nil
    /// Entrada del catálogo «Get mods» del que vino, si vino de ahí.
    var catalogoID: String? = nil
    /// Un mod que toca código tiene su propia construcción en el original.
    var tocaCodigo: Bool { tipo == "exefs" || tipo == "IPS" || tipo == ".mncf" }

    init(id: String = UUID().uuidString, juegoID: String,
         nombre: String, tipo: String, activado: Bool = true,
         nombreArchivo: String? = nil, bookmark: Data? = nil) {
        self.id = id; self.juegoID = juegoID; self.nombre = nombre
        self.tipo = tipo; self.activado = activado
        self.nombreArchivo = nombreArchivo; self.bookmark = bookmark
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = idFilaGuardado(
            c.decodeTolerante(String.self, forKey: .id))
        juegoID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .juegoID) ?? "",
            maximo: 128)
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "Mod"
        tipo = c.decodeTolerante(String.self, forKey: .tipo) ?? "Carpeta"
        activado = c.decodeTolerante(Bool.self, forKey: .activado) ?? true
        nombreArchivo = c.decodeTolerante(String.self, forKey: .nombreArchivo)
        // r148 (06-8): gemelo de bookmarkAcotado; uno de
        // MiB no resuelve y viajaba entero en cada guardado.
        bookmark = bookmarkAcotado(
            c.decodeTolerante(Data.self, forKey: .bookmark))
        disposicion = c.decodeTolerante(String.self, forKey: .disposicion)
        kitPort = c.decodeTolerante(String.self, forKey: .kitPort)
        kitVersion = c.decodeTolerante(String.self, forKey: .kitVersion)
        catalogoID = c.decodeTolerante(String.self, forKey: .catalogoID)
    }
}

struct TrucoJuego: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var juegoID: String
    var nombre: String
    var activado: Bool = false
    var valorNumerico: String = ""
    var nombreArchivo: String? = nil
    var codigo: String? = nil   // líneas bajo [Nombre], para exportar igual

    init(id: String = UUID().uuidString, juegoID: String,
         nombre: String, activado: Bool = false,
         valorNumerico: String = "", nombreArchivo: String? = nil,
         codigo: String? = nil) {
        self.id = id; self.juegoID = juegoID; self.nombre = nombre
        self.activado = activado; self.valorNumerico = valorNumerico
        self.nombreArchivo = nombreArchivo; self.codigo = codigo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = idFilaGuardado(
            c.decodeTolerante(String.self, forKey: .id))
        juegoID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .juegoID) ?? "",
            maximo: 128)
        nombre = c.decodeTolerante(String.self, forKey: .nombre) ?? "Truco"
        activado = c.decodeTolerante(Bool.self, forKey: .activado) ?? false
        valorNumerico = c.decodeTolerante(String.self, forKey: .valorNumerico) ?? ""
        nombreArchivo = c.decodeTolerante(String.self, forKey: .nombreArchivo)
        codigo = c.decodeTolerante(String.self, forKey: .codigo)
    }
}

// MARK: - Peanuts Local (local/*)

/// Superficie de Peanuts Local: sala en la misma Wi-Fi. La red real
/// (Bonjour/UDP y protocolo compatible con Android) espera al motor;
/// preparar una sala aquí no finge estar conectado.
struct AjustesLocal: Codable, Equatable {
    var nombreSala: String = "Sala de Peanuts"
    var idJugador: String = ""
    var maxJugadores: Int = 8
    var relojDelAnfitrion: Bool = true
    var paquetesGrandesPorSala: Bool = true
    /// Solo de esta sesión: no se guarda (fuera de CodingKeys) y al
    /// decodificar siempre vuelve a false, aunque un JSON viejo la trajera.
    var salaPreparada: Bool = false
    var codigoUnion: String = ""
    /// Arranque armado: "anfitrion" o "unirse" (LocalStart del
    /// original); el endpoint elegido al unirse, "a.b.c.d:puerto".
    var rol: String = "anfitrion"
    var endpointUnion: String = ""

    private enum CodingKeys: String, CodingKey {
        case nombreSala, idJugador, maxJugadores, relojDelAnfitrion
        case paquetesGrandesPorSala, codigoUnion, rol, endpointUnion
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nombreSala = c.decodeTolerante(String.self, forKey: .nombreSala) ?? "Sala de Peanuts"
        idJugador = c.decodeTolerante(String.self, forKey: .idJugador) ?? ""
        maxJugadores = min(8, max(1,
            c.decodeTolerante(Int.self, forKey: .maxJugadores) ?? 8))
        relojDelAnfitrion = c.decodeTolerante(Bool.self, forKey: .relojDelAnfitrion) ?? true
        paquetesGrandesPorSala = c.decodeTolerante(Bool.self, forKey: .paquetesGrandesPorSala) ?? true
        salaPreparada = false
        codigoUnion = c.decodeTolerante(String.self, forKey: .codigoUnion) ?? ""
        rol = c.decodeTolerante(String.self, forKey: .rol) ?? "anfitrion"
        endpointUnion = c.decodeTolerante(String.self, forKey: .endpointUnion) ?? ""
    }
}

// MARK: - Estado de superficie completo

/// Todo lo de esta tanda, persistido en el JSON propio de la app.
struct EstadoSuperficie: Codable, Equatable {
    var disposicionGlobal = DisposicionTactil()
    var disposicionesPorJuego: [String: DisposicionTactil] = [:]
    var usuarios: [Usuario] = [Usuario(nombre: "Jugador 1")]
    var usuarioActivoID: String? = nil
    var usuarioPorJuego: [String: String] = [:]
    var preguntarQuienJuega: Bool = false
    var miis: [Mii] = []
    var amiibos: [AmiiboVirtual] = []
    var amiiboPorJuego: [String: String] = [:]
    /// Cuando un juego busca un amiibo (`amiibo_when` del
    /// original): 0 sugerir uno mío, 1 solo encender la
    /// pestaña, 2 colocar el último al momento.
    var amiiboCuando: Int = 0
    var copiasPartida: [CopiaPartida] = []
    var mods: [ModJuego] = []
    var trucos: [TrucoJuego] = []
    var local = AjustesLocal()

    /// Ids de usuario remapeados al decodificar
    /// (viejo → nuevo), solo en memoria y fuera de
    /// CodingKeys, como salaPreparada: la foto vive en
    /// un archivo nombrado por el id viejo y la Tienda
    /// lo renombra al cargar (r103, 06-9); sin esto el
    /// usuario conservaba tieneFoto y perdía su foto
    /// en silencio, con el archivo huérfano para
    /// siempre.
    struct RemapeoFoto: Equatable {
        var viejo: String
        var nuevo: String
    }
    var fotosRemapeadas: [RemapeoFoto] = []

    private enum CodingKeys: String, CodingKey,
        CaseIterable { // r262 (06-4)
        case disposicionGlobal, disposicionesPorJuego
        case usuarios, usuarioActivoID, usuarioPorJuego
        case preguntarQuienJuega, miis, amiibos
        case amiiboPorJuego, amiiboCuando, copiasPartida
        case mods, trucos, local
    }

    init() {}

    /// Diccionario por juego acotado a 10k claves en orden
    /// determinista (una biblioteca real no llega).
    private static func acotado<V>(_ dict: [String: V])
        -> [String: V] {
        guard dict.count > 10_000 else { return dict }
        // r147 (06-7): ordenar todas las claves (millones
        // en un estado artesanal de 64 MiB, con prefijo
        // común largo) para quedarse con 10.000 era
        // n log n comparaciones caras al arrancar.
        // Selección parcial (quickselect) de las 10.000
        // menores y ordenación solo de esas: el conjunto
        // retenido es el mismo.
        var claves = Array(dict.keys)
        var lo = 0
        var hi = claves.count - 1
        let corte = 10_000
        // r149 (06-7, sospecha): pivote central sobre el
        // orden del diccionario -- ese orden depende de la
        // semilla hash del proceso, así que un estado
        // artesanal no puede forzar el peor caso de forma
        // fiable; aun así, si las particiones se degradan
        // se ordena entero y el conjunto retenido es el
        // mismo. Sin verificar en dispositivo.
        var particiones = 0
        while lo < hi {
            particiones += 1
            if particiones > 64 {
                claves.sort(by: antesUTF16)
                break
            }
            let pivote = claves[(lo + hi) / 2]
            var i = lo
            var j = hi
            while i <= j {
                while antesUTF16(claves[i], pivote) { i += 1 }
                while antesUTF16(pivote, claves[j]) { j -= 1 }
                if i <= j {
                    claves.swapAt(i, j)
                    i += 1
                    j -= 1
                }
            }
            if corte <= j {
                hi = j
            } else if corte >= i {
                lo = i
            } else {
                break
            }
        }
        // r151 (06-1): las 10.000 retenidas se ordenaban para
        // insertarlas en un diccionario, donde el orden de
        // inserción no es el veredicto (gemelo de r150 06-7 en
        // acotadoIDs). Mismo conjunto retenido, sin ordenar.
        return Dictionary(uniqueKeysWithValues:
            claves.prefix(corte).map {
                ($0, dict[$0]!)
            })
    }

    /// Diccionario id→id con claves y valores acotados:
    /// una clave de MiB se comparaba en cada búsqueda.
    /// La clave larga se descarta, no se recorta:
    /// recortarla la convertía en otra clave —dos claves
    /// que solo difieren tras el byte 128 colisionaban y
    /// ganaba la que el orden del diccionario pusiera
    /// última, y una clave «<title ID>» seguida de un
    /// grafema enorme de marcas combinadas recortaba
    /// justo al title ID real y le asignaba el usuario/
    /// amiibo de otra fila—, como ya hacía
    /// diccionarioAcotado con los interruptores (r53).
    /// Clave de juego canónica (r221-07.1): el id de la
    /// biblioteca normaliza el hex16 a mayúsculas al
    /// decodificar, pero estos diccionarios por juego
    /// guardaban la clave tal cual; una clave en
    /// minúsculas de un estado viejo/restaurado no casaba
    /// nunca con `juego.id` y la disposición/usuario/
    /// amiibo de ese juego se perdía en silencio (y al
    /// guardar otra vez nacía la clave gemela en
    /// mayúsculas, con la vieja colgando). Como los
    /// huérfanos de r220-07.2. Un SINID-… no se toca.
    private static func claveJuegoCanonica(
        _ clave: String) -> String {
        clave.utf8.prefix(17).count == 16
            && clave.utf8.allSatisfy({
                (48...57).contains($0)
                    || (65...70).contains($0)
                    || (97...102).contains($0)
            }) ? mayusculasASCII(clave) : clave
    }

    private static func acotadoIDs(
        _ dict: [String: String]) -> [String: String] {
        var salida: [String: String] = [:]
        // r150 (06-7): sin ordenar las claves (hasta 10.000, con
        // prefijo común largo, en cada arranque) para insertarlas
        // en un diccionario: el orden de inserción no es el
        // veredicto y el conjunto retenido es el mismo que
        // acotado ya eligió. Reserva por la misma cota.
        salida.reserveCapacity(min(dict.count, 10_000))
        // Tope de clave 1024, el del id de juego al
        // decodificar (un SINID-<nombre largo> pasa de
        // 128 y su fila se perdía al recargar); el valor
        // largo también fuera sin recortar: «<UUID>» más
        // un grafema enorme recortaba justo al UUID real.
        // Por pares y topes por prefijo
        // (r174-07.10): se hasheaba la
        // clave otra vez en dict[clave]
        // por entrada (hasta 10 000) y
        // utf8.count recorría claves y
        // valores de megas enteros al
        // arrancar solo para rechazarlos
        // por largo. Mismo conjunto.
        for (clave, valor) in acotado(dict)
        where !clave.isEmpty
            && clave.utf8.prefix(1025).count <= 1024
            && valor.utf8.prefix(129).count <= 128 {
            // La canónica manda si vienen las dos
            // formas (r221-07.1): el orden del
            // diccionario no decide qué usuario/
            // amiibo queda asignado al juego.
            let canonica = claveJuegoCanonica(clave)
            if canonica == clave
                || salida[canonica] == nil {
                salida[canonica] = valor
            }
        }
        return salida
    }

    // Tolerante a campos nuevos, como el resto del estado guardado.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // r262 (06-4): superficie presente pero
        // sin ninguna clave conocida ({}) no es
        // una superficie vieja —la vieja omite la
        // clave entera—: decodificaba a defectos
        // (Jugador 1, sin mods/copias) y el
        // principal ganaba al .bak bueno. Lanza,
        // y EstadoGuardado lo manda al .bak.
        guard CodingKeys.allCases.contains(where: {
            c.contains($0)
                && !((try? c.decodeNil(forKey: $0))
                     ?? false)
        }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "superficie sin claves"))
        }
        disposicionGlobal = c.decodeTolerante(DisposicionTactil.self, forKey: .disposicionGlobal) ?? DisposicionTactil()
        // Por valor: una disposición rota de un juego
        // vaciaba las disposiciones de todos los juegos.
        disposicionesPorJuego = [:]
        for (clave, disposicion) in Self.acotado(
            c.decodeTolerante(
                [String: ValorTolerante<DisposicionTactil>].self,
                forKey: .disposicionesPorJuego) ?? [:]) {
            // Topes por prefijo (r175-07.6):
            // utf8.count recorría enteros clave,
            // createID, hex de amiibo y código de
            // truco de megas para rechazarlos por
            // largo al decodificar. Mismos veredictos.
            // Clave larga fuera, no recortada a otra
            // clave (ver acotadoIDs, r53).
            if let disposicion = disposicion.valor,
               !clave.isEmpty,
               clave.utf8.prefix(1025).count <= 1024 {
                // Canónica como acotadoIDs
                // (r221-07.1), y manda si vienen
                // las dos formas.
                let canonica =
                    Self.claveJuegoCanonica(clave)
                if canonica == clave
                    || disposicionesPorJuego[canonica]
                        == nil {
                    disposicionesPorJuego[canonica] =
                        disposicion
                }
            }
        }
        // Máximo 8 y nunca cero: sin primer usuario no hay
        // partida ni «¿Quién juega?» que valga.
        // Por fila en todas las listas de superficie, como
        // la biblioteca (r29) y los diccionarios (r38):
        // una fila que no es un objeto tumbaba la lista
        // entera (todos los usuarios/Miis/amiibos/copias/
        // mods/trucos) en vez de solo esa fila. Ausente o
        // de otro tipo sigue dando la lista vacía y, en
        // usuarios, el «Jugador 1» de abajo.
        let usuariosGuardados = sinDuplicados(
            c.decodeListaTolerante(Usuario.self,
                                   forKey: .usuarios))
        usuarios = usuariosGuardados.isEmpty
            ? [Usuario(nombre: "Jugador 1")]
            : Array(usuariosGuardados.prefix(8))
        // r256 (06-1): «» es sin activo, como
        // ausente; quedaba guardado y remapear lo
        // conservaba tal cual en cada guardado.
        usuarioActivoID = textoAcotado(
            c.decodeTolerante(String.self, forKey: .usuarioActivoID),
            maximo: 128)
            .flatMap { $0.isEmpty ? nil : $0 }
        usuarioPorJuego = Self.acotadoIDs(
            c.decodeDiccionarioTolerante(
                forKey: .usuarioPorJuego))
        preguntarQuienJuega = c.decodeTolerante(Bool.self, forKey: .preguntarQuienJuega) ?? false
        miis = Array(sinDuplicados(
            c.decodeListaTolerante(Mii.self, forKey: .miis))
            .prefix(100))
        amiibos = Array(sinDuplicados(
            c.decodeListaTolerante(AmiiboVirtual.self,
                                   forKey: .amiibos))
            .prefix(10_000))
        amiiboPorJuego = Self.acotadoIDs(
            c.decodeDiccionarioTolerante(
                forKey: .amiiboPorJuego))
        amiiboCuando = min(2, max(0,
            c.decodeTolerante(Int.self, forKey: .amiiboCuando) ?? 0))
        // Topes de filas como en la biblioteca: cientos de
        // miles de filas mínimas en 64 MiB congelaban cada
        // lista y cada guardado.
        copiasPartida = Array(sinDuplicados(
            c.decodeListaTolerante(CopiaPartida.self,
                                   forKey: .copiasPartida))
            .prefix(10_000))
        mods = Array(sinDuplicados(
            c.decodeListaTolerante(ModJuego.self, forKey: .mods))
            .prefix(10_000))
        trucos = Array(sinDuplicados(
            c.decodeListaTolerante(TrucoJuego.self,
                                   forKey: .trucos))
            .prefix(10_000))
        local = c.decodeTolerante(AjustesLocal.self, forKey: .local) ?? AjustesLocal()
        // Saneado de datos viejos que sinDuplicados no cubre:
        // nombres con controles, referencias a usuarios o
        // amiibo que ya no están, create ID de Mii repetido
        // (la base del motor lo listaba dos veces) y hex de
        // amiibo en mayúsculas (su carpeta propia es la
        // misma y la colección lo duplicaba al reimportar).
        var uidsVistos: Set<String> = []
        var nombresVistos: Set<String> = []
        for i in usuarios.indices {
            let limpio = Usuario.nombreLimpio(usuarios[i].nombre)
            var nombre = limpio.isEmpty
                ? "Jugador \(i + 1)" : limpio
            // Duplicado tras limpiar (caja, recorte a
            // 32 bytes o el «Jugador N» de un vacío):
            // crear/renombrar lo prohíbe porque no se
            // distinguen en «¿Quién juega?», pero el
            // estado guardado los dejaba tal cual y
            // renombrar a cualquiera de los dos
            // chocaba con el otro (r73).
            // Bajado una vez (r178-07.8): el
            // mismo nombre se bajaba para mirar
            // y otra vez para guardar, y el
            // candidato aceptado una tercera.
            var nombreBajado = nombre.lowercased()
            if nombresVistos.contains(nombreBajado) {
                var n = 2
                while true {
                    let sufijo = " \(n)"
                    let candidato = Usuario.nombreLimpio(
                        textoAcotado(nombre, maximo:
                            32 - sufijo.utf8.count) + sufijo)
                    let candidatoBajado =
                        candidato.lowercased()
                    if !nombresVistos.contains(
                        candidatoBajado) {
                        nombre = candidato
                        nombreBajado = candidatoBajado
                        break
                    }
                    n += 1
                }
            }
            nombresVistos.insert(nombreBajado)
            usuarios[i].nombre = nombre
            usuarios[i].color = Usuario.colorValido(usuarios[i].color)
            // Un ID que no es UUID ni 32 hex no tiene carpeta
            // propia: RutasJuego lo mandaba a la partida base
            // compartida y DM_USERS lo saltaba (el motor
            // jugaba como el primer usuario). Gana uno nuevo
            // y sus referencias se remapean, no se pierden.
            // Tampoco vale repetir el UID de otro con otra
            // forma (mayúsculas o sin guiones: sinDuplicados
            // mira el texto tal cual y los dos compartían
            // carpeta de partida y el motor dejaba fuera al
            // segundo), ni el UID a cero, ni el fijo del
            // primer usuario en otro que no sea el primero
            // (su partida es la base, la del primero).
            let id = usuarios[i].id
            // r151 (06-7): un id guardado de megas se copiaba sin
            // guiones y se bajaba entero para rechazarlo por
            // largo (y quedaba retenido en uidsVistos). Un hex32
            // válido sale de a lo sumo 32 escalares (cada uno
            // baja a al menos uno), 128 bytes sin guiones; más
            // que eso no puede casar. Mismo veredicto.
            let hex32 = id.utf8.lazy.filter { $0 != 0x2D }
                    .prefix(129).count <= 128
                ? id.replacingOccurrences(of: "-", with: "")
                    .lowercased()
                : ""
            let canonicoValido = hex32.count == 32
                && hex32.allSatisfy({ $0.isASCII && $0.isHexDigit })
                && hex32 != String(repeating: "0", count: 32)
                && (i == 0
                    || hex32 != "78626c000000000153574e4154495645")
                && uidsVistos.insert(hex32).inserted
            if !canonicoValido {
                let nuevo = UUID().uuidString
                usuarios[i].id = nuevo
                // Su foto se renombra con él (06-9),
                // salvo que otro usuario conserve el id
                // viejo (repetido en otra forma): esa
                // foto es de quien lo conserva y
                // renombrarla se la quitaba.
                if !usuarios.contains(where: { $0.id == id }) {
                    fotosRemapeadas.append(
                        RemapeoFoto(viejo: id, nuevo: nuevo))
                }
                if usuarioActivoID == id { usuarioActivoID = nuevo }
                for clave in usuarioPorJuego.keys
                where usuarioPorJuego[clave] == id {
                    usuarioPorJuego[clave] = nuevo
                }
                for j in copiasPartida.indices
                where copiasPartida[j].usuarioID == id {
                    copiasPartida[j].usuarioID = nuevo
                }
                uidsVistos.insert(nuevo.replacingOccurrences(
                    of: "-", with: "").lowercased())
            }
        }
        // Referencia en otra forma del mismo UUID
        // (r221-07.2): el id de usuario se acepta como
        // hex32 con o sin guiones y en cualquier caja
        // (arriba), pero las referencias se casaban por
        // texto exacto; un usuarioActivoID/usuarioPorJuego/
        // copia guardados en minúsculas o sin guiones no
        // casaban con el id conservado y mandaba el
        // primer usuario (otra partida) o la referencia
        // se filtraba como colgante. Igual miiID y
        // amiiboPorJuego. Solo si el equivalente es
        // único: con dos ids equivalentes no se adivina.
        func hex32Equivalente(_ id: String) -> String? {
            guard id.utf8.prefix(129).count <= 128
            else { return nil }
            let hex = id.replacingOccurrences(
                of: "-", with: "").lowercased()
            return hex.count == 32
                && hex.allSatisfy({
                    $0.isASCII && $0.isHexDigit
                }) ? hex : nil
        }
        func remapear(_ referencia: String?,
                      entre ids: [String]) -> String? {
            guard let referencia,
                  !ids.contains(referencia),
                  let hex = hex32Equivalente(referencia)
            else { return referencia }
            let equivalentes = ids.filter {
                hex32Equivalente($0) == hex
            }
            return equivalentes.count == 1
                ? equivalentes[0] : referencia
        }
        let idsDeUsuarios = usuarios.map(\.id)
        usuarioActivoID = remapear(
            usuarioActivoID, entre: idsDeUsuarios)
        for clave in usuarioPorJuego.keys {
            usuarioPorJuego[clave] = remapear(
                usuarioPorJuego[clave],
                entre: idsDeUsuarios)
        }
        for j in copiasPartida.indices {
            copiasPartida[j].usuarioID = remapear(
                copiasPartida[j].usuarioID,
                entre: idsDeUsuarios)
                ?? copiasPartida[j].usuarioID
        }
        let idsDeMiis = miis.map(\.id)
        for i in usuarios.indices {
            usuarios[i].miiID = remapear(
                usuarios[i].miiID, entre: idsDeMiis)
        }
        let idsDeAmiibos = amiibos.map(\.id)
        for clave in amiiboPorJuego.keys {
            amiiboPorJuego[clave] = remapear(
                amiiboPorJuego[clave],
                entre: idsDeAmiibos)
        }
        let idsUsuarios = Set(usuarios.map(\.id))
        usuarioPorJuego = usuarioPorJuego.filter {
            idsUsuarios.contains($0.value)
        }
        // r262 (06-3): el activo en blanco o de un
        // usuario que ya no está era la única
        // referencia sin filtrar (por juego, miiID
        // y amiibo sí): caía al primero al usarlo
        // pero quedaba guardado tal cual en cada
        // guardado, como el «» de r256 (06-1).
        if let activo = usuarioActivoID,
           !idsUsuarios.contains(activo) {
            usuarioActivoID = nil
        }
        var createIDs: Set<String> = []
        for i in miis.indices {
            // Nombre como lo lee el CharInfo: uno guardado
            // con controles o larguísimo se enseñaba tal
            // cual y la base llevaba otro distinto.
            miis[i].nombre = MiiCharInfo.nombreLimpio(miis[i].nombre)
            // Solo campos CharInfo conocidos y en rango: un
            // diccionario guardado enorme viajaba entero en
            // el estado y al compartir el Mii.
            miis[i].campos = Dictionary(
                uniqueKeysWithValues: MiiCharInfo.campos
                    .compactMap { campo in
                        miis[i].campos[campo.clave].map {
                            (campo.clave,
                             max(campo.minimo,
                                 min(campo.maximo, $0)))
                        }
                    })
            // Create ID válido y único, asignado una vez al
            // decodificar: sin él, guardarBase inventaba uno
            // nuevo en cada escritura y el motor veía otro
            // Mii cada vez; duplicado, el segundo se borraba
            // de la lista en vez de ganar ID propio.
            // r151 (06-7): como el id de usuario, un createID de
            // megas se bajaba entero para rechazarlo por largo;
            // más de 128 bytes no puede bajar a 32 hex ASCII.
            let create = miis[i].createID.utf8
                    .prefix(129).count <= 128
                ? miis[i].createID.lowercased() : ""
            // r266 (06-1): el create ID a cero
            // no es un Mii (asegurarCharInfo lo
            // rechaza y deriva otro en cada
            // copia); el saneado lo conservaba
            // y el estado guardaba un cero que
            // el motor nunca veia. Como el UID
            // de usuario a cero de arriba.
            if create.count == 32,
               create.allSatisfy({ $0.isASCII && $0.isHexDigit }),
               create != String(repeating: "0", count: 32),
               createIDs.insert(create).inserted {
                miis[i].createID = create
            } else {
                var nuevo = MiiCharInfo.createIDNuevo()
                while !createIDs.insert(nuevo).inserted {
                    nuevo = MiiCharInfo.createIDNuevo()
                }
                miis[i].createID = nuevo
            }
            miis[i].altura = min(1, max(0,
                miis[i].altura.isFinite ? miis[i].altura : 0.5))
            miis[i].complexion = min(1, max(0,
                miis[i].complexion.isFinite ? miis[i].complexion : 0.5))
        }
        for i in amiibos.indices {
            // Hex con su largo exacto o nada: un ID/UID
            // tocado hacía que colocar fallara sin motivo
            // visible y un areaHex enorme viajaba entero
            // en el estado aunque la descripción lo rechace.
            func hexValido(_ texto: String?, _ largo: Int)
                -> String? {
                // r151 (06-6): count segmentaba grafemas de un
                // areaHex artesanal de megas para rechazarlo por
                // largo. Un hex válido es ASCII: bytes y grafemas
                // cuentan igual en él y lo no ASCII no es hex.
                guard let texto,
                      texto.utf8.prefix(largo + 1).count
                          == largo,
                      texto.utf8.allSatisfy({
                          ($0 >= 48 && $0 <= 57)
                              || ($0 >= 65 && $0 <= 70)
                              || ($0 >= 97 && $0 <= 102)
                      })
                else { return nil }
                return texto.lowercased()
            }
            // El ID como AmiiboDb.id del original:
            // trim() de Java, minúsculas y «0x» fuera.
            // Un estado restaurado/editado con
            // « 0x0101… » perdía aquí su amiiboID (sin
            // foto ni colocar) y allí se normaliza y
            // la figura sigue siendo la suya (r69).
            // Tope antes de bajar (r177-07.2): un
            // amiiboID guardado de megas se recortaba
            // copiando y se bajaba entero para que
            // hexValido lo rechazara por no medir 16.
            // Válido son 16 hex y un «0x» opcional:
            // 18 escalares como mucho, 72 bytes
            // recortados; lowercased no borra
            // escalares, así que más ya era nil.
            var idCrudo = amiibos[i].amiiboID.flatMap {
                crudo -> String? in
                let recortado = ModKits
                    .recortarJavaTrozo(crudo[...])
                guard recortado.utf8.prefix(73).count
                        <= 72 else { return nil }
                return String(recortado).lowercased()
            }
            if idCrudo?.hasPrefix("0x") == true {
                idCrudo = String(idCrudo!.dropFirst(2))
            }
            amiibos[i].amiiboID = hexValido(idCrudo, 16)
            amiibos[i].uid = hexValido(amiibos[i].uid, 14)
            amiibos[i].areaAccess = hexValido(
                amiibos[i].areaAccess, 8)
            // r266 (06-2): access a cero es sin
            // area (leerVolcado lo descarta);
            // el saneado lo conservaba y la
            // descripcion emitia area=00000000
            // con su areaHex. Al caer a nil, el
            // areaHex cae con el, abajo.
            if amiibos[i].areaAccess == "00000000" {
                amiibos[i].areaAccess = nil
            }
            amiibos[i].areaHex = hexValido(
                amiibos[i].areaHex, 0xD8 * 2)
            if amiibos[i].areaAccess == nil {
                amiibos[i].areaHex = nil
            }
        }
        // r224 (06-3): dos filas con el mismo ID+UID (id de
        // fila distinto) pasaban sinDuplicados, que mira
        // solo el id de fila: comparten carpeta propia, y
        // borrar una borraba la carpeta de la otra, que
        // quedaba sin areas. La importacion ya da el
        // repetido por yaEstaba; al decodificar manda la
        // primera y amiiboPorJuego se remapea a ella. Sin
        // ID o sin UID no hay identidad que repetir.
        do {
            var vistos: [String: String] = [:]
            var unicos: [AmiiboVirtual] = []
            unicos.reserveCapacity(amiibos.count)
            for amiibo in amiibos {
                if let idAmiibo = amiibo.amiiboID,
                   let uid = amiibo.uid {
                    let clave = idAmiibo + "-" + uid
                    if let guardado = vistos[clave] {
                        for juego in amiiboPorJuego.keys
                        where amiiboPorJuego[juego]
                            == amiibo.id {
                            amiiboPorJuego[juego] = guardado
                        }
                        continue
                    }
                    vistos[clave] = amiibo.id
                }
                unicos.append(amiibo)
            }
            amiibos = unicos
        }
        // Textos y marcadores con su largo de verdad: las
        // filas tenían tope, pero un nombre/código/marcador
        // de megas en una fila viajaba entero en cada
        // guardado y cada lista que lo enseña, y el estado
        // pasaba del tope de carga (al reabrir mandaba el
        // .bak viejo y se perdía lo nuevo).
        func corto(_ texto: String, _ maximo: Int) -> String {
            // Por bytes, no por grafemas: prefix(n)
            // conserva entero un grafema de megas de
            // marcas combinadas (1 Character) y el
            // nombre viajaba entero en cada guardado
            // hasta pasar el tope de carga (r54).
            textoAcotado(texto, maximo: maximo)
        }
        func cortoOpcional(_ texto: String?,
                           _ maximo: Int) -> String? {
            texto.map { corto($0, maximo) }
        }
        // Nombre solo visible: bidi/invisibles fuera
        // (r74); ids, nombreArchivo y claves máquina
        // siguen con corto a secas.
        func cortoSeguro(_ texto: String,
                         _ maximo: Int) -> String {
            textoSeguroAcotado(texto, maximo: maximo)
        }
        func cortoSeguroOpcional(_ texto: String?,
                                 _ maximo: Int) -> String? {
            texto.map { cortoSeguro($0, maximo) }
        }
        // r260 (05-2/06-1): «en blanco» no es «vacío»:
        // cortoSeguro vuelve invisible en « » y los
        // campos máquina (corto) conservan el ZWSP, así
        // que el isEmpty de r256/r227 dejaba nombre/
        // origen en blanco y kitPort de solo invisibles
        // contando como con kit, gemelo del companion
        // de r256 (05-1) que sí recorta blancos.
        func enBlanco(_ texto: String) -> Bool {
            // r265 (05-3): U+2800/U+FFFC se
            // pintan en blanco sin ser blanco
            // (KitsPnk r120) y nombreVisibleSeguro
            // no los vuelve espacio: un nombre/
            // valor de solo eso salia en blanco
            // igual que el de solo invisibles.
            texto.unicodeScalars.allSatisfy({
                CharacterSet.whitespaces.contains($0)
                    || $0.value == 0x2800
                    || $0.value == 0xFFFC
            })
        }
        func opcionalNoBlanco(_ texto: String?,
                              _ maximo: Int) -> String? {
            cortoOpcional(texto, maximo).flatMap {
                enBlanco(cortoSeguro($0, maximo))
                    ? nil : $0
            }
        }
        func marcadorValido(_ datos: Data?) -> Data? {
            // r262 (05-2): marcador vacío no es
            // marcador: contaba como presente (el
            // mod no decía «sin archivo» y al
            // escenificar moría con «ya no
            // resuelve» en vez del aviso de la
            // lista vieja; copia/amiibo igual).
            // Vacío es ausente, como r256.
            guard let datos, !datos.isEmpty,
                  datos.count <= 64 * 1024
            else { return nil }
            return datos
        }
        for i in miis.indices {
            miis[i].piel = corto(miis[i].piel, 32)
            miis[i].peloEstilo = corto(miis[i].peloEstilo, 32)
            miis[i].peloColor = corto(miis[i].peloColor, 32)
            miis[i].ojos = corto(miis[i].ojos, 32)
            miis[i].cejas = corto(miis[i].cejas, 32)
            miis[i].nariz = corto(miis[i].nariz, 32)
            miis[i].boca = corto(miis[i].boca, 32)
            miis[i].gafas = corto(miis[i].gafas, 32)
            miis[i].barba = corto(miis[i].barba, 32)
            // r269 (07-1): origen es lista cerrada,
            // como el resto de opciones guardadas;
            // un valor restaurado en otro idioma o
            // inventado se enseñaba crudo.
            miis[i].origen = opcionValida(
                cortoSeguro(miis[i].origen, 32),
                en: ["Creado aquí", "Importado"],
                defecto: "Creado aquí")
        }
        for i in amiibos.indices {
            // Vacío es el defecto de al decodificar
            // (r227-07.5): nombre «» salía fila en blanco
            // y asignado sin nombre en vez de «Ninguno»,
            // origen «» abría el detalle con « · » y
            // nombreArchivo «» lo cerraba igual.
            amiibos[i].nombre = cortoSeguro(amiibos[i].nombre, 64)
            if enBlanco(amiibos[i].nombre) { // r260 (06-1)
                amiibos[i].nombre = "amiibo"
            }
            amiibos[i].serie = cortoSeguro(amiibos[i].serie, 64)
            if enBlanco(amiibos[i].serie) {
                amiibos[i].serie = "" // r260 (06-1): sin serie
            }
            // r269 (07-1): idem; una variante de
            // «De la lista» no casaba con la
            // comparación exacta y duplicaba el
            // amiibo en vez de reutilizarlo.
            amiibos[i].origen = opcionValida(
                cortoSeguro(amiibos[i].origen, 64),
                en: ["Por nombre", "De la lista",
                     "Importado",
                     "Importado (con sus datos de juego)",
                     "Importado (los datos de la figura quedan en tu archivo)"],
                defecto: "Por nombre")
            amiibos[i].nombreArchivo = opcionalNoBlanco(
                amiibos[i].nombreArchivo, 256) // r260 (06-1)
            amiibos[i].bookmark = marcadorValido(
                amiibos[i].bookmark)
        }
        // juegoID canónico como las claves por juego
        // (r222-07.1, gemelo de r221-07.1): un hex16 en
        // minúsculas guardado no casaba con juego.id y
        // la copia/mod/truco quedaba invisible y sin
        // aplicar, colgando de un juego que sí está.
        for i in copiasPartida.indices {
            copiasPartida[i].juegoID =
                Self.claveJuegoCanonica(
                    copiasPartida[i].juegoID)
            // r256 (06-1): vacío es el defecto de al
            // decodificar, como en amiibo (r227):
            // nombre «» salía fila en blanco, origen
            // «» cerraba el detalle con « · » y
            // nombreArchivo «» casaba como archivo
            // compartido con cualquier otra copia
            // «» al borrar (clave vacía igual),
            // dejando el archivo huérfano.
            copiasPartida[i].nombre = cortoSeguro(
                copiasPartida[i].nombre, 128)
            if enBlanco(copiasPartida[i].nombre) { // r260 (06-1)
                copiasPartida[i].nombre = "Copia"
            }
            // r269 (08-2): idem; una variante de
            // «Automática antes de restaurar» no
            // casaba con esCopiaPropia ni con la
            // candidata previa.
            copiasPartida[i].origen = opcionValida(
                cortoSeguro(copiasPartida[i].origen, 64),
                en: ["Importada", "Copia manual",
                     "Copia de seguridad",
                     "Automática antes de restaurar",
                     "Copiada de otro usuario",
                     "Copiada de otro usuario (copia de seguridad)"],
                defecto: "Importada")
            copiasPartida[i].nombreArchivo =
                opcionalNoBlanco(
                    copiasPartida[i].nombreArchivo,
                    256) // r260 (06-1)
            copiasPartida[i].bookmark = marcadorValido(
                copiasPartida[i].bookmark)
        }
        for i in mods.indices {
            mods[i].juegoID = Self.claveJuegoCanonica(
                mods[i].juegoID)
            // r256 (05-2): vacío es ausente/defecto,
            // como en amiibo (r227): kitPort «» no
            // es nil y el mod contaba como con kit
            // (nota de receta y puerta de contenido
            // conKit) sin traer ninguno; nombre/
            // tipo «» salían en blanco y el resto
            // cerraba el detalle con « · ».
            mods[i].nombre = cortoSeguro(mods[i].nombre, 128)
            if enBlanco(mods[i].nombre) { // r260 (05-2)
                mods[i].nombre = "Mod"
            }
            // r269 (08-3): tipo es lista cerrada;
            // «EXEFS» restaurado no contaba como
            // toca código y se enseñaba crudo.
            mods[i].tipo = opcionValida(
                corto(mods[i].tipo, 32),
                en: ["romfs", "exefs", ".pchtxt", "IPS",
                     "Trucos", ".mncf", "zip", "Carpeta"],
                defecto: "Carpeta")
            mods[i].nombreArchivo = opcionalNoBlanco(
                mods[i].nombreArchivo, 256) // r260 (05-2)
            mods[i].bookmark = marcadorValido(mods[i].bookmark)
            mods[i].disposicion = cortoSeguroOpcional(
                mods[i].disposicion, 128)
                .flatMap { enBlanco($0) ? nil : $0 } // r260 (05-2)
            mods[i].kitPort = opcionalNoBlanco(
                mods[i].kitPort, 32) // r260 (05-2)
            mods[i].kitVersion = cortoSeguroOpcional(
                mods[i].kitVersion, 32)
                .flatMap { enBlanco($0) ? nil : $0 } // r260 (05-2)
            mods[i].catalogoID = opcionalNoBlanco(
                mods[i].catalogoID, 64) // r260 (05-2)
        }
        for i in trucos.indices {
            trucos[i].juegoID = Self.claveJuegoCanonica(
                trucos[i].juegoID)
            // r256 (05-2): idem trucos: nombre «»
            // fila en blanco y nombreArchivo «»
            // dejaba su línea de archivo en blanco.
            trucos[i].nombre = cortoSeguro(trucos[i].nombre, 128)
            if enBlanco(trucos[i].nombre) { // r260 (05-2)
                trucos[i].nombre = "Truco"
            }
            trucos[i].valorNumerico = corto(
                trucos[i].valorNumerico, 128)
            // r262 (05-3): valor/código de solo
            // blancos no son valor ni código: el
            // valor salía como línea de prosa en
            // blanco al exportar y el código en
            // blanco no entra en fusión igual que
            // ausente. Un {master} solo no es
            // blanco y se conserva (esMaster).
            if enBlanco(cortoSeguro(
                trucos[i].valorNumerico, 128)) {
                trucos[i].valorNumerico = ""
            }
            // Entero, no un prefijo: blancos delante
            // de código de verdad no lo pierden.
            if let codigo = trucos[i].codigo,
               codigo.utf8.prefix(256 * 1024 + 1)
                   .count <= 256 * 1024,
               codigo.unicodeScalars.allSatisfy({
                   CharacterSet.whitespacesAndNewlines
                       .contains($0)
                       || CharacterSet.controlCharacters
                           .contains($0)
                       || ModsYTrucosAplicados
                           .esInvisible($0)
                       // r265 (05-3): idem enBlanco.
                       || $0.value == 0x2800
                       || $0.value == 0xFFFC
               }) {
                trucos[i].codigo = nil
            }
            trucos[i].nombreArchivo = opcionalNoBlanco(
                trucos[i].nombreArchivo, 256) // r260 (05-2)
            if (trucos[i].codigo?.utf8
                        .prefix(256 * 1024 + 1).count ?? 0)
                        > 256 * 1024 {
                trucos[i].codigo = nil
            }
        }
        local.nombreSala = cortoSeguro(local.nombreSala, 64)
        if enBlanco(local.nombreSala) {
            local.nombreSala = "Sala de Peanuts" // r260 (05-2)
        }
        local.idJugador = corto(local.idJugador, 64)
        if enBlanco(cortoSeguro(local.idJugador, 64)) {
            local.idJugador = "" // r260 (05-2)
        }
        local.codigoUnion = corto(local.codigoUnion, 64)
        if enBlanco(cortoSeguro(local.codigoUnion, 64)) {
            local.codigoUnion = "" // r260 (05-2)
        }
        local.endpointUnion = corto(local.endpointUnion, 64)
        if enBlanco(cortoSeguro(local.endpointUnion, 64)) {
            local.endpointUnion = "" // r260 (05-2)
        }
        if local.rol != "unirse" { local.rol = "anfitrion" }
        // Un miiID a un Mii que ya no está: la foto del
        // usuario caía a la de por defecto sin decirlo y
        // el selector enseñaba «sin Mii» con un ID guardado.
        let idsMiis = Set(miis.map(\.id))
        for i in usuarios.indices
        where usuarios[i].miiID != nil
            && !idsMiis.contains(usuarios[i].miiID ?? "") {
            usuarios[i].miiID = nil
        }
        let idsAmiibos = Set(amiibos.map(\.id))
        amiiboPorJuego = amiiboPorJuego.filter {
            idsAmiibos.contains($0.value)
        }
    }

    func usuarioActivo(paraJuego juegoID: String? = nil) -> Usuario? {
        if let juegoID, let id = usuarioPorJuego[juegoID],
           let u = usuarios.first(where: { $0.id == id }) { return u }
        if let id = usuarioActivoID,
           let u = usuarios.first(where: { $0.id == id }) { return u }
        return usuarios.first
    }

    /// ¿Otro usuario ya se llama así? (sin distinguir
    /// mayúsculas ni espacios de los extremos). Dos usuarios
    /// con el mismo nombre no se distinguen en «¿Quién
    /// juega?» ni en las partidas por usuario.
    func nombreUsuarioEnUso(_ nombre: String,
                            excepto id: String? = nil) -> Bool {
        let buscado = Usuario.nombreLimpio(nombre).lowercased()
        guard !buscado.isEmpty else { return false }
        return usuarios.contains {
            $0.id != id
                && Usuario.nombreLimpio($0.nombre).lowercased() == buscado
        }
    }

    func disposicion(paraJuego juegoID: String?) -> DisposicionTactil {
        if let juegoID, let propia = disposicionesPorJuego[juegoID] { return propia }
        return disposicionGlobal
    }
}

// MARK: - Overlay, imagen y panel (valores canónicos)

/// Presets del overlay del original (`HudSettings.LEVELS`):
/// Apagado conserva el preset; Personalizado son las líneas
/// propias del jugador. La píldora de cada preset lleva las
/// líneas de `PILL_*` del original, ni una más: el frametime
/// va en la tabla, no en la píldora, y el consumo no tiene
/// fuente en iOS y no se finge.
enum OverlaySuperficie {
    static let presets = ["Apagado", "Mínimo", "Normal",
                          "Completo", "Personalizado"]

    /// Líneas de la píldora por preset, en español.
    static func lineasPildora(_ preset: String) -> [String] {
        switch preset {
        case "Mínimo": return ["fps"]
        case "Normal": return ["fps", "temperatura"]
        case "Completo", "Personalizado":
            return ["fps", "gráfico", "1 % bajo", "temperatura",
                    "batería", "RAM"]
        default: return []
        }
    }
}

/// Tamaño de la imagen del original (`PictureFit`): del
/// 50 % al 100 % en pasos del 5 %, por juego en Android y
/// global aquí. La forma Rellenar solo existe en los juegos
/// con plan de aspecto en su perfil (`canFill`); sin ese
/// plan el original solo ofrece Ajustar y Estirar.
enum TamanoImagen {
    static let minimo = 0.5
    static let maximo = 1.0
    static let paso = 0.05

    /// Un tamaño guardado, ya en un paso del original.
    static func normalizado(_ valor: Double) -> Double {
        // PictureFit.size: 0 o más de 100 es 100 (sin
        // fijar); un 0 guardado salía al 50 % y un NaN
        // llegaba a Int(...) en la etiqueta (r61).
        guard valor.isFinite, valor > 0, valor <= maximo
        else { return maximo }
        let pasos = ((valor - minimo) / paso).rounded()
        return min(maximo, max(minimo, minimo + pasos * paso))
    }
}

/// Panel companion sobre el juego: fracción de alto que
/// ocupa (0,25–0,7; 0,38 por defecto). La aplican la vista
/// previa y el panel sobre el juego real.
enum PanelCompanionSuperficie {
    static func fraccionValida(_ valor: Double) -> Double {
        // NaN al defecto, no al mínimo (r225-07.10).
        valor.isNaN ? 0.38 : min(0.7, max(0.25, valor))
    }
}

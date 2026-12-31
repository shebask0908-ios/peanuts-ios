import Combine // r134 (06-2): ObservableObject/@Published abajo, no via SwiftUI
import Darwin
import Foundation
import SwiftUI

/// Construcción de un juego en el propio iPhone (el «Build» del
/// original Android), en español y con sus pasos: importar ->
/// convertir el código -> encontrar los shaders -> hacer los shaders
/// para este iPhone -> terminar. Sin etapa de companion: en iOS es
/// un panel en el juego.
///
/// Habla con `engine/puente/ConstructorJuego.h` por `dlsym`, como
/// KitsPnk: la app compila y corre igual antes y después de que CI
/// enlace el constructor en PeanutsMotor. Si aún no está enlazado,
/// se dice tal cual; nunca se finge un build. Construir no necesita
/// JIT (es transformar datos); el JIT solo hace falta para jugar.
///
/// Reglas del original: un build a la vez con cola, nada se descarga
/// sin permiso (la tarjeta de permiso de kit para el build antes de
/// escribir nada), el kit queda fijado durante el build, cancelar
/// deja lo construido para reanudar, y las claves y el juego nunca
/// salen del iPhone.
@MainActor
final class ConstructorJuego: ObservableObject {
    /// El constructor de la app: un solo build a la vez con cola,
    /// como el original; la página del juego y el área Construir
    /// comparten este estado.
    static let compartido = ConstructorJuego()

    enum Estado: String, Sendable {
        case sinTrabajo = "sin_trabajo"
        case enCola = "en_cola"
        case enMarcha = "en_marcha"
        case esperandoPermisoKit = "esperando_permiso_kit"
        case listo
        case cancelado
        case error
        case noEnlazado = "no_enlazado"
    }

    struct Etapa: Identifiable, Sendable {
        let clave: String
        let texto: String
        let estado: String // listo | en_marcha | pendiente | error | cancelado
        var id: String { clave }
    }

    /// Qué permitió el jugador para el kit (como el original).
    enum PermisoKit: Int32, Sendable {
        case sinPermiso = 0          // solo kit en caché o local
        case descargaPermitida = 1   // «Permitir descargar kits…»
        case kitLocal = 2            // «Usar un archivo de kit…»
    }

    @Published private(set) var estado: Estado = .sinTrabajo
    @Published private(set) var etapaTexto = ""
    @Published private(set) var porcentaje = 0
    @Published private(set) var detalle = ""
    @Published private(set) var nombreJuego = ""
    /// Title ID del trabajo actual o del último (del JSON del puente
    /// o del último encolado): para sincronizar la biblioteca.
    @Published private(set) var titleIDActual = ""
    @Published private(set) var enCola = 0
    /// Qué actualización/DLC entran en la construcción encolada, en
    /// español y veraz (lo fija construir(juego:tienda:) según los
    /// archivos encontrados): la tarjeta lo muestra tal cual.
    @Published private(set) var detalleEntradas = ""
    @Published private(set) var etapas: [Etapa] = ConstructorJuego.etapasOriginales
    /// Capacidades reales del binario (bits del puente C): 1
    /// importador, 2 traductor C#, 4 Python embebido, 8 backend
    /// completo. La UI promete solo lo que estos bits dicen.
    @Published private(set) var capacidades: UInt32 = 0

    static let etapasOriginales: [Etapa] = [
        Etapa(clave: "kit", texto: "Comprobando el kit de construcción", estado: "pendiente"),
        Etapa(clave: "importar", texto: "Importando el juego", estado: "pendiente"),
        Etapa(clave: "reescribir", texto: "Convirtiendo el código del juego", estado: "pendiente"),
        Etapa(clave: "encontrar", texto: "Encontrando los shaders", estado: "pendiente"),
        Etapa(clave: "shaders", texto: "Haciendo los shaders para este iPhone", estado: "pendiente"),
        Etapa(clave: "terminar", texto: "Terminando", estado: "pendiente"),
    ]

    /// Texto para la tarjeta: sin controles, saltos ni bidi
    /// (U+202E, U+2066–2069…) que falsifiquen líneas o inviertan
    /// visualmente el detalle/nombre que viene del puente o del
    /// catálogo, incluida la zona del permiso de descarga.
    static func textoSeguro(_ texto: String, tope: Int) -> String {
        // Solo hasta el tope: mapear el texto entero (un
        // detalle/nombre de MiB) para quedarse con 256
        // caracteres congelaba la tarjeta en cada sondeo.
        var limpio = ""
        var cuenta = 0
        for escalar in texto.unicodeScalars {
            if cuenta >= tope { break }
            cuenta += 1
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
                || (0xe0020...0xe007f).contains(escalar.value)
                || [0x034f, 0x061c, 0x115f, 0x1160, 0x17b4,
                    0x17b5, 0x3164, 0xffa0, 0xe0001]
                    .contains(escalar.value)
                || escalar.value == 0x2028 || escalar.value == 0x2029 {
                limpio.unicodeScalars.append(Unicode.Scalar(UInt8(0x20)))
            } else {
                limpio.unicodeScalars.append(escalar)
            }
        }
        // Bordes en blanco fuera (r257-08.2):
        // un detalle/nombre de solo espacios
        // no es isEmpty y pintaba una línea
        // en blanco en la tarjeta.
        return String(limpio.prefix(tope))
            .trimmingCharacters(
                in: .whitespacesAndNewlines)
    }


    /// Title ID en mayúsculas solo si es 16 hex ASCII; nil si no.
    /// uppercased() Unicode expande ligaduras: «01000000000000ﬀ»
    /// (15 caracteres) subía a «01000000000000FF» y un catálogo
    /// o un nombre de archivo que nombra otro texto se encolaba
    /// o se elegía como kit de este juego (r53, gemelo de la
    /// clase de r52 en datos). Las minúsculas ASCII legítimas
    /// siguen valiendo.
    static func tituloASCII(_ texto: String) -> String? {
        guard texto.count == 16,
              texto.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        return texto.uppercased()  // ya ASCII: no expande nada
    }

    /// Mayúsculas solo ASCII, para buscar el title ID en un
    /// nombre de archivo sin que una ligadura «ﬀ» del nombre
    /// fabrique el «FF» del título buscado.
    static func mayusculasASCII(_ texto: String) -> String {
        var salida = ""
        salida.unicodeScalars.append(
            contentsOf: texto.unicodeScalars.map { escalar in
                (0x61...0x7a).contains(escalar.value)
                    ? Unicode.Scalar(escalar.value - 0x20)! : escalar
            })
        return salida
    }

    var enlazado: Bool { Self.simbolo("pn_constructor_encolar") != nil }
    var backendCompleto: Bool { capacidades & 8 != 0 }
    var enMarcha: Bool { estado == .enMarcha || estado == .enCola }
    var esperandoPermiso: Bool { estado == .esperandoPermisoKit }

    private var sondeo: Task<Void, Never>?
    /// Generación del sondeo vivo: una tarea vieja que despierta
    /// tras ser sustituida no debe anular la referencia a la nueva.
    private var generacionSondeo = 0
    /// Refrescos seguidos sin un JSON válido del puente: si
    /// el puente se rompe a mitad, el sondeo no gira para
    /// siempre enseñando un estado viejo como si fuera vivo.
    private var fallosSeguidos = 0
    /// URLs con acceso de seguridad abierto por trabajo (title ID):
    /// en «Construir todo» cada juego encolado conserva los suyos
    /// hasta que SU build termina; antes un solo array se pisaba al
    /// encolar el siguiente y se cerraba todo al terminar el primero,
    /// dejando a los de la cola sin acceso a su dump/claves/firmware.
    fileprivate var accesosPorTrabajo: [String: [URL]] = [:]
    /// Title IDs encolados o en marcha en esta sesión: el mismo
    /// juego no entra dos veces en la cola.
    private var trabajosEnCola: Set<String> = []
    /// Id del trabajo que el último JSON describía y su title ID:
    /// si el siguiente de la cola arranca antes del sondeo, el
    /// anterior nunca se veía terminado y quedaba «en cola» para
    /// siempre (accesos abiertos y re-build bloqueado).
    private var idVisto = 0
    private var titleIDVisto = ""
    /// Id de cola -> title ID de cada trabajo encolado: si entre dos
    /// sondeos terminan VARIOS trabajos, todos los de id menor que
    /// el que el JSON describe salen de la cola y cierran accesos
    /// (antes solo salía el último visto y los demás quedaban
    /// «en cola» para siempre).
    private var trabajosPorID: [Int: String] = [:]
    /// Qué entradas lleva cada trabajo: la tarjeta enseña las del
    /// trabajo que el JSON describe, no las del último encolado.
    fileprivate var detalleEntradasPorTrabajo: [String: String] = [:]

    /// ¿Ese juego ya está en la cola viva? Sin
    /// refrescar ni limpiar (r234-07.1): «Construir
    /// todo» repetido lo cuenta como encolado en vez
    /// de saltado con motivo; un resto de trabajo ya
    /// terminado (sin cola viva) no cuenta y
    /// motivoSiYaEnCola lo limpia al encolar.
    func yaEnCola(titleID: String) -> Bool {
        let titleID = Self.tituloASCII(titleID) ?? titleID
        return trabajosEnCola.contains(titleID)
            && (enMarcha || esperandoPermiso || enCola > 0)
    }

    /// Motivo si ese juego ya está en cola/en marcha; nil si puede
    /// encolar (un trabajo anterior ya terminado se limpia aquí,
    /// cerrando sus accesos antes de que se abran los nuevos).
    func motivoSiYaEnCola(titleID: String, nombre: String) -> String? {
        // El puente devuelve el title ID en mayúsculas: con la clave
        // tal cual, un title ID en minúsculas nunca salía de la cola
        // ni cerraba sus accesos al terminar.
        let titleID = Self.tituloASCII(titleID) ?? titleID
        guard trabajosEnCola.contains(titleID) else { return nil }
        refrescar()
        if trabajosEnCola.contains(titleID)
            && (enMarcha || esperandoPermiso || enCola > 0) {
            return "«\(Self.textoSeguro(nombre, tope: 256))» ya está en la cola de construcción."
        }
        trabajosEnCola.remove(titleID)
        cerrarAccesos(titleID: titleID)
        return nil
    }

    // MARK: - Acciones

    /// Encola la construcción. Las rutas son locales (dump, claves y
    /// firmware del jugador, ya con bookmark resuelto por quien
    /// llama); nada de esto sale del iPhone. Devuelve el motivo en
    /// español si no se pudo encolar, o nil si entró en la cola.
    func construir(titleID: String,
                   nombre: String,
                   rutaJuego: String,
                   rutaClaves: String?,
                   rutaFirmware: String?,
                   directorioPack: String,
                   directorioTrabajo: String,
                   permisoKit: PermisoKit,
                   rutaKitLocal: String?) -> String? {
        let titleID = Self.tituloASCII(titleID) ?? titleID
        // Frontera con C: un NUL en una ruta la truncaba en
        // withCString a su carpeta padre (claves = la carpeta),
        // un title ID no hex entraba en rutas del backend y una
        // ruta larguísima se truncaba en los buffers fijos.
        let rutas = [rutaJuego, rutaClaves, rutaFirmware,
                     directorioPack, directorioTrabajo, rutaKitLocal]
        let titleValido = titleID.count == 16
            && titleID.allSatisfy { $0.isASCII && $0.isHexDigit }
        let rutasValidas = rutas.allSatisfy { ruta in
            guard let ruta else { return true }
            // Absolutas todas, espejo del puente C: una
            // relativa leía contra el cwd del proceso.
            return ruta.hasPrefix("/") && ruta.utf8.count < 1800
                && ruta.unicodeScalars.allSatisfy {
                    $0.value >= 0x20 && !(0x7f...0x9f).contains($0.value)
                        && !(0x200b...0x200f).contains($0.value)
                        && ![0x00ad, 0x180e, 0x2028, 0x2029,
                             0x2060, 0xfeff].contains($0.value)
                        && !(0x202a...0x202e).contains($0.value)
                        && !(0x2066...0x2069).contains($0.value)
                        && !(0x180b...0x180d).contains($0.value)
                        && !(0x2061...0x2064).contains($0.value)
                        && !(0x206a...0x206f).contains($0.value)
                        && !(0xfff9...0xfffb).contains($0.value)
                        && !(0xe0020...0xe007f).contains($0.value)
                        && ![0x034f, 0x061c, 0x115f, 0x1160,
                             0x17b4, 0x17b5, 0x3164, 0xffa0,
                             0xe0001].contains($0.value)
                }
        }
        guard titleValido, rutasValidas, nombre.utf8.count < 512,
              nombre.unicodeScalars.allSatisfy({
                  $0.value >= 0x20 && !(0x7f...0x9f).contains($0.value)
                      && !(0x200b...0x200f).contains($0.value)
                      && ![0x00ad, 0x180e, 0x2028, 0x2029,
                           0x2060, 0xfeff].contains($0.value)
                      && !(0x202a...0x202e).contains($0.value)
                      && !(0x2066...0x2069).contains($0.value)
                      && !(0x180b...0x180d).contains($0.value)
                      && !(0x2061...0x2064).contains($0.value)
                      && !(0x206a...0x206f).contains($0.value)
                      && !(0xfff9...0xfffb).contains($0.value)
                      && !(0xe0020...0xe007f).contains($0.value)
                      && ![0x034f, 0x061c, 0x115f, 0x1160,
                           0x17b4, 0x17b5, 0x3164, 0xffa0,
                           0xe0001].contains($0.value)
              }),
              // Permiso y kit coherentes, espejo del puente:
              // kitLocal sin archivo o archivo con otro
              // permiso se ignoraba y construía con otro kit.
              (permisoKit == .kitLocal) == (rutaKitLocal != nil)
        else {
            detalle = "No se pudo encolar: el title ID o alguna "
                + "ruta de la construcción no son válidos."
            return detalle
        }
        if let motivo = motivoSiYaEnCola(titleID: titleID, nombre: nombre) {
            return motivo
        }
        // La confianza guardada se aplica al encolar SIEMPRE,
        // no solo cuando hay kit local registrado: el packer
        // reverifica el tier del .pnk (extracción y reuse del
        // fijado) contra la confianza activa de este proceso,
        // y al arrancar solo se fijan las claves raíz — sin
        // esto un delegado válido caía a tier 2 en la ruta de
        // la tarjeta/reuse y un revocado se juzgaba sin su
        // revocación. Con kit local, si no se puede aplicar y
        // el verificador está, no se encola fingiendo nivel.
        do {
            let aplicada = try FeedKits.aplicarConfianzaGuardada()
            if !aplicada.esCorrecto && !aplicada.noEnlazado
                && rutaKitLocal != nil {
                detalle = "No se pudo aplicar la confianza "
                    + "guardada de kits: no se ha encolado el "
                    + "kit local sin verificar su nivel."
                return detalle
            }
        } catch {
            if rutaKitLocal != nil {
                detalle = "No se pudo aplicar la confianza "
                    + "guardada de kits: no se ha encolado el "
                    + "kit local sin verificar su nivel."
                return detalle
            }
        }
        guard let encolar = Self.simbolo("pn_constructor_encolar") else {
            estado = .noEnlazado
            detalle = "El constructor aún no está enlazado en esta compilación, así que no se ha construido nada."
            return detalle
        }
        // r135 (06-1): sin poner a cero los 512; primer byte
        // a cero e inicializados hasta el NUL del puente.
        var resultado: Int32 = 0
        let error = [CChar](unsafeUninitializedCapacity: 512) {
            punteroError, inicializados in
            punteroError[0] = 0
            resultado = conCadenas(
            [titleID, nombre, rutaJuego, rutaClaves, rutaFirmware,
             directorioPack, directorioTrabajo, rutaKitLocal]
        ) { punteros in
            // Layout C escrito a mano por offsets: el layout de
            // un struct Swift no está garantizado que espeje
            // pn_constructor_peticion_t (7 punteros, permiso
            // Int32 en 56, relleno y rutaKitLocal en 64; 72 B).
            let peticion = UnsafeMutableRawBufferPointer.allocate(
                byteCount: 72, alignment: 8)
            defer { peticion.deallocate() }
            _ = peticion.initializeMemory(as: UInt8.self, repeating: 0)
            for indice in 0..<7 {
                peticion.storeBytes(
                    of: punteros[indice].map(UnsafeRawPointer.init),
                    toByteOffset: indice * 8,
                    as: UnsafeRawPointer?.self)
            }
            peticion.storeBytes(of: permisoKit.rawValue,
                                toByteOffset: 56, as: Int32.self)
            peticion.storeBytes(
                of: punteros[7].map(UnsafeRawPointer.init),
                toByteOffset: 64, as: UnsafeRawPointer?.self)
            return encolar(peticion.baseAddress,
                           punteroError.baseAddress,
                           UInt(punteroError.count))
            }
            var n = 0
            while n < punteroError.count
                    && punteroError[n] != 0 { n += 1 }
            inicializados = min(n + 1, punteroError.count)
        }
        if resultado <= 0 {
            let motivo = Self.textoSeguro(textoDeBufferC(error), tope: 2048)
            detalle = motivo.isEmpty ? "No se pudo encolar la construcción." : motivo
            return detalle
        }
        trabajosEnCola.insert(titleID)
        trabajosPorID[Int(resultado)] = titleID
        titleIDActual = titleID
        nombreJuego = Self.textoSeguro(nombre, tope: 256)
        arrancarSondeo()
        return nil
    }

    /// «Permitir descargar kits de construcción» (true) o no descargar
    /// nada y cancelar sin haber escrito nada (false), como la
    /// tarjeta del original.
    func responderPermisoKit(permitir: Bool) {
        // Solo sobre el trabajo que la tarjeta enseñaba: si ese
        // terminó y el siguiente de la cola ya espera permiso
        // entre sondeos (o doble toque), responder a ciegas
        // daba el permiso de descarga a otro juego. El id viaja
        // en la llamada al puente (ABI r47): la comprobación de
        // aquí no basta, porque entre ella y la llamada va la
        // reaplicación de confianza y el trabajo puede cambiar;
        // el puente compara el id bajo su mutex y responde
        // SIN_TRABAJO si ya es otro.
        let idMostrado = idVisto
        let titleMostrado = titleIDActual
        refrescar()
        guard esperandoPermiso, titleIDActual == titleMostrado,
              idMostrado != 0 && idVisto == idMostrado else {
            detalle = "Ese trabajo ya no espera permiso: no se "
                + "ha respondido por el siguiente de la cola. "
                + "Vuelve a mirar el estado en un momento."
            return
        }
        // Antes de soltar la etapa del kit: la confianza que
        // hubiera llegado (feed) desde encolar manda en la
        // reverificación del packer, también en el reuse
        // firmado si la descarga falla. Si no se puede
        // aplicar, la descarga del manifiesto sigue (su
        // firma EC no depende de esto) y el reuse firmado
        // simplemente no reusará.
        if permitir {
            _ = try? FeedKits.aplicarConfianzaGuardada()
        }
        let codigo = Self.simboloResponder()?(Int32(idMostrado),
                                              permitir ? 1 : 0)
        refrescar()
        // Sin símbolo o sin trabajo que responda, el botón
        // no hacía nada y la tarjeta seguía esperando el
        // permiso como si no se hubiera tocado. El aviso
        // va tras refrescar, que reescribe detalle.
        if codigo == nil || codigo != 0 {
            detalle = "No se pudo responder al permiso del "
                + "kit: el constructor no lo aceptó (puede "
                + "que el trabajo ya no espere permiso). "
                + "Vuelve a mirar el estado en un momento."
        }
    }

    /// Cancelar deja lo ya construido guardado para reanudar
    /// (reuse del original); no borra el pack a medias ni la caché.
    func cancelar() {
        // Solo el trabajo mostrado: si terminó y el siguiente
        // de la cola arrancó entre sondeos, cancelar a ciegas
        // cancelaba el build del otro juego.
        let idMostrado = idVisto
        let titleMostrado = titleIDActual
        refrescar()
        guard enMarcha || esperandoPermiso,
              titleIDActual == titleMostrado,
              idMostrado != 0 && idVisto == idMostrado else {
            detalle = "Ese trabajo ya no está en marcha: no se "
                + "ha cancelado el siguiente de la cola."
            return
        }
        let codigo = Self.simboloCancelar()?(Int32(idMostrado))
        refrescar()
        // Igual que el permiso: cancelar sin símbolo o sin
        // trabajo era un botón muerto y el build seguía
        // como si el jugador no hubiera cancelado.
        if (codigo == nil || codigo != 0),
           enMarcha || esperandoPermiso {
            detalle = "No se pudo cancelar: el constructor "
                + "no aceptó la cancelación y la construcción "
                + "sigue. Vuelve a intentarlo."
        }
    }

    // MARK: - Estado

    func refrescar() {
        guard let funcion = Self.simboloEstado() else {
            if estado != .noEnlazado {
                estado = .sinTrabajo
                detalle = "El constructor aún no está enlazado en esta compilación."
            }
            return
        }
        let necesarios = Int(clamping: funcion(nil, 0))
        // Un tamaño absurdo del puente no debe intentar
        // reservar gigabytes para un JSON de estado.
        guard necesarios > 0, necesarios <= 1 << 20 else {
            registrarFalloDeEstado()
            return
        }
        // r134 (06-7): sin poner a cero hasta 1 MiB (dos veces
        // si crece); el puente copia min(longitud, capacidad-1)
        // y termina en NUL, y solo ese prefijo se inicializa.
        let leer: (Int) -> ([CChar], Int) = { capacidad in
            var escritos = 0
            let bufer = [CChar](
                unsafeUninitializedCapacity: capacidad
            ) { puntero, inicializados in
                escritos = Int(clamping: funcion(
                    puntero.baseAddress, UInt(capacidad)))
                inicializados = escritos > 0
                    ? min(escritos, capacidad - 1) + 1 : 0
            }
            return (bufer, escritos)
        }
        var (buffer, escritos) = leer(necesarios + 1)
        // El JSON puede crecer entre medir y copiar (detalle
        // nuevo): la segunda llamada devuelve lo que haría
        // falta y se ignoraba, así que el truncado no parseaba
        // y el sondeo enseñaba el estado viejo un ciclo más
        // (o para siempre si era el refresco al abrir).
        if escritos >= buffer.count {
            guard escritos <= 1 << 20 else {
                registrarFalloDeEstado()
                return
            }
            (buffer, _) = leer(escritos + 1)
        }
        let json = textoDeBufferC(buffer)
        guard let datos = json.data(using: .utf8),
              let objeto = try? JSONSerialization.jsonObject(with: datos),
              let diccionario = objeto as? [String: Any] else {
            registrarFalloDeEstado()
            return
        }
        fallosSeguidos = 0
        let idAnterior = idVisto
        // Entero exacto y title ID de verdad antes de tocar
        // cola/biblioteca/accesos: un id bool/1.9/enorme por
        // NSNumber.intValue avanzaba idVisto, limpiaba trabajos
        // vivos y cerraba sus accesos, y un title_id ajeno o
        // no hex sincronizaba/cerraba el trabajo equivocado.
        let idCrudo = KitsPnk.enteroJSON(diccionario["id"])
        let titleCrudo = diccionario["title_id"] as? String ?? ""
        let titleValido = titleCrudo.isEmpty
            || (titleCrudo.count == 16 && titleCrudo.allSatisfy {
                $0.isASCII && $0.isHexDigit })
        guard (diccionario["id"] == nil
               || (idCrudo != nil && idCrudo! >= 0
                   && idCrudo! <= Int64(Int32.max))),
              titleValido else {
            detalle = "El constructor dice un trabajo que esta "
                + "versión no conoce; el trabajo puede seguir en "
                + "el motor y no se ha tocado la biblioteca."
            return
        }
        let idNuevo = Int(idCrudo ?? 0)
        // Id conocido con title de otro trabajo: sincronizar/
        // cerrar por el title cerraba los accesos del juego
        // equivocado y marcaba su biblioteca con este estado.
        if idNuevo != 0, !titleCrudo.isEmpty,
           let conocido = trabajosPorID[idNuevo],
           conocido != (Self.tituloASCII(titleCrudo) ?? titleCrudo) {
            detalle = "El constructor dice un trabajo que esta "
                + "versión no conoce; el trabajo puede seguir en "
                + "el motor y no se ha tocado la biblioteca."
            return
        }
        // Sin id ni title el JSON no identifica trabajo: el
        // title que quedara de antes no se sincroniza ni se
        // cierra como si este estado fuera suyo.
        let identificado = idNuevo != 0 || !titleCrudo.isEmpty
        if idNuevo != 0, idVisto != 0, idNuevo != idVisto {
            for (id, titleID) in trabajosPorID where id < idNuevo {
                trabajosEnCola.remove(titleID)
                cerrarAccesos(titleID: titleID)
                detalleEntradasPorTrabajo[titleID] = nil
                trabajosPorID[id] = nil
            }
            if !titleIDVisto.isEmpty,
               trabajosEnCola.contains(titleIDVisto),
               !trabajosPorID.values.contains(titleIDVisto) {
                trabajosEnCola.remove(titleIDVisto)
                cerrarAccesos(titleID: titleIDVisto)
            }
        }
        if idNuevo != 0 { idVisto = idNuevo }
        // Confianza al pasar a actual, antes de mirar el
        // estado: si el primer JSON del trabajo nuevo trae
        // un estado desconocido, idVisto ya avanzaba y la
        // reaplicación de abajo (idNuevo != idAnterior) no
        // ocurría nunca para ese trabajo, con la revocación
        // llegada en cola sin mandar en la reverificación.
        if idNuevo != 0, idNuevo != idAnterior {
            _ = try? FeedKits.aplicarConfianzaGuardada()
        }
        // Un estado que esta versión no conoce no es un error
        // terminal: antes marcaba la biblioteca en error,
        // sacaba el trabajo de la cola y cerraba sus accesos
        // con el build aún en marcha en el motor.
        guard let estadoNuevo = Estado(
            rawValue: diccionario["estado"] as? String ?? "")
        else {
            // Con tope: un en_cola absurdo dejaba el sondeo
            // girando y el re-build bloqueado para siempre.
            enCola = min(1000, max(0, Int(clamping:
                KitsPnk.enteroJSON(diccionario["en_cola"]) ?? 0)))
            detalle = "El constructor dice un estado que esta "
                + "versión no conoce; el trabajo puede seguir en "
                + "el motor y no se ha tocado la biblioteca."
            // Con cola, el sondeo sigue: sin él, un refresco
            // manual con estado desconocido dejaba el
            // porcentaje congelado con el build en marcha.
            if enCola > 0 { iniciarTareaSondeo() }
            return
        }
        estado = estadoNuevo
        // La confianza del trabajo que pasa a actual ya se
        // reaplicó arriba, una vez por id (también si el
        // primer estado era desconocido o terminal: aplicar
        // de más es inocuo, no aplicarla dejaba la
        // revocación llegada en cola fuera).
        etapaTexto = Self.textoSeguro(
            diccionario["etapa_texto"] as? String ?? "", tope: 256)
        // Entero exacto: un 45.5 o un true del puente no son
        // un porcentaje.
        porcentaje = min(100, max(0, Int(clamping:
            KitsPnk.enteroJSON(diccionario["porcentaje"]) ?? 0)))
        // Texto del puente con tope: un detalle de MiB
        // congelaba la tarjeta en cada sondeo (500 ms).
        detalle = Self.textoSeguro(
            diccionario["detalle"] as? String ?? "", tope: 2048)
        enCola = min(1000, max(0, Int(clamping:
            KitsPnk.enteroJSON(diccionario["en_cola"]) ?? 0)))
        capacidades = UInt32(clamping:
            KitsPnk.enteroJSON(diccionario["capacidades"]) ?? 0)
        if let nombre = diccionario["nombre"] as? String, !nombre.isEmpty {
            nombreJuego = Self.textoSeguro(nombre, tope: 256)
        }
        // Title de ESTE estado: con id desconocido y sin
        // title_id, el que quedara de un trabajo anterior no
        // se sincroniza ni se cierra como si fuera el suyo.
        var titleEsteEstado = ""
        if !titleCrudo.isEmpty {
            // Normalizado: el resto de la app compara en
            // mayúsculas y un title en minúsculas cerraba los
            // accesos de otra clave de diccionario.
            let titleID = Self.tituloASCII(titleCrudo) ?? titleCrudo
            titleEsteEstado = titleID
            titleIDActual = titleID
            titleIDVisto = titleID
            detalleEntradas = detalleEntradasPorTrabajo[titleID] ?? ""
        } else if idNuevo != 0,
                  let conocido = trabajosPorID[idNuevo] {
            // Terminal sin title_id: el del trabajo conocido,
            // no el que quedara de un trabajo anterior.
            titleEsteEstado = conocido
            titleIDActual = conocido
            detalleEntradas = detalleEntradasPorTrabajo[conocido] ?? ""
        }
        if let lista = diccionario["etapas"] as? [[String: Any]], !lista.isEmpty {
            // Claves repetidas o vacías romperían la identidad
            // del ForEach: la primera gana, como en el original.
            var claves: Set<String> = []
            // Tope de filas: el JSON admite 1 MiB y miles de
            // etapas colgaban el ForEach de la tarjeta.
            // r192 (01-5): prefix(64) antes de filtrar perdía
            // etapas válidas tras 64 filas vacías/duplicadas
            // (y si todas caían se fingía el estado anterior).
            // Recorrer hasta reunir 64 válidas y parar ahí.
            var etapasNuevas: [Etapa] = []
            for fila in lista {
                if etapasNuevas.count >= 64 { break }
                // Truncar antes del conjunto: dos claves que
                // diferían tras el carácter 64 daban el mismo
                // id de ForEach.
                let clave = String((fila["clave"] as? String
                    ?? "").prefix(64))
                guard !clave.isEmpty, claves.insert(clave).inserted
                else { continue }
                // Sin texto, el de la etapa
                // original (r257-08.2): la fila
                // salía en blanco con solo el
                // icono y el estado.
                let textoEtapa = Self.textoSeguro(
                    fila["texto"] as? String ?? "",
                    tope: 256)
                etapasNuevas.append(Etapa(
                    clave: clave,
                    texto: textoEtapa.isEmpty
                        ? (Self.etapasOriginales.first {
                               $0.clave == clave
                           }?.texto
                           ?? "Etapa de la construcción")
                        : textoEtapa,
                    estado: String((fila["estado"] as? String
                        ?? "pendiente").prefix(64))))
            }
            // Todas inválidas: se quedan las de antes, no una
            // tarjeta sin pasos fingiendo que no hay trabajo.
            if !etapasNuevas.isEmpty { etapas = etapasNuevas }
        }
        // La biblioteca refleja el trabajo actual (construyendo /
        // listo si el pack está / error) sin esperar a reescanear.
        if identificado, !titleEsteEstado.isEmpty {
            Tienda.compartida?.sincronizarEstadoConstructor(
                titleID: titleEsteEstado, estado: estado)
        }
        if identificado, !enMarcha && !esperandoPermiso {
            // Trabajo actual terminado: salen de la cola y se cierran
            // SOLO sus accesos; los de los juegos que esperan en la
            // cola siguen abiertos. Si queda cola, el sondeo sigue
            // hasta ver el siguiente trabajo en marcha.
            if !titleEsteEstado.isEmpty {
                trabajosEnCola.remove(titleEsteEstado)
                cerrarAccesos(titleID: titleEsteEstado)
                detalleEntradasPorTrabajo[titleEsteEstado] = nil
                for (id, titleID) in trabajosPorID
                where titleID == titleEsteEstado || id < idNuevo {
                    trabajosPorID[id] = nil
                }
            }
            if enCola == 0 {
                sondeo?.cancel()
                sondeo = nil
            }
        }
        if enMarcha || esperandoPermiso || enCola > 0 {
            iniciarTareaSondeo()
        }
    }

    /// A los 40 fallos seguidos (~20 s de sondeo) se para de
    /// sondear y se declara: el trabajo puede seguir en el
    /// motor, pero esta pantalla ya no recibe su estado y no
    /// debe fingir el último porcentaje como vivo. No se
    /// marca error en la biblioteca ni se cierran accesos.
    private func registrarFalloDeEstado() {
        fallosSeguidos += 1
        guard fallosSeguidos >= 40 else { return }
        sondeo?.cancel()
        sondeo = nil
        detalle = "El constructor dejó de responder a la app: "
            + "el porcentaje de arriba puede estar viejo. "
            + "El trabajo puede seguir en el motor; reabre "
            + "esta pantalla para volver a comprobarlo."
    }

    private func arrancarSondeo() {
        // r218 (01-4): trabajo nuevo encolado, cuenta
        // nueva: sin reset, los 40 fallos del trabajo
        // anterior mataban el sondeo de este al primer
        // fallo (registrarFalloDeEstado cancela y el
        // detalle decía reabrir la pantalla recién
        // encolado el trabajo).
        fallosSeguidos = 0
        refrescar()
        iniciarTareaSondeo()
    }

    /// La tarea de sondeo, sin refrescar antes: refrescar la llama
    /// cuando ve trabajo activo y no hay sondeo (tras los 40 fallos
    /// seguidos, reabrir la pantalla solo refrescaba una vez y el
    /// porcentaje quedaba congelado con el build en marcha).
    private func iniciarTareaSondeo() {
        guard sondeo == nil else { return }
        generacionSondeo += 1
        let generacion = generacionSondeo
        sondeo = Task { [weak self] in
            while !Task.isCancelled {
                // r266 (01-4): sin tolerancia despertaba
                // cada 500 ms exactos todo el build; el
                // progreso se lee al despertar y 100 ms
                // de margen no lo deja viejo.
                // r298 (08-1): esperando el permiso del kit
                // (sin cola) nada avanza hasta que el
                // jugador responde o cancela, y ambas
                // acciones refrescan en el acto; sondear
                // el JSON 2 veces/s mientras decide (o con
                // la pantalla cerrada) era despertar por
                // nada. A 5 s basta de red.
                let esperando = self?.esperandoPermiso == true
                    && self?.enMarcha != true
                    && (self?.enCola ?? 0) == 0
                try? await Task.sleep(
                    for: esperando
                        ? .seconds(5) : .milliseconds(500),
                    tolerance: esperando
                        ? .seconds(1) : .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.refrescar()
                if !self.enMarcha && !self.esperandoPermiso
                    && self.enCola == 0 {
                    // Sin anular la referencia, la tarea muerta
                    // bloqueaba el sondeo del siguiente trabajo
                    // para siempre (guard sondeo == nil).
                    if self.generacionSondeo == generacion {
                        self.sondeo = nil
                    }
                    return
                }
            }
        }
    }

    // MARK: - Puente C por dlsym (mismo patrón que KitsPnk)

    // Puntero crudo: @convention(c) exige tipos representables
    // en ObjC (CI #104) y el layout de pn_constructor_peticion_t
    // se escribe por offsets en construir(), no con un struct
    // Swift cuyo layout no está garantizado.
    // r272 (08-3): size_t de la C ABI es UInt, no Int.
    private typealias FnEncolar = @convention(c) (
        UnsafeRawPointer?, UnsafeMutablePointer<CChar>?, UInt) -> Int32
    private typealias FnEstado = @convention(c) (
        UnsafeMutablePointer<CChar>?, UInt) -> UInt
    private typealias FnResponder = @convention(c) (Int32, Int32) -> Int32
    private typealias FnCancelar = @convention(c) (Int32) -> Int32

    /// Handle del proceso, abierto una vez: dlopen en cada
    /// sondeo (500 ms) filtraba una referencia por refresco
    /// durante todo el build.
    nonisolated(unsafe) private static let proceso:
        UnsafeMutableRawPointer? = dlopen(nil, RTLD_NOW)

    private static func direccion(_ nombre: String) -> UnsafeMutableRawPointer? {
        guard let proceso else { return nil }
        return dlsym(proceso, nombre)
    }

    private static func simbolo(_ nombre: String) -> FnEncolar? {
        guard let direccion = direccion(nombre) else { return nil }
        return unsafeBitCast(direccion, to: FnEncolar.self)
    }

    private static func simboloEstado() -> FnEstado? {
        guard let direccion = direccion("pn_constructor_estado_json")
        else { return nil }
        return unsafeBitCast(direccion, to: FnEstado.self)
    }

    private static func simboloResponder() -> FnResponder? {
        guard let direccion = direccion("pn_constructor_responder_permiso_kit")
        else { return nil }
        return unsafeBitCast(direccion, to: FnResponder.self)
    }

    private static func simboloCancelar() -> FnCancelar? {
        guard let direccion = direccion("pn_constructor_cancelar")
        else { return nil }
        return unsafeBitCast(direccion, to: FnCancelar.self)
    }

    /// Presta los punteros C de varias cadenas opcionales a la vez,
    /// en el mismo orden, solo durante la llamada.
    private func conCadenas<T>(_ cadenas: [String?],
                               _ cuerpo: ([UnsafePointer<CChar>?]) -> T) -> T {
        func paso(_ indice: Int, _ acumulado: [UnsafePointer<CChar>?]) -> T {
            if indice == cadenas.count { return cuerpo(acumulado) }
            guard let cadena = cadenas[indice] else {
                return paso(indice + 1, acumulado + [nil])
            }
            return cadena.withCString { puntero in
                paso(indice + 1, acumulado + [puntero])
            }
        }
        return paso(0, [])
    }
}

/// Tarjeta de construcción como la página Builds del original: pasos
/// en orden con su estado, porcentaje, detalle, permiso de kit y
/// cancelar. Sin promesas: si el backend no está completo, lo dice.
struct VistaConstructorJuego: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r254-08.2
    @ObservedObject var constructor: ConstructorJuego
    /// «Usar un archivo de kit…»: lo presenta quien monta la vista
    /// (selector de archivos de iOS); aquí solo se ofrece.
    var usarArchivoDeKit: (() -> Void)?
    @State private var confirmarCancelar = false
    /// Foco VoiceOver de la tarjeta
    /// (r251-08.4): responder el
    /// permiso o cancelar borra los
    /// botones que tenían el foco y
    /// caía al principio de la
    /// página; va al progreso, a
    /// «Listo para jugar» o al
    /// detalle/nombre, solo si seguía
    /// en un botón que desaparece.
    @AccessibilityFocusState
    private var focoVozTarjeta: String?

    var body: some View {
        // Colores del tema (r248-08.3): etapa
        // pendiente y detalle iban en .secondary
        // (~3,4:1 sobre tarjeta clara) y la etapa
        // en marcha en .primary del sistema, no
        // en el texto del tema elegido.
        let tema = TemaPeanuts.efectivo(tienda.ajustes)
        return VStack(alignment: .leading, spacing: 12) {
            if !constructor.nombreJuego.isEmpty {
                Text(constructor.nombreJuego)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader) // r254-08.3
                    .accessibilityFocused(
                        $focoVozTarjeta,
                        equals: "nombre-construccion")
            }
            ForEach(constructor.etapas) { etapa in
                // En columna en tamaños
                // accesibles (r254-08.2):
                // icono, etapa larga y % en
                // fila partían el texto en
                // sílabas; en el resto, la
                // fila de siempre.
                let disposicionEtapa =
                    tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(
                        alignment: .leading,
                        spacing: 4))
                    : AnyLayout(HStackLayout(
                        spacing: 8))
                disposicionEtapa {
                    Image(systemName: simbolo(etapa.estado))
                    Text(etapa.texto)
                        .foregroundStyle(etapa.estado == "pendiente"
                                         ? tema.texto2 : tema.texto)
                    if !tamanoTexto
                        .isAccessibilitySize {
                        Spacer()
                    }
                    if etapa.estado == "en_marcha" {
                        Text("\(constructor.porcentaje) %")
                            .monospacedDigit()
                            // El % lo dice la barra con su
                            // etiqueta (r108-07.10).
                            .accessibilityHidden(true)
                    }
                }
                // Estado en palabras (r240-08.4):
                // iba solo por icono y color, y
                // VoiceOver paraba en el icono
                // suelto y el texto sin decir si
                // la etapa estaba hecha, en
                // marcha, pendiente o fallida.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    etapa.texto + ", "
                        + textoEstadoEtapa(etapa.estado))
            }
            if constructor.enMarcha {
                ProgressView(value: Double(constructor.porcentaje),
                             total: 100)
                    .accessibilityFocused(
                        $focoVozTarjeta,
                        equals: "progreso-construccion")
                    // Con el juego (r258-08.3),
                    // como en Biblioteca.
                    .accessibilityLabel(
                        "Construcción"
                        + (constructor.nombreJuego
                            .isEmpty ? ""
                         : " de "
                            + constructor
                                .nombreJuego))
                    .accessibilityValue(
                        "\(constructor.porcentaje) %")
            }
            if !constructor.detalle.isEmpty {
                Text(constructor.detalle)
                    .font(.footnote)
                    .foregroundStyle(tema.texto2)
                    .accessibilityFocused(
                        $focoVozTarjeta,
                        equals: "detalle-construccion")
            }
            if !constructor.detalleEntradas.isEmpty {
                Text(constructor.detalleEntradas)
                    .font(.footnote)
                    .foregroundStyle(tema.texto2)
            }
            if constructor.enCola > 0 {
                Text("En cola: \(numeroEspanol(constructor.enCola))") // r260-08.5
                    .font(.footnote)
                    .foregroundStyle(tema.texto2)
            }
            if constructor.esperandoPermiso {
                Button("Permitir descargar kits de construcción") {
                    constructor.responderPermisoKit(permitir: true)
                }
                .accessibilityLabel(
                    "Permitir descargar kits "
                    + "de construcción"
                    + (constructor.nombreJuego
                        .isEmpty ? ""
                     : " de "
                        + constructor
                            .nombreJuego)) // r258-08.3
                // Objetivo 44 pt (r91): la tarjeta es un
                // VStack dentro de la sección, sin fila
                // de Form que cubra estos botones.
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityFocused(
                    $focoVozTarjeta,
                    equals: "permiso-kit")
                if let usarArchivoDeKit {
                    Button("Usar un archivo de kit…") { usarArchivoDeKit() }
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .accessibilityLabel(
                            "Usar un archivo de kit"
                            + (constructor
                                .nombreJuego.isEmpty
                               ? ""
                               : " para "
                                   + constructor
                                       .nombreJuego))
                        .accessibilityFocused(
                            $focoVozTarjeta,
                            equals: "usar-archivo-kit")
                }
                Button("No descargar nada", role: .cancel) {
                    constructor.responderPermisoKit(permitir: false)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityLabel(
                    "No descargar nada"
                    + (constructor.nombreJuego
                        .isEmpty ? ""
                     : " para "
                        + constructor
                            .nombreJuego)) // r258-08.3
                .accessibilityFocused(
                    $focoVozTarjeta,
                    equals: "no-descargar")
            }
            if constructor.enMarcha || constructor.esperandoPermiso {
                // Confirmación (r89): un toque perdía
                // el progreso de una construcción de
                // minutos sin preguntar, mientras parar
                // el juego y restablecer sí confirman.
                Button("Cancelar la construcción", role: .destructive) {
                    confirmarCancelar = true
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityLabel(
                    "Cancelar la construcción"
                    + (constructor.nombreJuego
                        .isEmpty ? ""
                     : " de "
                        + constructor
                            .nombreJuego)) // r258-08.3
                .accessibilityFocused(
                    $focoVozTarjeta,
                    equals: "cancelar-construccion")
                .confirmationDialog(
                    "¿Cancelar la construcción?",
                    isPresented: $confirmarCancelar,
                    titleVisibility: .visible) {
                    Button("Seguir construyendo",
                           role: .cancel) {}
                    Button("Cancelar la construcción",
                           role: .destructive) {
                        constructor.cancelar()
                    }
                } message: {
                    Text("Se pierde el progreso de esta "
                         + "construcción"
                         + (constructor.nombreJuego.isEmpty
                            ? "." : " de «\(constructor.nombreJuego)»." )
                         + " Podrás volver a construirlo "
                         + "desde su página.")
                }
            }
            if constructor.estado == .listo {
                Label("Listo para jugar", systemImage: "checkmark.circle.fill")
                    // Con el juego (r262-08.3),
                    // como el resto de la tarjeta
                    // en r258-08.3.
                    .accessibilityLabel(
                        "Listo para jugar"
                        + (constructor.nombreJuego
                            .isEmpty ? ""
                         : ": "
                            + constructor
                                .nombreJuego))
                    .accessibilityFocused(
                        $focoVozTarjeta,
                        equals: "listo-construccion")
            }
        }
        .onAppear { constructor.refrescar() }
        // Fin/permiso de la construcción anunciados:
        // la tarjeta cambia en silencio y con
        // VoiceOver había que volver a ella para
        // saber si terminó, falló o espera un sí
        // (r88). El porcentaje no se anuncia: sería
        // un anuncio por sondeo.
        .onChange(of: constructor.estado) { _, nuevo in
            // Traspaso de foco (r251-08.4):
            // solo si seguía en un botón
            // que este estado borra; si
            // espera otro permiso, los
            // botones siguen y no se toca.
            if focoVozTarjeta == "permiso-kit"
                || focoVozTarjeta == "usar-archivo-kit"
                || focoVozTarjeta == "no-descargar"
                || focoVozTarjeta
                    == "cancelar-construccion" {
                switch nuevo {
                case .enMarcha, .enCola:
                    focoVozTarjeta =
                        "progreso-construccion"
                case .listo:
                    focoVozTarjeta =
                        "listo-construccion"
                case .esperandoPermisoKit:
                    break
                default:
                    focoVozTarjeta =
                        constructor.detalle.isEmpty
                        ? "nombre-construccion"
                        : "detalle-construccion"
                }
            }
            // Con el juego (r262-08.3): el
            // anuncio puede llegar en otra
            // pestaña y no decía de qué juego
            // era la construcción.
            let deJuego = constructor.nombreJuego
                .isEmpty ? ""
                : " de " + constructor.nombreJuego
            let texto: String? = switch nuevo {
            case .listo:
                "Construcción\(deJuego) lista "
                    + "para jugar."
            case .error:
                "La construcción\(deJuego) ha "
                    + "fallado. "
                    + constructor.detalle
            case .esperandoPermisoKit:
                "La construcción\(deJuego) espera "
                    + "tu permiso para descargar "
                    + "el kit."
            case .cancelado:
                "Construcción\(deJuego) "
                    + "cancelada."
            default:
                nil
            }
            if let texto {
                AccessibilityNotification
                    .Announcement(texto).post()
            }
        }
    }

    private func textoEstadoEtapa(
        _ estado: String) -> String {
        switch estado {
        case "listo": return "hecha"
        case "en_marcha": return "en marcha"
        case "error": return "ha fallado"
        case "cancelado": return "cancelada"
        default: return "pendiente"
        }
    }

    private func simbolo(_ estado: String) -> String {
        switch estado {
        case "listo": return "checkmark.circle.fill"
        case "en_marcha": return "arrow.triangle.2.circlepath"
        case "error": return "exclamationmark.circle.fill"
        case "cancelado": return "minus.circle.fill"
        default: return "circle"
        }
    }
}

extension ConstructorJuego {
    /// Encola la construcción de un juego de la biblioteca con las
    /// rutas reales del jugador: su dump en la carpeta de juegos,
    /// sus prod.keys y su firmware (bookmarks de la configuración
    /// inicial). El acceso con alcance de seguridad queda abierto
    /// mientras el build corre (el hilo constructor lee esos
    /// archivos) y se cierra al llegar a un estado final. El pack vive en Documents/Peanuts/packs (visible en
    /// Archivos) y el trabajo en Application Support:
    /// nada sale del iPhone. Sin permiso de kit al encolar: si falta
    /// el kit, la tarjeta de permiso para el build antes de escribir
    /// nada, como el original.
    func construir(juego: JuegoBiblioteca, tienda: Tienda) -> String? {
        // El title ID es componente de ruta (trabajo/<title ID>) y
        // se escribe entradas.tsv antes de que el puente C lo
        // valide: un title ID con ../ escribía fuera de trabajo.
        let titleID = Self.tituloASCII(juego.catalogo.titleID)
            ?? juego.catalogo.titleID
        guard titleID.count == 16,
              titleID.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return "Este juego no tiene un title ID válido (16 hex) para construir."
        }
        // Las rutas relativas del escaneo no salen de la carpeta
        // de juegos: un ../ en rutaRelativa leía claves/firmware
        // o cualquier archivo como si fuera el juego.
        for archivo in juego.archivos {
            let rel = archivo.rutaRelativa
            guard !rel.isEmpty, !rel.hasPrefix("/"),
                  !rel.split(separator: "/",
                             omittingEmptySubsequences: false)
                      .contains(where: { $0.isEmpty || $0 == "."
                                         || $0 == ".." }) else {
                return "La ruta de un archivo de este juego sale de tu carpeta de juegos: vuelve a escanearla."
            }
        }
        // Dedup antes de abrir accesos: si ya está en cola, no se
        // tocan los accesos del trabajo que ya espera.
        if let motivo = motivoSiYaEnCola(titleID: juego.catalogo.titleID,
                                         nombre: juego.catalogo.nombre) {
            return motivo
        }
        // Archivo principal: el base; si no hay, un .nup (trae
        // dentro base/actualización/DLC) o la actualización sola
        // (una actualización completa puede ser todo el juego,
        // como el volcado solo-actualización del original; si no
        // trae el juego entero, el importador lo dirá).
        guard let principal = juego.archivoBase
            ?? juego.archivos.first(where: { $0.tipo == .construido })
            ?? juego.archivoActualizacion else {
            return "Este juego no tiene archivo base, .nup ni actualización encontrados en tu carpeta."
        }
        guard let carpeta = resolver(tienda.configuracion.bookmarkCarpetaJuegos,
                                     directorio: true),
              let claves = resolver(tienda.configuracion.bookmarkClaves,
                                    directorio: false),
              // El firmware vale carpeta o .zip, como en la
              // configuración inicial: exigir archivo aquí
              // rechazaba la carpeta ya añadida y construir
              // decía «hacen falta… tu firmware» para siempre.
              let firmware = resolver(tienda.configuracion.bookmarkFirmware,
                                      directorio: nil)
        else {
            return "Antes de construir hacen falta tu carpeta de juegos, tus claves (prod.keys) y tu firmware. Añádelos en Importar."
        }
        let soporte = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let soporte else {
            return "iOS no dio carpeta de datos para guardar el pack."
        }
        let raiz = soporte.appendingPathComponent("peanuts", isDirectory: true)
        // El pack va a Documents/Peanuts/packs (visible en Archivos,
        // tanda 36/5b); el trabajo sigue en Application Support.
        RutasJuego.prepararCarpetasVisibles()
        guard let pack = RutasJuego.pack(titleID: juego.catalogo.titleID) else {
            return "iOS no dio la carpeta de documentos para guardar el pack."
        }
        let trabajo = raiz.appendingPathComponent(
            "trabajo/\(titleID)", isDirectory: true)
        // r293 (01-1): crear con try? y seguir sin mirar
        // encolaba con packs/<id> archivo (el packer
        // moría ya en cola) o enlace (crear hacía nacer
        // su destino y el pack se escribía en la
        // carpeta apuntada, que al jugar se rechaza
        // por enlace). Enlace antes de crear, y
        // carpeta de verdad después, como amiibo/Mii.
        guard RutasJuego.packSinEnlaces(pack),
              !PartidasJuegoView.esEnlace(raiz),
              !PartidasJuegoView.esEnlace(
                  trabajo.deletingLastPathComponent()),
              !PartidasJuegoView.esEnlace(trabajo)
        else {
            return "La carpeta del pack o la de trabajo "
                + "es un enlace simbólico: no se ha "
                + "encolado nada. Quita el enlace y deja "
                + "una carpeta de verdad en Archivos."
        }
        for carpetaDestino in [pack, trabajo] {
            try? FileManager.default.createDirectory(
                at: carpetaDestino, withIntermediateDirectories: true)
        }
        guard RutasJuego.packSinEnlaces(pack),
              (try? pack.resourceValues(
                  forKeys: [.isDirectoryKey]))?.isDirectory == true,
              !PartidasJuegoView.esEnlace(trabajo),
              (try? trabajo.resourceValues(
                  forKeys: [.isDirectoryKey]))?.isDirectory == true
        else {
            return "No se pudo crear la carpeta del pack "
                + "o la de trabajo para construir: revisa "
                + "Archivos y el espacio libre y reintenta."
        }
        // Espacio como el original (MIN_PACK_FREE 512 MiB): sin él
        // no se empieza, en vez de morir a mitad dejando el pack y
        // el trabajo a medias para el siguiente de la cola. Si las
        // herramientas de esta versión aún no están desempaquetadas
        // (primera vez o app actualizada), desempaquetarlas son
        // ~675 MiB más (tools.zip bundled: 282 perfiles con sus
        // tablas, r82) conviviendo con las anteriores hasta el
        // swap: el mínimo de 512 solo dejaba empezar para llenar
        // el disco en la primera etapa. El backend C además
        // comprueba el total exacto del zip antes de escribir.
        // Acotado como el resto de marcas: un version.txt
        // plantado de gigabytes se leía entero en el hilo
        // principal al encolar (la marca real son 16 hex).
        func versionAcotada(_ url: URL) -> String {
            let tamano = (try? url.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard tamano > 0, tamano <= 4096,
                  let texto = try? String(contentsOf: url,
                                          encoding: .utf8)
            else { return "" }
            return texto.trimmingCharacters(
                in: .whitespacesAndNewlines)
        }
        let versionBundle = versionAcotada(
            Bundle.main.bundleURL
                .appendingPathComponent("pack/version.txt"))
        let versionPuesta = versionAcotada(
            raiz.appendingPathComponent("packer/version.txt"))
        let minimoMB: Int64 = (!versionBundle.isEmpty
            && versionBundle == versionPuesta) ? 512 : 512 + 768
        if let libre = try? pack.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage,
           libre < minimoMB * 1024 * 1024 {
            // «Al menos», no «más de» (r228-08.3):
            // con exactamente el mínimo se construye.
            // Lo que queda con el formato de tamaños
            // de la app (r252-08.1): en MB enteros
            // truncados, 512 KB libres salían
            // «quedan 0 MB» y 511,9 MB, «511 MB»,
            // sin la coma decimal del resto.
            // Sin igualar por redondeo
            // (r255-08.2), como
            // textoEspacioInsuficiente
            // (r228-08.1): con 511,97 MB
            // libres r252-08.1 enseñaba
            // «quedan 512,0 MB y hacen falta
            // al menos 512 MB», como si
            // cupiera. Si el texto redondeado
            // coincide con el mínimo, van
            // los bytes exactos que quedan.
            let quedan = textoTamanoArchivo(
                max(0, libre))
            let minimoTexto = textoTamanoArchivo(
                minimoMB * 1024 * 1024)
            return "No hay espacio libre suficiente para construir: "
                + "quedan "
                + (quedan == minimoTexto
                   ? plural(Int(max(0, libre)),
                            "byte", "bytes")
                   : quedan)
                + " y hacen falta al menos "
                + "\(minimoMB) MB. "
                + "Libera espacio y vuelve a intentarlo."
        }
        // Accesos de ESTE trabajo, sin pisar los de otros
        // encolados ni los de un trabajo de este juego que el
        // puente aún tenga (rechazo por duplicado/cola llena):
        // cerrarlos aquí dejaba ese build sin acceso a su
        // dump/claves/firmware a mitad. Los previos se quedan
        // y deshacerAccesos solo cierra los abiertos ahora.
        let accesosPrevios = accesosPorTrabajo[titleID]
        // Los tres accesos o ninguno: antes el que fallaba se
        // filtraba en silencio y el build moría luego sin motivo.
        var abiertos: [URL] = []
        for url in [carpeta, claves, firmware] {
            if url.startAccessingSecurityScopedResource() {
                abiertos.append(url)
            } else {
                for abierta in abiertos {
                    abierta.stopAccessingSecurityScopedResource()
                }
                return "iOS no dio acceso a tu carpeta de juegos, tus "
                    + "claves o tu firmware. Vuelve a elegirlos en Importar."
            }
        }
        accesosPorTrabajo[titleID] = (accesosPrevios ?? []) + abiertos
        func deshacerAccesos() {
            for url in abiertos {
                url.stopAccessingSecurityScopedResource()
            }
            accesosPorTrabajo[titleID] = accesosPrevios
        }
        // Actualización y DLC, como el original (BuildService
        // importa base + actualización + DLC en una pasada): el
        // backend C solo recibe el archivo principal, así que las
        // entradas encontradas quedan en trabajo/entradas.tsv y
        // pack_ios.py reimporta con todas antes de construir. Una
        // carpeta de volcado o un .nup ya los traen dentro y no
        // necesitan entradas sueltas.
        let formatosVolcado: Set<String> = ["NSP", "XCI", "NSZ", "XCZ"]
        let principalEsVolcado = formatosVolcado.contains(principal.formato)
        var entradas: [(tipo: String, archivo: ArchivoJuego)] = [
            (principal.tipo == .actualizacion ? "actualizacion" : "base",
             principal)
        ]
        if principalEsVolcado {
            // Orden canónico, no el del escaneo: entradas.tsv en
            // otro orden reimportaba el juego e invalidaba el
            // split sin que nada hubiera cambiado.
            for archivo in juego.archivos
                .sorted(by: { $0.rutaRelativa < $1.rutaRelativa })
            where archivo.rutaRelativa != principal.rutaRelativa
                && formatosVolcado.contains(archivo.formato)
                && (archivo.tipo == .actualizacion || archivo.tipo == .dlc) {
                entradas.append((
                    archivo.tipo == .actualizacion
                        ? "actualizacion" : "dlc", archivo))
            }
        }
        // Tope como en pack_ios: miles de DLC del escaneo
        // retenían la importación y el registro.
        guard entradas.count <= 256 else {
            deshacerAccesos()
            return "Este juego trae demasiados archivos de "
                + "actualización/DLC junto al base: vuelve a "
                + "escanear la carpeta de juegos."
        }
        // Actualización/DLC en un formato que no entra en la
        // reimportación (un .nup o una carpeta junto a un NSP):
        // omitirlo construía solo el base diciendo que no se
        // había encontrado actualización ni DLC.
        let incluidos = Set(entradas.map { $0.archivo.rutaRelativa })
        if juego.archivos.contains(where: {
                ($0.tipo == .actualizacion || $0.tipo == .dlc)
                && !incluidos.contains($0.rutaRelativa) }) {
            deshacerAccesos()
            return "La actualización o un DLC de este juego está "
                + "en un formato que no se puede juntar con el "
                + "archivo principal: vuelve a escanear la carpeta "
                + "de juegos."
        }
        // Duplicada o ya no está: el mismo archivo como base y
        // DLC moría en pack_ios, y un principal borrado desde el
        // escaneo encolaba y moría en importar sin su motivo.
        // Con el acceso a la carpeta ya abierto se comprueba hoy.
        var rutasVistas: Set<String> = []
        for entrada in entradas {
            let rel = entrada.archivo.rutaRelativa
            // Duplicada en APFS (caso o NFC/NFD): la misma
            // ruta con otra grafía pasaba el Set exacto y
            // pack_ios moría ya encolado en vez de pedir
            // reescanear aquí. La clave APFS compartida
            // (r224-08.2): el plegado a mano de ſ/ς/µ
            // dejaba «straße.nsp» y «strasse.nsp»
            // —el mismo archivo en APFS— como dos
            // entradas distintas.
            let claveRel = ModKits.claveAPFS(rel)
            var esDirectorio: ObjCBool = false
            let existe = FileManager.default.fileExists(
                atPath: carpeta.appendingPathComponent(rel).path,
                isDirectory: &esDirectorio)
            // Por enlace, la entrada leía fuera de la carpeta
            // de juegos (o moría sin acceso a su destino). También
            // un componente intermedio enlazado: mirar solo el
            // archivo final dejaba pasar carpeta-enlace/juego.nsp.
            var esEnlace = false
            var componente = carpeta
            for parte in rel.split(separator: "/") {
                componente = componente.appendingPathComponent(
                    String(parte))
                if (try? componente.resourceValues(
                        forKeys: [.isSymbolicLinkKey])
                        .isSymbolicLink) == true {
                    esEnlace = true
                    break
                }
            }
            guard rutasVistas.insert(claveRel).inserted, existe, !esEnlace,
                  esDirectorio.boolValue
                      == (entrada.archivo.tipo == .carpeta) else {
                deshacerAccesos()
                return "Un archivo de este juego ya no está en tu "
                    + "carpeta o está repetido en el escaneo: "
                    + "vuelve a escanearla y construye de nuevo."
            }
        }
        // El .nup de un NSZ/XCZ (o de la completa) pesa como el
        // juego entero: con solo el mínimo de 512 MB se empezaba
        // y se llenaba el disco a mitad de importar. Se estima
        // con el tamaño real de las entradas que van a .nup y
        // contra el volumen de trabajo, no solo el del pack.
        if entradas.contains(where: {
            $0.archivo.formato == "NSZ" || $0.archivo.formato == "XCZ"
        }) {
            var necesario: Int64 = minimoMB * 1024 * 1024
            for entrada in entradas {
                let ruta = carpeta.appendingPathComponent(
                    entrada.archivo.rutaRelativa)
                if let tamano = try? ruta.resourceValues(
                        forKeys: [.fileSizeKey]).fileSize {
                    // Saturando: archivos sparse enormes
                    // sumaban hasta desbordar Int64 y la
                    // app caía al encolar en vez de decir
                    // que no hay espacio.
                    let (suma, desborda) = necesario
                        .addingReportingOverflow(Int64(tamano))
                    necesario = desborda ? Int64.max : suma
                }
            }
            if let libre = try? trabajo.resourceValues(
                    forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage,
               libre < necesario {
                deshacerAccesos()
                // Sin MB truncados que se igualen
                // (r228-08.2): hacen falta 512 MB y
                // quedan 512 MB no decía qué liberar.
                return "No hay espacio libre suficiente para "
                    + "importar el juego: "
                    + textoEspacioInsuficiente(
                        libre: libre, necesario: necesario)
                    + " (estimado). Libera espacio "
                    + "y vuelve a intentarlo."
            }
        }
        let textoEntradas = entradas.map { entrada in
            let ruta = carpeta.appendingPathComponent(
                entrada.archivo.rutaRelativa).path
            // Una ruta con tabulador, salto, retorno o cualquier
            // control partiría el TSV en entradas falsas, y una
            // con espacios en los bordes se recortaba al leerla:
            // va en base64 y pack_ios la decodifica.
            let valor = ruta.unicodeScalars.contains(where: {
                    $0.value < 0x20 || $0.value == 0x7F
                        || $0.value == 0x85 || $0.value == 0x2028
                        || $0.value == 0x2029
                })
                || ruta.hasPrefix(" ") || ruta.hasSuffix(" ")
                ? "b64:" + Data(ruta.utf8).base64EncodedString()
                : ruta
            return "\(entrada.tipo)\t\(valor)"
        }.joined(separator: "\n") + "\n"
        // Lo que había antes: si el puente rechaza el encolado
        // (cola llena o duplicado que solo él ve), entradas.tsv
        // y el detalle vuelven a ser los del trabajo que ya
        // estaba, no los de este intento fallido.
        let rutaEntradas = trabajo.appendingPathComponent("entradas.tsv")
        // Acotado: un entradas.tsv plantado de gigabytes se
        // leia entero en el hilo principal al encolar.
        let valoresPrevios = try? rutaEntradas.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey])
        let tamanoPrevio = valoresPrevios?.fileSize ?? 0
        let entradasPrevias: Data? = {
            guard tamanoPrevio > 0, tamanoPrevio <= 1 << 20
            else { return nil }
            return try? Data(contentsOf: rutaEntradas)
        }()
        // r217 (01-1): sin foto, el rollback de abajo leia
        // «antes no habia archivo» y borraba un entradas.tsv
        // previo demasiado grande o ilegible que este intento
        // acababa de pisar. Si habia algo que no se pudo
        // fotografiar (salvo un regular vacio, cuyo borrado
        // equivale a restaurarlo), no se pisa ni se encola.
        let habiaEntradas = FileManager.default.fileExists(
            atPath: rutaEntradas.path)
            || (try? FileManager.default
                .destinationOfSymbolicLink(
                    atPath: rutaEntradas.path)) != nil
        let vacioRegular = valoresPrevios?.isRegularFile == true
            && tamanoPrevio == 0
        if habiaEntradas, entradasPrevias == nil, !vacioRegular {
            deshacerAccesos()
            return "No se pudo leer la lista de archivos "
                + "anterior (entradas.tsv), así que no se ha "
                + "pisado ni encolado nada. Revisa esa carpeta "
                + "en Archivos y reintenta."
        }
        let detallePrevio = detalleEntradasPorTrabajo[titleID]
        do {
            try Data(textoEntradas.utf8).write(
                to: rutaEntradas,
                options: .atomic)
        } catch {
            // Sin entradas.tsv el packer construiría solo el base
            // fingiendo que la actualización/DLC entraron.
            deshacerAccesos()
            return "No se pudo guardar la lista de archivos a construir "
                + "(actualización/DLC). Revisa el espacio libre y reintenta."
        }
        // Local, no la propiedad: escribirla aquí enseñaba las
        // entradas del recién encolado en la tarjeta del trabajo
        // que ya estaba en marcha hasta el siguiente sondeo.
        var textoDetalle = ""
        let nActualizaciones = entradas.filter {
            $0.tipo == "actualizacion" && $0.archivo.rutaRelativa != principal.rutaRelativa
        }.count
        let nDLC = entradas.filter { $0.tipo == "dlc" }.count
        if principal.tipo == .carpeta {
            textoDetalle = "La actualización y los DLC que traiga "
                + "la carpeta de volcado entran en la construcción."
        } else if principal.tipo == .construido {
            textoDetalle = "La actualización y los DLC que traiga "
                + "el .nup entran en la construcción."
        } else if juego.archivoBase == nil {
            textoDetalle = "Sin juego base encontrado: se "
                + "construirá solo con la actualización"
                + (nDLC > 0 ? " y \(nDLC) DLC" : "")
                + "; si no trae el juego completo, la construcción lo dirá."
        } else if nActualizaciones == 0 && nDLC == 0 {
            textoDetalle = "No se encontró actualización ni DLC "
                + "junto al juego: se construye solo el juego base."
        } else {
            var partes: [String] = []
            if nActualizaciones > 0 {
                partes.append(nActualizaciones == 1
                    ? "la actualización encontrada"
                    : "\(nActualizaciones) actualizaciones encontradas "
                        + "(se usa la más nueva)")
            }
            if nDLC > 0 {
                partes.append(nDLC == 1 ? "1 DLC encontrado"
                                        : "\(nDLC) DLC encontrados")
            }
            textoDetalle = "Entrarán también "
                + partes.joined(separator: " y ") + "."
        }
        // Kit local ya registrado para este juego (importado a mano
        // o bajado del feed): se encola con él y no hace falta pedir
        // permiso de descarga. Sin kit local, sin permiso al
        // encolar: la tarjeta para el build antes de escribir nada.
        detalleEntradasPorTrabajo[titleID] = textoDetalle
        let kitLocal = Self.kitLocalRegistrado(
            titleID: juego.catalogo.titleID, tienda: tienda)
        let motivo = construir(
            titleID: juego.catalogo.titleID,
            nombre: juego.catalogo.nombre,
            rutaJuego: carpeta.appendingPathComponent(principal.rutaRelativa).path,
            rutaClaves: claves.path,
            rutaFirmware: firmware.path,
            directorioPack: pack.path,
            directorioTrabajo: trabajo.path,
            permisoKit: kitLocal == nil ? .sinPermiso : .kitLocal,
            rutaKitLocal: kitLocal)
        if motivo != nil {
            deshacerAccesos()
            if let entradasPrevias {
                try? entradasPrevias.write(to: rutaEntradas,
                                           options: .atomic)
                // r273 (08-1): la vuelta atras no se
                // verificaba: si fallaba, el
                // entradas.tsv de este intento rechazado
                // quedaba para el trabajo que ya estaba
                // en cola y el packer construia con la
                // actualizacion/DLC de otro intento.
                // Sin reposicion verificada, fuera el
                // archivo (solo base, no entradas
                // ajenas fingidas).
                if rutaEntradas.datosSiNoPasaDe(
                        entradasPrevias.count)
                    != entradasPrevias {
                    _ = borrarSoloArchivo(rutaEntradas)
                }
            } else {
                _ = borrarSoloArchivo(rutaEntradas)
            }
            detalleEntradasPorTrabajo[titleID] = detallePrevio
            detalleEntradas = detalleEntradasPorTrabajo[titleIDActual] ?? ""
        }
        return motivo
    }

    /// Kit `.pnk` local registrado en ajustes para este title ID:
    /// primero por nombre de archivo (el feed los guarda como
    /// `<titleID>-<huella>.pnk`), y si no, preguntando al
    /// verificador de kits qué title_id declara cada uno. Solo
    /// rutas que existen hoy; un registro viejo con solo el nombre
    /// se resuelve contra Application Support/kits.
    private static func kitLocalRegistrado(titleID: String,
                                           tienda: Tienda) -> String? {
        let fm = FileManager.default
        var candidatos: [String] = []
        for registrada in tienda.ajustes.kitsImportados {
            if fm.fileExists(atPath: registrada) {
                candidatos.append(registrada)
            } else if !registrada.contains("/"),
                      let soporte = fm.urls(
                        for: .applicationSupportDirectory,
                        in: .userDomainMask).first {
                let enKits = soporte.appendingPathComponent(
                    "kits/\(registrada)").path
                if fm.fileExists(atPath: enKits) { candidatos.append(enKits) }
            }
        }
        // Sin duplicados y sin archivos imposibles: cada
        // candidato se verifica entero en el hilo principal y
        // un registro repetido o un .pnk de gigabytes (el kit
        // admite 64 MB) congelaba construir antes de encolar.
        var rutasVistas: Set<String> = []
        candidatos = candidatos.filter { ruta in
            // Una carpeta llamada .pnk no es un kit: sin
            // verificador ganaba por nombre y el build moría
            // en la etapa del kit.
            var esDirectorio: ObjCBool = false
            guard rutasVistas.insert(ruta).inserted,
                  Self.mayusculasASCII(ruta).hasSuffix(".PNK"),
                  fm.fileExists(atPath: ruta,
                                isDirectory: &esDirectorio),
                  !esDirectorio.boolValue else { return false }
            let valores = try? URL(fileURLWithPath: ruta)
                .resourceValues(forKeys: [.fileSizeKey,
                                           .isSymbolicLinkKey])
            // Por enlace el verificador lo daba por bueno y
            // el packer lo rechazaba ya encolado en la etapa
            // del kit: no se encola como kit local.
            let tamano = valores?.fileSize ?? 0
            return valores?.isSymbolicLink != true
                && tamano > 0 && tamano <= 64 * 1024 * 1024
        }
        let buscado = Self.tituloASCII(titleID) ?? titleID
        // La confianza guardada (delegaciones/revocaciones)
        // manda también aquí: sin reaplicarla, la ficha se
        // juzgaba con solo las claves raíz del arranque y
        // un kit revocado se encolaba como firmado. Si no
        // se puede aplicar y el verificador sí está, no se
        // encola kit local (se pedirá permiso como sin kit);
        // sin verificador se sigue por nombre, como antes.
        // Aplicar y verificar en la misma sección crítica
        // (cerrojo de KitsPnk, que fijarConfianza también
        // toma): sin él, una sincronización del feed fijaba
        // delegaciones aún sin aceptar entre aplicar la
        // guardada y verificar los candidatos, y el kit se
        // encolaba con ese nivel aunque el feed se
        // rechazara después y la confianza se restaurara.
        KitsPnk.tomarCerrojoConfianza()
        defer { KitsPnk.soltarCerrojoConfianza() }
        if !candidatos.isEmpty {
            do {
                let aplicada = try FeedKits.aplicarConfianzaGuardada()
                if !aplicada.esCorrecto && !aplicada.noEnlazado {
                    return nil
                }
            } catch {
                return nil
            }
        }
        // Manda el contenido verificado, no el nombre: un archivo
        // renombrado con el title ID de otro juego ya no se encola
        // como kit de este (antes ganaba por nombre y el build
        // moría en la etapa del kit). Por nombre solo si el
        // verificador no está enlazado y no puede decir qué es.
        // Verificar hashea cada .pnk entero en el hilo
        // principal: con el feed registrando kits de todo el
        // catálogo (282), construir congelaba la app
        // verificando kits de otros juegos. Los que nombran
        // este title ID se verifican los 64 registrados más
        // tarde; de los renombrados solo los 32
        // registrados más tarde, y si el bueno quedó fuera se
        // pide permiso como sin kit, no se congela.
        let conNombre = candidatos.filter {
            Self.mayusculasASCII(
                URL(fileURLWithPath: $0).lastPathComponent)
                .contains(buscado)
        }
        let sinNombre = candidatos.filter {
            !Self.mayusculasASCII(
                URL(fileURLWithPath: $0).lastPathComponent)
                .contains(buscado)
        }
        // Con tope también los que nombran el title ID:
        // miles registrados con ese nombre se verificaban
        // enteros en el hilo principal y congelaban construir.
        // Topes por grupo pero en orden de registro: al
        // concatenar grupos, un renombrado viejo ganaba el
        // desempate a un kit con nombre registrado después.
        let elegidas = Set(conNombre.suffix(64))
            .union(sinNombre.suffix(32))
        let aVerificar = candidatos.filter { elegidas.contains($0) }
        // El registrado más tarde, como el desempate con
        // verificador: el primero tapaba el kit nuevo para
        // siempre cuando no había verificador.
        let porNombre: String? = conNombre.last
        // Una sola comprobación de enlace: verificar cada kit
        // dos veces (ficha y noEnlazado) leía y hasheaba cada
        // .pnk entero dos veces en el hilo principal.
        let sinVerificador = !KitsPnk.enlazado
        // Entre varios kits verificados del mismo juego no
        // gana el primero registrado: un kit viejo importado
        // antes tapaba el nuevo para siempre. Manda el mejor
        // nivel de confianza, luego la versión mayor y, a
        // igualdad, el registrado más tarde.
        var mejor: (ruta: String, nivel: Int, version: String)?
        func versionMayor(_ a: String, _ b: String) -> Bool {
            // Semver de verdad: Int() de un núcleo enorme daba
            // nil -> 0 y el kit viejo ganaba, y el prerelease se
            // comparaba como texto (alpha.10 < alpha.2).
            // -1/0/1 si los dos son números, nil si no.
            func comparacionNumero(_ x: String,
                                   _ y: String) -> Int? {
                let digitos = { (v: String) in
                    !v.isEmpty && v.allSatisfy { $0.isASCII && $0.isNumber }
                }
                guard digitos(x), digitos(y) else { return nil }
                let xs = String(x.drop(while: { $0 == "0" }))
                let ys = String(y.drop(while: { $0 == "0" }))
                if xs.count != ys.count {
                    return xs.count > ys.count ? 1 : -1
                }
                return xs == ys ? 0 : (xs > ys ? 1 : -1)
            }
            func partes(_ v: String) -> (nucleo: [String],
                                          pre: [String]?)? {
                // No-versión = nil y pierde contra cualquier
                // versión, como compare_versions del original
                // y _tupla_version de pack_ios: el núcleo no
                // numérico comparaba como texto («a» y «2a»
                // ganaban a 999.0.0/10.0.0) y split omitía los
                // componentes vacíos («1..999» salía [1,999] y
                // ganaba a 1.2.0), así que un kit con esa
                // grafía —que _colocar_pnk admite— tapaba al
                // nuevo en cualquier orden de registro. El
                // tope de 80 es el que el packer admite al
                // colocar el .pnk; más larga no es usable.
                guard v.count <= 80 else { return nil }
                // v inicial como en pack_ios/Rust: sin quitarla,
                // «v2» comparaba como texto y v2.0.0 ganaba a
                // 10.0.0, dejando el kit viejo como mejor.
                var texto = v
                if let primera = texto.first,
                   primera == "v" || primera == "V" {
                    // «v 1.2» se enseña «1.2»
                    // (versionVisibleKit, r257)
                    // pero aquí era no-versión
                    // (r259-08.1) y el kit viejo
                    // ganaba la selección; el
                    // blanco tras la v se salta
                    // como al enseñarla.
                    let resto = texto.dropFirst()
                        .drop(while: {
                            $0 == " " || $0 == "\t"
                        })
                    if let segunda = resto.first,
                       segunda.isASCII,
                       segunda.isNumber {
                        texto = String(resto)
                    }
                }
                func ascii(_ s: String, _ extra: String) -> Bool {
                    let permitidos = Set(extra.unicodeScalars
                        .map(\.value))
                    return !s.isEmpty && s.unicodeScalars.allSatisfy {
                        (48...57).contains($0.value)
                            || (65...90).contains($0.value)
                            || (97...122).contains($0.value)
                            || permitidos.contains($0.value)
                    }
                }
                let conBuild = texto.split(separator: "+",
                                           maxSplits: 1,
                                           omittingEmptySubsequences: false)
                if conBuild.count > 1,
                   !ascii(String(conBuild[1]), ".-") {
                    return nil
                }
                let trozos = (conBuild.first ?? "")
                    .split(separator: "-", maxSplits: 1,
                           omittingEmptySubsequences: false)
                let nucleo = (trozos.first ?? "")
                    .split(separator: ".",
                           omittingEmptySubsequences: false)
                    .map(String.init)
                guard nucleo.allSatisfy({
                    ascii($0, "") && $0.allSatisfy {
                        $0.isASCII && $0.isNumber
                    }
                }) else { return nil }
                var pre: [String]? = nil
                if trozos.count > 1 {
                    let ids = trozos[1]
                        .split(separator: ".",
                               omittingEmptySubsequences: false)
                        .map(String.init)
                    guard ids.allSatisfy({ ascii($0, "-") })
                    else { return nil }
                    pre = ids
                }
                return (nucleo, pre)
            }
            guard let pa = partes(a) else { return false }
            guard let pb = partes(b) else { return true }
            for i in 0..<max(pa.nucleo.count, pb.nucleo.count) {
                let x = i < pa.nucleo.count ? pa.nucleo[i] : "0"
                let y = i < pb.nucleo.count ? pb.nucleo[i] : "0"
                if let comparacion = comparacionNumero(x, y) {
                    if comparacion != 0 { return comparacion > 0 }
                    continue
                }
                if x != y { return x > y }
            }
            switch (pa.pre, pb.pre) {
            case (nil, nil):
                return false
            case (nil, _):
                return true
            case (_, nil):
                return false
            case let (preA?, preB?):
                for i in 0..<min(preA.count, preB.count) {
                    let x = preA[i], y = preB[i]
                    if x == y { continue }
                    if let comparacion = comparacionNumero(x, y) {
                        if comparacion != 0 {
                            return comparacion > 0
                        }
                        continue
                    }
                    let xNum = !x.isEmpty
                        && x.allSatisfy { $0.isASCII && $0.isNumber }
                    let yNum = !y.isEmpty
                        && y.allSatisfy { $0.isASCII && $0.isNumber }
                    if xNum != yNum { return !xNum }
                    return x > y
                }
                return preA.count > preB.count
            }
        }
        for ruta in aVerificar {
            let ficha = KitsPnk.verificarDetallado(ruta: ruta)
            // Sin faltan: un kit que pide gfx.vulkan o segunda
            // pantalla no se encola fingiendo que esta app lo tiene
            // (pack_ios también lo rechaza al colocarlo).
            if ficha.correcto, ficha.faltan.isEmpty,
               (Self.tituloASCII(ficha.titleID) ?? ficha.titleID)
                   == buscado {
                let gana = mejor == nil
                    || ficha.nivelConfianza < mejor!.nivel
                    || (ficha.nivelConfianza == mejor!.nivel
                        && !versionMayor(mejor!.version, ficha.version))
                if gana {
                    mejor = (ruta, ficha.nivelConfianza, ficha.version)
                }
            }
        }
        if let mejor { return mejor.ruta }
        return sinVerificador ? porNombre : nil
    }

    /// `directorio` nil = vale carpeta o archivo (firmware).
    private func resolver(_ marca: Data?,
                          directorio: Bool?) -> URL? {
        guard let marca else { return nil }
        var caducado = false
        guard let url = try? URL(resolvingBookmarkData: marca,
                                 options: [.withoutUI],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &caducado),
              // Un bookmark caducado puede apuntar a la ruta
              // vieja: construir desde ahí leía otra carpeta (o
              // perdía el acceso a mitad). Que se vuelva a elegir
              // en Importar, como cuando no hay bookmark.
              !caducado else { return nil }
        // Y que exista hoy y sea lo que se espera: un bookmark
        // no caducado a un archivo borrado (o la carpeta
        // sustituida por un archivo) encolaba el build y moría
        // en importar con un motivo que no era el suyo. La
        // comprobación va con el acceso de seguridad abierto:
        // fuera del contenedor, fileExists sin acceso dice que
        // no existe aunque el bookmark sea bueno.
        let abierto = url.startAccessingSecurityScopedResource()
        defer { if abierto { url.stopAccessingSecurityScopedResource() } }
        var esDirectorio: ObjCBool = false
        guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &esDirectorio),
              directorio == nil
                  || esDirectorio.boolValue == directorio
        else { return nil }
        return url
    }

    fileprivate func cerrarAccesos(titleID: String) {
        let titleID = Self.tituloASCII(titleID) ?? titleID
        for url in accesosPorTrabajo[titleID] ?? [] {
            url.stopAccessingSecurityScopedResource()
        }
        accesosPorTrabajo[titleID] = nil
    }
}

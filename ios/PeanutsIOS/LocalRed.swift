import Combine // r134 (06-3): ObservableObject/@Published abajo, no via SwiftUI
import CryptoKit
import Darwin
import Foundation
import UIKit

/// Peanuts Local de verdad, traducción de `local/RoomTxt.java`,
/// `local/RoomCode.java`, `local/PlayerId.java`,
/// `local/RoomCompat.java`, `local/RoomBeacon.java`,
/// `local/RoomBrowser.java` y `local/ModsFingerprint.java` del
/// original 0.2.3. El protocolo no se inventa:
///
/// - La sala se anuncia por DNS-SD `_peanuts-local._tcp` con el
///   registro TXT v1 del original (v/t/b/m/n/c/p/d). En Android lo
///   registra NsdManager sin ligar el puerto; en iOS
///   `NetService.publish` hace lo mismo (el puerto de control,
///   47600, lo escucha el módulo coop del motor, no la app).
/// - Las salas cercanas se buscan por Bonjour y se resuelven a su
///   IPv4; el endpoint elegido se pasa al motor
///   (`nxhost_peanuts_local_hosts`) y la sala en curso se lee de
///   `nxhost_peanuts_local_room`; expulsar es
///   `nxhost_peanuts_local_kick`. El transporte entre dispositivos
///   (TCP de control + UDP de datagramas, nn::ldn sobre IP) ya va
///   en el motor (`engine/peanuts/coop`), no en la app.
/// - El arranque armado escribe DM_COOP/DM_UID/DM_COOP_MODS/
///   DM_COOP_DISCOVERY=0 (`lineasEntorno`); ponerlas en el entorno
///   del juego es de quien arranca, antes de las líneas del
///   jugador, que ganan.
enum LocalRed {
    static let tipoServicio = "_peanuts-local._tcp"
    static let puertoPorDefecto = 47600
    static let sinMods = "0000000000000000"
    /// El Uid fijo del primer usuario (PlayerId.FIRST del original).
    static let primerUID = "78626c000000000153574e4154495645"

    // MARK: Registro TXT de la sala (RoomTxt, CONTRACT C3)

    struct SalaAnunciada: Identifiable, Equatable {
        var version: Int
        var titleID: String?
        var build: String?
        var mods: String
        var nombre: String
        var cuenta: Int
        var maximo: Int
        var puerto: Int
        var versionVisible: String?
        var servicio: String = ""
        var direccion: String = ""
        // Identidad = servicio, único en la lista
        // (actualizar reemplaza por él): con
        // «servicio@direccion» un par llamado
        // «x@192.168.1.5» sin resolver y el servicio
        // «x» resuelto a esa IP daban el mismo id de
        // ForEach y SwiftUI reutilizaba la fila de
        // una sala para la otra (r96). La dirección
        // que llega al resolver es contenido, no
        // identidad: la fila se actualiza igual.
        var id: String { servicio }
        var abierta: Bool { maximo > 0 }
        var llena: Bool { abierta && cuenta >= maximo }
    }

    /// Codifica el TXT como el original; nil si title ID o mods no
    /// Versión visible «[0-9A-Za-z][0-9A-Za-z.]{0,15}»
    /// y aspecto «[1-9][0-9]{0,2}:[1-9][0-9]{0,2}» por
    /// bytes (r92): el TXT y la compatibilidad
    /// compilaban una regex por campo y sala en cada
    /// aviso/render; las clases son ASCII y el
    /// veredicto por bytes es el mismo.
    static func esVersionVisible(_ texto: String) -> Bool {
        guard (1...16).contains(texto.utf8.count)
        else { return false }
        let b = Array(texto.utf8)
        func alnum(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte)
                || (97...122).contains(byte)
        }
        return alnum(b[0])
            && b.dropFirst().allSatisfy { alnum($0) || $0 == 46 }
    }

    static func esAspecto(_ texto: String) -> Bool {
        guard texto.utf8.count <= 7 else { return false }
        let partes = texto.split(separator: ":",
                                 omittingEmptySubsequences: false)
        return partes.count == 2 && partes.allSatisfy {
            ModKits.esEnteroLista(String($0), maximoDigitos: 3)
        }
    }

    /// son 16 hex o no queda nombre.
    static func codificarTXT(titleID: String, build: String?,
                             versionVisible: String?, mods: String,
                             apodo: String, cuenta: Int, maximo: Int,
                             puerto: Int) -> [String: String]? {
        guard ModKits.esHexASCII(titleID, minimo: 16,
                                maximo: 16),
              ModKits.esHexASCII(mods, minimo: 16,
                                 maximo: 16)
        else { return nil }
        // trim() de Java, como RoomTxt.encode: un apodo
        // de solo NBSP vale allí y aquí no se anunciaba.
        // Acotado antes de transformar (r87): el nombre
        // guardado real ocupa ≤32 bytes y el TXT se
        // queda en 32, pero uno restaurado de megas se
        // transformaba entero en cada anuncio/refresco.
        let nombre = recortarUTF8(
            ModKits.recortarJava(
                ModsYTrucosAplicados.nombreVisibleSeguro(
                    textoAcotado(apodo, maximo: 4096))),
            maximoBytes: 32)
        guard !nombre.isEmpty else { return nil }
        let buildTexto: String
        if let build,
           ModKits.esHexASCII(build, minimo: 16,
                              maximo: 64) {
            buildTexto = String(build.prefix(16)).lowercased()
        } else {
            buildTexto = "-"
        }
        let visibleTexto: String
        if let versionVisible,
           esVersionVisible(versionVisible) {
            visibleTexto = versionVisible
        } else {
            visibleTexto = "-"
        }
        return [
            "v": "1",
            "t": titleID.uppercased(),
            "b": buildTexto,
            "m": mods.lowercased(),
            "n": nombre,
            // Como RoomTxt.encode y su propio decodificador:
            // cuenta recortada al máximo y máximo de sala
            // válido, o «-» (antes anunciaba «9/8» que el
            // otro lado rechazaba entero).
            "c": (1...8).contains(maximo)
                ? "\(min(max(cuenta, 0), maximo))/\(maximo)" : "-",
            // Un puerto fuera de rango (del motor o dañado)
            // no viaja en el TXT ni llega a Int32(puerto).
            "p": String((1...65535).contains(puerto)
                        ? puerto : puertoPorDefecto),
            "d": visibleTexto,
        ]
    }

    /// Lee un TXT de la red: todo lo que viene de fuera no es de
    /// fiar, cada campo se comprueba y lo que no encaja devuelve
    /// nil sin lanzar. Otra versión de protocolo conserva solo
    /// nombre y title ID.
    static func decodificarTXT(_ entrada: [String: String])
        -> SalaAnunciada? {
        // DNS-SD no distingue mayúsculas en las claves
        // (RoomTxt.decode las baja): una sala anunciada
        // con V/T/B era invisible aquí y visible en el
        // original.
        var txt: [String: String] = [:]
        for (clave, valor) in entrada {
            let baja = clave.lowercased()
            // Duplicada solo en mayúsculas con otro
            // valor: ganaba la que el diccionario
            // enumerara primero, y la misma sala podía
            // salir de otro juego/build/mods entre
            // renders. Ambigua no es una sala (r63).
            if let previa = txt[baja], previa != valor {
                return nil
            }
            txt[baja] = valor
        }
        // Como RoomTxt.decode: versión 1..9999 en dígitos,
        // nombre obligatorio limpio de 32 bytes en cualquier
        // versión, hex sin distinguir mayúsculas y «c»
        // obligatorio en v1.
        guard let v = txt["v"],
              // number() del original: 1 a 5 dígitos y
              // rango 1..9999 («00001» es la v1; con
              // {1,4} esa sala era invisible aquí).
              ModKits.esDigitosASCII(v, minimo: 1,
                                     maximo: 5),
              let version = Int(v),
              (1...9999).contains(version) else { return nil }
        let titleID = txt["t"].flatMap {
            ModKits.esHexASCII($0, minimo: 16, maximo: 16)
                ? $0.uppercased() : nil
        }
        // Sin invisibles/bidi: una sala de un par se
        // pintaba con el nombre de otra.
        // El tope es del nombre crudo, como name() del
        // original: uno de más de 32 bytes que al
        // limpiar invisibles bajaba de 32 entraba aquí
        // y allí la sala entera se rechaza.
        guard (txt["n"] ?? "").utf8.count <= 32 else {
            return nil
        }
        // trim() de Java, como RoomTxt.name: un nombre
        // de solo NBSP es sala allí y se rechazaba aquí.
        let nombreLimpio = ModKits.recortarJava(
            ModsYTrucosAplicados.nombreVisibleSeguro(txt["n"] ?? ""))
        guard !nombreLimpio.isEmpty else { return nil }
        if version != 1 {
            return SalaAnunciada(
                version: version, titleID: titleID, build: nil,
                mods: sinMods, nombre: nombreLimpio,
                cuenta: 0, maximo: 0, puerto: puertoPorDefecto,
                versionVisible: nil)
        }
        guard let titleID,
              let modsCrudos = txt["m"],
              ModKits.esHexASCII(modsCrudos, minimo: 16,
                                 maximo: 16),
              let puertoTexto = txt["p"],
              ModKits.esDigitosASCII(puertoTexto, minimo: 1,
                                     maximo: 5),
              let puerto = Int(puertoTexto),
              (1...65535).contains(puerto),
              txt["c"] != nil, txt["b"] != nil
        else { return nil }
        let mods = modsCrudos.lowercased()
        // En v1 la build viene siempre («-» si no se
        // sabe): sin el campo no es una sala v1.
        var build: String?
        if let b = txt["b"], b != "-" {
            guard ModKits.esHexASCII(b, minimo: 16,
                                     maximo: 16)
            else { return nil }
            build = b.lowercased()
        }
        var cuenta = 0
        var maximo = 0
        if let c = txt["c"], c != "-" {
            let partes = c.split(separator: "/",
                                 omittingEmptySubsequences: false)
                .map(String.init)
            guard partes.count == 2,
                  // number(): hasta 5 dígitos
                  // («0001/0008» vale en el original).
                  partes.allSatisfy({
                      ModKits.esDigitosASCII($0, minimo: 1,
                                             maximo: 5)
                  }),
                  let n = Int(partes[0]), let m = Int(partes[1]),
                  n >= 0, m >= 1, m <= 8, n <= m
            else { return nil }
            cuenta = n
            maximo = m
        }
        var visible: String?
        if let d = txt["d"], d != "-",
           esVersionVisible(d) {
            visible = d
        }
        return SalaAnunciada(
            version: 1, titleID: titleID, build: build, mods: mods,
            nombre: nombreLimpio, cuenta: cuenta, maximo: maximo,
            puerto: puerto, versionVisible: visible)
    }

    private static func recortarUTF8(_ texto: String,
                                     maximoBytes: Int) -> String {
        // Por punto de código, como RoomTxt.cut: por
        // grafema, un nombre con marcas combinantes o
        // ZWJ se cortaba antes que en Android y la sala
        // se anunciaba con otro nombre.
        var salida = ""
        var bytes = 0
        for escalar in texto.unicodeScalars {
            let n = escalar.value < 0x80 ? 1
                : escalar.value < 0x800 ? 2
                : escalar.value < 0x10000 ? 3 : 4
            if bytes + n > maximoBytes { break }
            salida.unicodeScalars.append(escalar)
            bytes += n
        }
        return salida
    }

    static func nombreServicioNuevo() -> String {
        String(format: "Peanuts-%08x", UInt32.random(in: 0...UInt32.max))
    }

    // MARK: Código de sala (RoomCode)

    private static let base32 = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    struct Endpoint: Equatable {
        let ip: UInt32
        let puerto: Int
        var direccion: String {
            "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF)"
                + ".\((ip >> 8) & 0xFF).\(ip & 0xFF)"
        }
        var texto: String { "\(direccion):\(puerto)" }
    }

    private static func b32(_ valor: UInt64, _ caracteres: Int) -> String {
        var salida = ""
        var v = valor
        for _ in 0..<caracteres {
            salida = String(base32[Int(v & 31)]) + salida
            v >>= 5
        }
        return salida
    }

    static func codigoSala(ip: UInt32, puerto: Int) -> String? {
        // Solo LAN también al crear el código: con una IP
        // pública (en0 fuera de Wi-Fi) el código la enseñaba
        // y el otro lado lo rechazaba por no ser LAN.
        guard esLAN(ip), (1...65535).contains(puerto)
        else { return nil }
        let codigo: String
        if ip >> 16 == 0xC0A8 {
            codigo = "C" + b32(UInt64(ip & 0xFFFF), 4)
        } else if ip >> 20 == 0xAC1 {
            codigo = "B" + b32(UInt64(ip & 0xFFFFF), 4)
        } else if ip >> 24 == 10 {
            codigo = "A" + b32(UInt64(ip & 0xFFFFFF), 5)
        } else {
            codigo = "D" + b32(UInt64(ip), 7)
        }
        return puerto == puertoPorDefecto
            ? codigo : codigo + b32(UInt64(puerto), 4)
    }

    /// Como RoomCode.lan: solo direcciones de la red local.
    /// Sin esto, un código/dirección de internet armaba una
    /// unión join:<IP pública> pese a DM_COOP_INTERNET=0.
    static func esLAN(_ ip: UInt32) -> Bool {
        ip >> 24 == 127 || ip >> 24 == 10 || ip >> 20 == 0xAC1
            || ip >> 16 == 0xC0A8 || ip >> 16 == 0xA9FE
    }

    /// Lee un código de sala o una dirección «a.b.c.d[:puerto]».
    static func endpoint(deCodigoOTexto texto: String) -> Endpoint? {
        // Un código/dirección real ocupa decenas de
        // caracteres: pegar megas se transformaba entero
        // varias veces antes de rechazarlo por largo.
        guard texto.utf8.count <= 128 else { return nil }
        // trim() de Java, como RoomCode.join/address: un
        // código pegado con salto final vale allí y aquí
        // se rechazaba; uno con NBSP al revés (r48).
        let limpio = ModKits.recortarJava(texto)
        if let endpoint = endpointDeDireccion(limpio) {
            return esLAN(endpoint.ip) ? endpoint : nil
        }
        var s = limpio.uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "L", with: "1")
            .replacingOccurrences(of: "O", with: "0")
        guard let primera = s.first else { return nil }
        let cuerpo: Int
        let maximo: UInt64
        switch primera {
        case "C": cuerpo = 4; maximo = 1 << 16
        case "B": cuerpo = 4; maximo = 1 << 20
        case "A": cuerpo = 5; maximo = 1 << 24
        case "D": cuerpo = 7; maximo = 1 << 32
        default: return nil
        }
        guard s.count == 1 + cuerpo || s.count == 1 + cuerpo + 4
        else { return nil }
        s = String(s.dropFirst())
        func valor(_ trozo: String) -> UInt64? {
            var v: UInt64 = 0
            for caracter in trozo {
                guard let i = base32.firstIndex(of: caracter)
                else { return nil }
                v = v << 5 | UInt64(i)
            }
            return v
        }
        guard let v = valor(String(s.prefix(cuerpo))), v < maximo
        else { return nil }
        let ip: UInt32
        switch primera {
        case "C": ip = 0xC0A8_0000 | UInt32(v)
        case "B": ip = 0xAC10_0000 | UInt32(v)
        case "A": ip = 0x0A00_0000 | UInt32(v)
        default: ip = UInt32(v)
        }
        var puerto = puertoPorDefecto
        if s.count > cuerpo {
            guard let p = valor(String(s.dropFirst(cuerpo))),
                  p >= 1, p <= 65535 else { return nil }
            puerto = Int(p)
        }
        guard esLAN(ip) else { return nil }
        return Endpoint(ip: ip, puerto: puerto)
    }

    static func endpointDeDireccion(_ textoCrudo: String) -> Endpoint? {
        // RoomCode.address recorta con trim() de Java.
        let texto = ModKits.recortarJava(textoCrudo)
        // Sin omitir vacíos: «192.168.1.1:» o «192.168..1»
        // no son una dirección (RoomCode.address parte
        // con -1 y exige las cuatro partes).
        let partes = texto.split(separator: ":",
                                 omittingEmptySubsequences: false)
            .map(String.init)
        guard partes.count == 1 || partes.count == 2 else { return nil }
        let octetos = partes[0].split(
            separator: ".", omittingEmptySubsequences: false)
            .map(String.init)
        guard octetos.count == 4 else { return nil }
        var ip: UInt32 = 0
        for octeto in octetos {
            // Ceros a la izquierda sí, como RoomCode.decimal
            // («192.168.001.010» es la misma dirección);
            // «+1» o « 1» no: solo dígitos, hasta tres.
            guard octeto.count <= 3,
                  octeto.allSatisfy({ $0.isNumber
                      && $0.isASCII }),
                  let n = UInt32(octeto), n <= 255
            else { return nil }
            ip = ip << 8 | n
        }
        var puerto = puertoPorDefecto
        if partes.count == 2 {
            guard partes[1].count <= 5,
                  partes[1].allSatisfy({ $0.isNumber
                      && $0.isASCII }),
                  let p = Int(partes[1]),
                  (1...65535).contains(p)
            else { return nil }
            puerto = p
        }
        return Endpoint(ip: ip, puerto: puerto)
    }

    /// La IPv4 de esta Wi-Fi (en0), para el código de sala propio.
    /// Cacheada 1 s (r95): el código propio se
    /// pinta en cada render/tecla de Local y
    /// getifaddrs enumeraba interfaces y
    /// asignaba el nombre de cada una por
    /// render. Solo se enseña ese código con
    /// ella; un cambio de IP tarda ≤1 s en
    /// verse.
    private static let cerrojoIpLocal = NSLock()
    private static var cacheIpLocal:
        (cuando: Date, ip: UInt32?)?
    static func ipLocal() -> UInt32? {
        cerrojoIpLocal.lock()
        if let cache = cacheIpLocal {
            // Edad con suelo (r96): sin él, un reloj
            // de pared movido atrás (corrección NTP,
            // ajuste manual) daba edad negativa, que
            // siempre es «< TTL», y la caché quedaba
            // congelada hasta que el reloj alcanzaba
            // el sello: código de sala con la IP
            // vieja, huella Local vieja y armado
            // viejo durante horas con la app viva.
            // Edad negativa = recalcular, el lado
            // seguro; en hora normal, lo mismo.
            let edad = Date().timeIntervalSince(cache.cuando)
            if edad >= 0, edad < 1 {
                cerrojoIpLocal.unlock()
                return cache.ip
            }
        }
        cerrojoIpLocal.unlock()
        let ip = ipLocalSinCache()
        cerrojoIpLocal.lock()
        cacheIpLocal = (Date(), ip)
        cerrojoIpLocal.unlock()
        return ip
    }

    private static func ipLocalSinCache() -> UInt32? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let primera = interfaces
        else { return nil }
        defer { freeifaddrs(interfaces) }
        var actual: UnsafeMutablePointer<ifaddrs>? = primera
        var reservaFisica: UInt32?
        var reservaOtra: UInt32?
        var reservaVirtual: UInt32?
        var enlaceLocal: UInt32?
        while let interfaz = actual {
            defer { actual = interfaz.pointee.ifa_next }
            // Solo interfaces levantadas y sin loopback:
            // en0 caída o con una IP pública se devolvía tal
            // cual y el código salía nulo o inútil aunque
            // hubiera LAN por otra interfaz (punto de
            // acceso, bridge), y la reserva podía ser la IP
            // pública del móvil o de una VPN.
            guard interfaz.pointee.ifa_flags
                    & UInt32(IFF_UP) != 0,
                  interfaz.pointee.ifa_flags
                    & UInt32(IFF_LOOPBACK) == 0,
                  let direccion = interfaz.pointee.ifa_addr,
                  direccion.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            let nombre = String(cString: interfaz.pointee.ifa_name)
            let ip = direccion.withMemoryRebound(
                to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            // Nunca datos móviles (LanAddress: las
            // operadoras dan 10.x también): pdp_ip de
            // reserva enseñaba un código A… a una IP de
            // operadora que nadie en la Wi-Fi alcanza.
            guard esLAN(ip), ip >> 24 != 127,
                  !nombre.hasPrefix("pdp_ip") else { continue }
            if ip >> 16 == 0xA9FE {
                // 169.254: solo si no hay LAN de verdad.
                if enlaceLocal == nil { enlaceLocal = ip }
                continue
            }
            if nombre == "en0" { return ip }
            // Una VPN (utun) con IP 10.x o AWDL quedaban de
            // reserva por orden de enumeración y el código
            // de sala apuntaba a una IP que el otro
            // dispositivo en la Wi-Fi no alcanza, habiendo
            // bridge del punto de acceso u otra en*.
            if nombre.hasPrefix("bridge") || nombre.hasPrefix("en") {
                if reservaFisica == nil { reservaFisica = ip }
            } else if ["utun", "awdl", "llw",
                       "ipsec", "gif", "stf"]
                        .contains(where: nombre.hasPrefix) {
                if reservaVirtual == nil { reservaVirtual = ip }
            } else if reservaOtra == nil {
                reservaOtra = ip
            }
        }
        return reservaFisica ?? reservaOtra
            ?? reservaVirtual ?? enlaceLocal
    }

    // MARK: ID de jugador (PlayerId, DM_UID)

    static func idJugadorValido(_ texto: String) -> Bool {
        // \z, no $: en ICU $ casa antes del salto final y
        // un ID guardado «<32 hex>\n» pasaba por válido y
        // salía tal cual en la línea DM_UID del arranque.
        ModKits.esHexASCII(texto, minimo: 32, maximo: 32,
                           soloMinusculas: true)
            && texto != primerUID
            && texto != String(repeating: "0", count: 32)
    }

    static func idJugadorNuevo() -> String {
        var id = ""
        repeat {
            id = ModKits.hexMinusculas(
                (0..<16).map { _ in
                    UInt8.random(in: 0...255)
                })
        } while !idJugadorValido(id)
        return id
    }

    // MARK: Compatibilidad de una sala (RoomCompat)

    enum Compatibilidad {
        case bien, otroProtocolo, otroJuego, otraVersion
        case otrosMods, sinConstruir, llena
        var texto: String {
            switch self {
            case .bien: return "Abierta"
            case .otroProtocolo: return "Necesita un Peanuts más nuevo"
            case .otroJuego: return "Otro juego"
            case .otraVersion: return "Otra versión"
            case .otrosMods: return "Otros mods"
            case .sinConstruir: return "Construye el juego primero"
            case .llena: return "Llena"
            }
        }
    }

    /// Invariantes de compatibilidad de este
    /// juego, una vez por render (r94): cada sala
    /// recalculaba mayúsculas del titleID,
    /// minúsculas de la huella, prefijo del build
    /// y su validación hex.
    struct ContextoCompatibilidad {
        let tituloMayus: String?
        let buildPrefijo: String?
        let modsMinus: String?

        init(titleID: String, build: String?,
             mods: String) {
            // Plegado ASCII, no uppercased(): un
            // juegoID guardado con ligadura
            // («0100…\u{FB00}», 15 caracteres) subía a
            // «…FF» y la sala de otro juego salía
            // compatible y armable desde este (r54).
            // Longitud real (r91): la sala trae
            // hex16 o nil y un titleID guardado de
            // megas se copiaba entero por sala.
            tituloMayus = titleID.utf8.count == 16
                ? mayusculasASCII(titleID) : nil
            // RoomCompat.Local: un build que no es
            // 16–64 hex es «no se sabe», no un
            // build que casa por su prefijo.
            if let build,
               ModKits.esHexASCII(build, minimo: 16,
                                  maximo: 64) {
                buildPrefijo = minusculasASCII(
                    String(build.prefix(16)))
            } else {
                buildPrefijo = nil
            }
            // Igual con mods (r91): hex16 o sinMods.
            modsMinus = mods.utf8.count == 16
                ? minusculasASCII(mods) : nil
        }
    }

    static func compatibilidad(
        sala: SalaAnunciada,
        contexto: ContextoCompatibilidad,
        construido: Bool
    ) -> Compatibilidad {
        // Orden de RoomCompat: protocolo, juego, construido,
        // build, mods; llena al final (antes una sala llena
        // tapaba el «construye el juego primero»).
        if sala.version != 1 { return .otroProtocolo }
        guard let tituloMayus = contexto.tituloMayus,
              sala.titleID == tituloMayus else {
            return .otroJuego
        }
        guard construido,
              let buildPrefijo = contexto.buildPrefijo
        else { return .sinConstruir }
        if let suya = sala.build, suya != buildPrefijo {
            return .otraVersion
        }
        if sala.mods != contexto.modsMinus {
            return .otrosMods
        }
        if sala.llena { return .llena }
        return .bien
    }

    static func compatibilidad(
        sala: SalaAnunciada, titleID: String, build: String?,
        mods: String, construido: Bool
    ) -> Compatibilidad {
        compatibilidad(
            sala: sala,
            contexto: ContextoCompatibilidad(
                titleID: titleID, build: build, mods: mods),
            construido: construido)
    }

    // MARK: Huella de mods (ModsFingerprint, DM_COOP_MODS)

    /// FNV-1a 64 de las líneas canónicas ordenadas; sin líneas, el
    /// valor de «nada activo». Las líneas las da quien conoce los
    /// archivos que el arranque lee (romfs/trucos/variante).
    static func huellaMods(lineas: [String]) -> String {
        guard !lineas.isEmpty else { return sinMods }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        // Orden String.compareTo del original (unidades
        // UTF-16), no el de escalares de sorted(): una
        // ruta con un carácter fuera del BMP (surrogado
        // D800…) frente a otra con U+E000–U+FFFF ordenaba
        // al revés que en Android y la huella salía otra
        // para los mismos mods: se rechazaban entre sí.
        for linea in lineas.sorted(by: {
            $0.utf16.lexicographicallyPrecedes($1.utf16)
        }) {
            // Sin linea + "\n" copiando cada línea
            // (r94); mismos bytes FNV.
            for byte in linea.utf8 {
                h ^= UInt64(byte)
                h &*= 0x100_0000_01b3
            }
            h ^= 0x0A
            h &*= 0x100_0000_01b3
        }
        return ModKits.hexMinusculas(
            (0..<8).map { UInt8(truncatingIfNeeded:
                h >> UInt64(56 - 8 * $0)) })
    }

    /// Líneas de trucos que corren para la huella, como
    /// ModsFingerprint: master siempre (con «Trucos
    /// activados») y los encendidos; clave = build (el stem
    /// del archivo fusionado), no el nombre del archivo
    /// importado, que en otro dispositivo puede ser otro.
    /// Palabras de código en mayúsculas cortadas a 8 dígitos.
    static func lineasTrucos(_ trucos: [TrucoJuego],
                             build: String? = nil,
                             trucosActivados: Bool = false) -> [String] {
        guard trucosActivados else { return [] }
        // Solo los que corren de verdad: sin build del pack
        // no hay archivo fusionado que el motor lea, y uno
        // que declara otro build se excluye al fusionar.
        // Contarlos hacía que dos dispositivos con el mismo
        // juego se rechazaran por trucos que no corrían.
        guard let build,
              ModKits.esHexASCII(build, minimo: 16,
                                 maximo: 64)
        else { return [] }
        let clave = mayusculasASCII(
            String(build.prefix(16)))
        // En el orden del archivo fusionado (masters
        // primero) y con sus topes: pasados 256 trucos,
        // 8192 palabras o 4 MiB el archivo entero
        // (FILE_MAX), el motor no los corre. Los bytes se
        // cuentan con la misma clave que la fusión.
        let ordenados = ModsYTrucosAplicados
            .mastersPrimero(trucos)
        // Lista, no conjunto: el original añade una línea
        // por entrada que corre, duplicados incluidos
        // (dos trucos con el mismo código, o el mismo
        // master dos veces, son dos líneas «k»); con un
        // Set la huella era otra que en Android.
        var salida: [String] = []
        var usados: [String] = []
        var bytesArchivo = 0
        for (truco, esMaster) in ordenados {
            if let declarado = ModsYTrucosAplicados
                .buildDeclarado(nombreArchivo: truco.nombreArchivo),
               declarado != clave {
                continue
            }
            guard usados.count < 256 else { break }
            let codigo = ModsYTrucosAplicados.codigoLimpio(truco)
            // Como la fusión: cabecera de grupo, «Restore
            // Code» y no soportado no corren ni ocupan
            // plaza; contarlos hacía la huella distinta
            // de la del mismo archivo en el original.
            guard !codigo.isEmpty,
                  ModsYTrucosAplicados.entraEnFusion(
                      nombre: truco.nombre, codigo: codigo,
                      esMaster: esMaster)
            else { continue }
            let claveTruco = ModsYTrucosAplicados.claveTruco(
                nombre: truco.nombre, usados: usados)
            let bytesBloque = claveTruco.utf8.count + 2 + 1
                + codigo.utf8.count + 1
            guard ModsYTrucosAplicados.palabrasCodigo(codigo)
                      <= 8192,
                  bytesArchivo + bytesBloque <= 4 << 20
            else { continue }
            bytesArchivo += bytesBloque
            usados.append(claveTruco.lowercased())
            guard esMaster || truco.activado else { continue }
            // Hash incremental de las palabras en
            // mayúsculas unidas por espacio (r94):
            // se construía el array de hasta 8.192
            // palabras, su unido y su Data por truco
            // en cada huella. El código limpio es
            // hex ASCII; palabras de 8 dígitos.
            // Mismos bytes hasheados.
            var hash = SHA256()
            var primeraPalabra = true
            var palabra: [UInt8] = []
            func cierraPalabra() {
                guard !palabra.isEmpty else { return }
                if !primeraPalabra {
                    hash.update(data: Data([32]))
                }
                primeraPalabra = false
                hash.update(data: Data(palabra))
                palabra.removeAll(keepingCapacity: true)
            }
            for byte in codigo.utf8 {
                if byte == 32 || byte == 9
                    || byte == 10 || byte == 13 {
                    cierraPalabra()
                } else {
                    palabra.append(
                        byte >= 97 && byte <= 122
                            ? byte - 32 : byte)
                    if palabra.count == 8 {
                        cierraPalabra()
                    }
                }
            }
            cierraPalabra()
            salida.append("k\t\(clave)\t"
                + ModKits.hexMinusculas(hash.finalize()))
        }
        return salida
    }

    /// Huella completa del próximo arranque, como
    /// ModsFingerprint: romfs de los mods activados (el
    /// primero en el orden gana cada ruta, sobre lo ya
    /// escenificado en root/mods-stage) + trucos que corren.
    /// Antes solo contaban los trucos y con otra clave: dos
    /// dispositivos con mods distintos se veían compatibles
    /// aquí y el módulo los rechazaba al unirse. Un archivo
    /// ilegible vale «unreadable», como el original.
    // Caché corta de la huella: la pantalla Local la pide
    // en cada render (cada tecla del nombre) y enumerar el
    // romfs escenificado de cada mod congelaba la UI. La
    // clave lleva todo lo que la cambia desde la app
    // (mods activados, trucos, build); un cambio en disco
    // ajeno tarda como mucho el TTL en verse.
    private static let cerrojoHuella = NSLock()
    private static var cacheHuella: (clave: String, valor: String,
                                     cuando: Date)?
    private static let cerrojoVarianteEnv = NSLock()
    private static var cacheVarianteEnv:
        [String: (sello: String,
                  valores: [String: String])] = [:]

    static func huellaActual(juegoID: String, mods: [ModJuego],
                             trucos: [TrucoJuego],
                             trucosActivados: Bool,
                             build: String?) -> String {
        // La variante que corre (DM_PATCH_VARIANT, línea
        // «v» del original): cambia el código del juego.
        // La efectiva, en el orden del arranque
        // (interruptores fijados, env.txt, entorno extra,
        // env-<title ID>.txt; la última gana): mirar solo
        // el entorno extra dejaba fuera la fijada en el
        // catálogo o en env.txt y dos dispositivos con
        // variantes distintas se veían compatibles.
        var variante = ""
        var manualVariante = false
        var nombreVarianteManual = ""
        // Fps/aspecto manuales efectivos: la variante
        // disparada sigue a ellos, como al arrancar, no
        // solo a la elección de la página. Presencia
        // aparte del valor, como lineaManualLimite/
        // lineaManualAspecto del arranque: una línea
        // manual vacía o inválida pisa la elección y
        // no dispara por ella; sin presencia, la huella
        // caía a la elección y contaba una variante
        // que no corre (o al revés con «60fps», que el
        // atoi del host pacea a 60 y aquí era nil).
        var manualLimite: Int?
        var manualLimitePresente = false
        var manualAspecto: String?
        var manualAspectoPresente = false
        func aplicaVariante(_ valor: String) {
            manualVariante = true
            // Solo el recorte del arranque
            // (ultimoValor): transformar espacios
            // Unicode/controles y cortar a 256 hacía
            // casar en la huella una fila que al
            // arrancar no casa (y perder la que sí,
            // p. ej. con NBSP en el nombre).
            nombreVarianteManual =
                ModKits.recortarJava(valor)
        }
        func aplicaClave(_ clave: String, _ valor: String) {
            switch clave {
            case "DM_PATCH_VARIANT":
                aplicaVariante(valor)
            case "DM_FPS_LIMIT":
                manualLimitePresente = true
                // Como atoi del host, igual que el
                // arranque: signo y prefijo de dígitos
                // ASCII («60fps» = 60); sin dígitos o
                // con desbordamiento, nil pero presente.
                var resto = Substring(
                    ModKits.recortarJava(valor))
                var signo = 1
                if resto.hasPrefix("-") {
                    signo = -1
                    resto = resto.dropFirst()
                } else if resto.hasPrefix("+") {
                    resto = resto.dropFirst()
                }
                let digitos = resto.prefix {
                    $0.isASCII && $0.isNumber
                }
                manualLimite = digitos.isEmpty
                    ? nil
                    : Int(digitos).map { signo * $0 }
            case "DM_VK_PICTURE_ASPECT":
                manualAspectoPresente = true
                // La misma validación del arranque: un
                // aspecto manual inválido deja el
                // efectivo a nil, no cae a la elección
                // ni dispara por su texto crudo.
                let limpio = ModKits.recortarJava(valor)
                manualAspecto = esAspecto(limpio)
                    ? limpio : nil
            default:
                break
            }
        }
        func aplicaLineas<S: Sequence>(_ lineas: S)
        where S.Element: StringProtocol {
            for linea in lineas {
                // Sin quitar el BOM: esa línea no pasa
                // lineasManuales al arrancar y su
                // variante/límite/aspecto no corre; contarla
                // hacía la huella de otra cosa (r45).
                let limpia = ModKits.recortarJavaTrozo(
                    linea[...])
                // «CLAVE =valor» vale al arrancar: sin
                // verlo, la variante/límite/aspecto que
                // corre no entraba en la huella.
                for clave in ["DM_PATCH_VARIANT",
                              "DM_FPS_LIMIT",
                              "DM_VK_PICTURE_ASPECT"] {
                    if let valor = ModsYTrucosAplicados
                        .valorEnv(limpia, clave: clave) {
                        aplicaClave(clave, valor)
                    }
                }
            }
        }
        // Las claves que disparan variante en un env.txt,
        // cacheadas por fecha y tamaño: se leía y partía
        // entero (hasta 1 MiB) en cada render, antes
        // incluso de mirar la caché de la huella.
        func valoresEnv(_ nombreArchivo: String)
            -> [String: String] {
            guard let documentos = FileManager.default.urls(
                    for: .documentDirectory,
                    in: .userDomainMask).first else { return [:] }
            let carpeta = documentos
                .appendingPathComponent("Peanuts",
                                        isDirectory: true)
            let url = carpeta
                .appendingPathComponent(nombreArchivo)
            // Enlazados no cuentan, como al arrancar
            // (lineasArchivoEnv los rechaza): la huella
            // contaba la variante de un env de otra
            // carpeta que no corre (r45).
            guard !PartidasJuegoView.esEnlace(carpeta),
                  !PartidasJuegoView.esEnlace(url)
            else { return [:] }
            let valores = try? url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey,
                .creationDateKey])
            // Creación en el sello (r83): env restaurado
            // con tamaño/mtime servía la variante vieja
            // y dos dispositivos se veían compatibles.
            let sello = "\(valores?.fileSize ?? -1)\u{1}"
                + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                + "\u{1}\((valores?.creationDate?.timeIntervalSince1970) ?? 0)"
            cerrojoVarianteEnv.lock()
            if let guardada = cacheVarianteEnv[nombreArchivo],
               guardada.sello == sello {
                cerrojoVarianteEnv.unlock()
                return guardada.valores
            }
            cerrojoVarianteEnv.unlock()
            var encontrados: [String: String] = [:]
            if let datos = url.datosSiNoPasaDe(1 << 20) {
                // Con reemplazo U+FFFD, como el envLines
                // del original y el arranque tras r52-ui:
                // un byte Latin-1 en un comentario tiraba
                // la huella entera de este archivo y la
                // variante/límite/aspecto que sí corre no
                // entraba (dos dispositivos con variantes
                // distintas se veían compatibles).
                // Sin quitar el BOM, como al arrancar
                // (r45); el NUL lo tira valorEnv.
                let texto = ModKits.textoJavaUTF8(datos)
                for linea in ModKits.trozosEnvSinVacias(texto) {
                    let limpia =
                        ModKits.recortarJavaTrozo(linea)
                    if limpia.hasPrefix("#") { continue }
                    for clave in ["DM_PATCH_VARIANT",
                                  "DM_FPS_LIMIT",
                                  "DM_VK_PICTURE_ASPECT"] {
                        if let valor = ModsYTrucosAplicados
                            .valorEnv(limpia, clave: clave) {
                            encontrados[clave] = valor
                        }
                    }
                }
            }
            // r287 (05-1): el tope era de archivos
            // (65), no de bytes: cada valor podía
            // ser la línea entera de 1 MiB y tres
            // claves por env-<title>.txt retenían
            // ~195 MiB entre todos. Pasado un total
            // generoso se devuelve igual sin
            // cachear, como cacheEnvManual; un env
            // real trae valores cortos.
            let bytesValores = encontrados.values
                .reduce(0) {
                    $0 + $1.utf8.prefix(8193).count
                }
            if bytesValores <= 8192 {
                cerrojoVarianteEnv.lock()
                if cacheVarianteEnv.count > 64 {
                    cacheVarianteEnv.removeAll()
                }
                cacheVarianteEnv[nombreArchivo] =
                    (sello, encontrados)
                cerrojoVarianteEnv.unlock()
            }
            return encontrados
        }
        func aplicaValores(_ valores: [String: String]) {
            // Orden fijo entre claves: cada una manda en
            // lo suyo, no se pisan entre sí.
            for clave in ["DM_PATCH_VARIANT", "DM_FPS_LIMIT",
                          "DM_VK_PICTURE_ASPECT"] {
                if let valor = valores[clave] {
                    aplicaClave(clave, valor)
                }
            }
        }
        // Entorno extra partido una vez (r89): se
        // partía y copiaba línea a línea cuatro
        // veces en cada render —variante y los tres
        // manuales—, antes incluso de mirar la
        // caché de la huella; con un entorno extra
        // guardado de megas eso congelaba la
        // pantalla Local en cada tecla.
        var lineasExtraCache: [Substring]?
        func lineasExtra() -> [Substring] {
            if let lineasExtraCache { return lineasExtraCache }
            let lineas = Tienda.compartida?
                .ajustesDeJuego(id: juegoID)?
                .wrappedValue.entornoExtra
                .map(ModKits.trozosEnvSinVacias) ?? []
            lineasExtraCache = lineas
            return lineas
        }
        if let tienda = Tienda.compartida,
           let ajustes = tienda.ajustesDeJuego(id: juegoID)?
               .wrappedValue {
            // Interruptores: el juego gana al global, salvo
            // DM_FPS_LIMIT, de ámbito solo-por-juego (el
            // env global lo filtra) y con valor válido (el
            // env del catálogo descarta el que no lo es).
            // Como envTxt al arrancar: valor acotado a
            // 4096 bytes, saltos aplanados a espacios y
            // clave con NUL fuera (si la del juego lo
            // trae, gana la global); sin espejarlo, un
            // fijado «\n60»/«\n4:3» corría y la huella
            // no lo veía, y uno con NUL se contaba sin
            // correr. Y con el juicio de tipo del
            // catálogo (r253-07.4): una variante o un
            // aspecto fuera de sus opciones ya no
            // salen al env y la huella los seguía
            // contando, con el global válido tapado.
            func fijadoEnv(_ clave: String) -> String? {
                for crudo in [ajustes.interruptores[clave],
                              tienda.ajustes
                                  .interruptoresGlobales[clave]]
                    .compactMap({ $0 }) {
                    if let sale = CatalogoInterruptores
                        .valorQueSale(
                            clave: clave, valor: crudo) {
                        return sale
                    }
                }
                return nil
            }
            if let fijada = fijadoEnv("DM_PATCH_VARIANT") {
                aplicaVariante(fijada)
            }
            if let fijado = ajustes.interruptores[
                    "DM_FPS_LIMIT"] {
                let aplanado = textoAcotado(
                    fijado, maximo: 4096)
                    .components(separatedBy: .newlines)
                    .joined(separator: " ")
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                if ["0", "15", "20", "30", "40", "45",
                    "60", "90", "120"].contains(aplanado) {
                    aplicaClave("DM_FPS_LIMIT", aplanado)
                }
            }
            if let fijado = fijadoEnv(
                    "DM_VK_PICTURE_ASPECT") {
                aplicaClave("DM_VK_PICTURE_ASPECT", fijado)
            }
            aplicaValores(valoresEnv("env.txt"))
            // CRLF: split(separator: "\n") no corta y
            // la variante/límite/aspecto manuales del
            // entorno extra no entraban en la huella.
            aplicaLineas(lineasExtra())
            if !juegoID.isEmpty,
               // También SINID-… (con guion), como al
               // arrancar: su env-<id>.txt fijaba la
               // variante que corre y la huella no la
               // contaba, así que dos dispositivos con
               // variantes distintas se veían compatibles.
               // Solo ASCII, como al arrancar: con un id
               // guardado con letras Unicode («SINID-é»)
               // ese env-<id>.txt no corre y la huella
               // contaba su variante/límite/aspecto
               // (r53, gemelo del detector).
               // Componente primero (r91), como el
               // detector: allSatisfy recorría un
               // juegoID de megas en cada render.
               juegoID.utf8.count <= 247,
               juegoID.allSatisfy({
                   $0.isASCII && ($0.isLetter || $0.isNumber
                       || $0 == "-" || $0 == "_")
               }) {
                aplicaValores(valoresEnv("env-\(juegoID).txt"))
            }
            if let juego = tienda.biblioteca.first(
                   where: { $0.id == juegoID }) {
                let overlays = RutasJuego.overlaysPack(
                    titleID: juego.catalogo.titleID)
                if manualVariante {
                    // Solo corre si el pack la trae completa,
                    // como al arrancar: contarla sin fila o
                    // incompleta hacía compatibles un pack
                    // con su código y otro sin él (misma
                    // huella «v») e incompatibles dos que
                    // corrían el código normal.
                    if overlays.variantes.contains(where: {
                        $0.nombre == nombreVarianteManual
                            && $0.lista
                    }) {
                        variante = nombreVarianteManual
                    }
                } else if let disparada = RutasJuego
                    .varianteDisparada(
                        overlays: overlays,
                        limiteFps: manualLimitePresente
                            ? manualLimite
                            : juego.catalogo
                                .limiteFpsEfectivo(
                                    eleccion: ajustes.limiteFps,
                                    global: tienda.ajustes
                                        .limiteFpsGlobal),
                        relacionAspecto: manualAspectoPresente
                            ? manualAspecto
                            : juego.catalogo
                                .relacionAspectoValida(
                                    ajustes.relacionAspecto),
                        catalogo: juego.catalogo),
                    disparada.lista {
                    // Sin línea manual de variante, la que
                    // dispara el límite/aspecto efectivo
                    // también corre (su código cambia el
                    // juego): sin contarla, dos dispositivos
                    // con distinto límite se veían
                    // compatibles y el módulo los rechazaba
                    // al unirse.
                    variante = disparada.nombre
                }
            }
        }
        // Overlay/trucos manuales efectivos: si una línea
        // manual de DM_ROMFS_OVERLAY/DM_CHEATS manda (en
        // el entorno extra o fuera de él), lo que corre
        // no es lo escenificado ni lo fusionado, y contar
        // eso hacía compatibles dos dispositivos con
        // overlays manuales distintos. Entra una marca
        // con la huella del valor manual: misma ruta
        // literal, misma huella; otra ruta se rechaza en
        // vez de fingirse compatible.
        func manualEfectivo(_ claveEnv: String,
                            esNuestra: (String) -> Bool)
            -> String? {
            guard let tienda = Tienda.compartida else {
                return nil
            }
            var delExtra: String?
            if tienda.ajustesDeJuego(id: juegoID) != nil {
                // CRLF como arriba: el overlay/trucos
                // manual no se veía y la huella contaba
                // lo escenificado que no corre.
                for linea in lineasExtra() {
                    // Sin quitar el BOM: no manda al
                    // arrancar (r45).
                    let limpia =
                        ModKits.recortarJavaTrozo(linea)
                    guard let valor = ModsYTrucosAplicados
                        .valorEnv(limpia, clave: claveEnv)
                    else { continue }
                    if !esNuestra(valor) { delExtra = valor }
                }
            }
            let fuera = ModsYTrucosAplicados
                .manualFueraDelEntornoExtra(
                    clave: claveEnv, tienda: tienda,
                    juegoID: juegoID)
            // env-<title ID>.txt va tras el entorno extra;
            // interruptores/env.txt van antes que él.
            if let fuera, fuera.fuente != "env.txt",
               fuera.fuente != "interruptores" {
                return fuera.valor
            }
            return delExtra ?? fuera?.valor
        }
        // Nuestra como en emitir: TODAS las carpetas del
        // overlay son de mods-stage de este juego (o del
        // id de antes de migrar, o de un mod de su lista).
        // Bastaba que una lo fuera: una línea mixta
        // «/manual:root/mods-stage/<id>/…» contaba como
        // nuestra, la huella contaba lo escenificado y
        // el arranque corría el overlay manual entero.
        // Perezoso (r89): plegar el id de todos los
        // mods del juego —uno guardado de megas se
        // copiaba entero— en cada render, antes de
        // la caché, aunque no hubiera línea manual
        // que juzgar. Solo se construye si un
        // overlay manual llega a preguntar por él.
        var idsModsHuellaCache: Set<String>?
        func idsModsHuella() -> Set<String> {
            if let idsModsHuellaCache {
                return idsModsHuellaCache
            }
            let ids = Set(mods.filter {
                $0.juegoID == juegoID
            // Resumida (r91): el id de megas se
            // plegaba entero y quedaba retenido en
            // cada render antes de la caché.
            }.map { ModKits.claveAPFSResumida($0.id) })
            idsModsHuellaCache = ids
            return ids
        }
        // Acotado (r91), como en emitir: un
        // juegoID guardado de megas se plegaba
        // entero en cada render antes de la caché.
        let juegoPlegado: String? =
            juegoID.utf8.count <= 1024
            ? ModKits.plegadoAPFS(juegoID) : nil
        // Zona exacta de cada clave, como en emitir: una
        // manual a otra zona o a una subcarpeta de romfs
        // contaba como nuestra y la huella contaba lo
        // escenificado, no el overlay que arranca.
        func esOverlayNuestro(_ valor: String,
                              zona: String) -> Bool {
            // Trozos sin copiar (r95), como en
            // emitir: la línea manual se copiaba
            // entera por carpeta y segmento en
            // cada render, antes de la caché.
            let dirs = valor.split(separator: ":")
            guard !dirs.isEmpty else { return false }
            return dirs.allSatisfy { dir in
                guard let marca = dir.range(
                    of: "root/mods-stage/") else { return false }
                let resto = dir[marca.upperBound...]
                    .split(separator: "/")
                // Prefiltros por bytes (r91), como en
                // emitir: segmentos manuales de megas
                // se plegaban enteros por carpeta en
                // cada render, antes de la caché.
                guard resto.count == 3,
                      resto[0].utf8.count <= 1024,
                      resto[1].utf8.count <= 1024,
                      resto[2].utf8.count
                          <= 4 * zona.utf8.count,
                      ModKits.plegadoAPFS(
                          String(resto[2])) == zona
                else { return false }
                // Como en emitir: el id de mod solo ata la
                // línea si lo de delante no es el title ID
                // de otro juego; con aquel delante y un mod
                // de id repetido en este, su overlay manual
                // contaba como nuestro y la huella contaba
                // lo escenificado de este, que no es lo que
                // arranca. Un SINID- es nuestro siempre.
                let otroTitulo = resto[0].utf8.count == 16
                    && resto[0].utf8.allSatisfy {
                        ($0 >= 48 && $0 <= 57)
                            || ($0 >= 65 && $0 <= 70)
                            || ($0 >= 97 && $0 <= 102)
                    }
                // Una vez (r90): resto[0] puede ser
                // de megas en una línea manual y se
                // plegaba dos veces por carpeta en
                // cada render, antes de la caché.
                let resto0Plegado =
                    ModKits.plegadoAPFS(String(resto[0]))
                return resto0Plegado == juegoPlegado
                    || resto0Plegado.hasPrefix("sinid-")
                    || (!otroTitulo
                        && idsModsHuella().contains(
                            // r245 (06-5): misma clave
                            // resumida que construyó el
                            // conjunto, con su prefijo.
                            ModKits.claveAPFSResumida(
                                String(resto[1]))))
            }
        }
        let manualRomfs = manualEfectivo(
            "DM_ROMFS_OVERLAY",
            esNuestra: { esOverlayNuestro($0, zona: "romfs") })
        // Nuestra como en sincronizarTrucos: también con
        // el id de antes de migrar (SINID-…) o con otra
        // caja. Solo el sufijo exacto contaba la línea
        // vieja como manual y la huella era la de un
        // overlay que ya no corre.
        let manualCheats = manualEfectivo("DM_CHEATS") { valor in
            // Trozo sin copiar (r95): el segmento
            // manual de megas se copiaba entero
            // antes de acotarlo por bytes.
            guard let marca = valor.range(
                    of: "root/cheats/", options: .backwards)
            else { return false }
            let segmento = valor[marca.upperBound...]
            // SINID- como componente único, como en
            // sincronizarTrucos: con subcarpeta es manual.
            // Acotado (r91): un segmento manual de
            // megas se plegaba entero en cada render.
            guard segmento.utf8.count <= 1024
            else { return false }
            let segmentoPlegado =
                ModKits.plegadoAPFS(String(segmento))
            return segmentoPlegado == juegoPlegado
                || (segmentoPlegado.hasPrefix("sinid-")
                    && PartidasJuegoView
                        .componenteSeguro(
                            String(segmento)))
        }
        // La SD escenificada también corre (DM_SDCARD_
        // OVERLAY: lo que el juego lee de la tarjeta, los
        // engage/ de Cobalt) y la huella no la contaba:
        // un mod solo-SD daba la huella de «sin mods» y
        // dos dispositivos con SD distinta se veían
        // compatibles. Igual su manual.
        let manualSD = manualEfectivo(
            "DM_SDCARD_OVERLAY",
            esNuestra: { esOverlayNuestro($0, zona: "sdcard") })
        // Manuales, ids y nombres por muestra acotada:
        // un manual puede ser una línea de 1 MiB y un
        // nombre/id guardado, de megas, y la clave los
        // copiaba y comparaba enteros en cada render
        // antes de mirar la caché. La caché caduca a
        // los 5 s: un cambio solo en el centro tarda
        // eso en verse, como el código de un truco.
        // Clave de caché hasheada por partes (r94):
        // se filtraban y mapeaban mods y trucos a
        // arrays de muestras, con Array(prefix/
        // suffix) por campo, y se unía todo en una
        // cadena potencialmente grande en cada
        // render/tecla, antes de mirar la caché.
        // Misma muestra acotada por campo (largo +
        // primeros y últimos 64 bytes) y cada
        // campo con su longitud al hashear, para
        // que un «\u{1}» guardado no desplace los
        // demás (r64). La caché caduca a los 5 s:
        // un cambio solo en el centro tarda eso en
        // verse, como antes.
        var hashClave = SHA256()
        // Un solo Data por campo (r95): eran
        // cinco asignaciones por campo —miles
        // de mods/trucos por render/tecla,
        // antes de mirar la caché—. Mismos
        // bytes hasheados, en el mismo orden.
        let muestraNula = Data([0x02])
        let activadoSi = Data([49, 0x01])
        let activadoNo = Data([48, 0x01])
        func meteMuestra(_ texto: String?) {
            guard let texto else {
                hashClave.update(data: muestraNula)
                return
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(160)
            bytes.append(contentsOf:
                "\(texto.utf8.count):".utf8)
            bytes.append(contentsOf:
                texto.utf8.prefix(64))
            bytes.append(0x01)
            bytes.append(contentsOf:
                texto.utf8.suffix(64))
            bytes.append(0x01)
            hashClave.update(data: Data(bytes))
        }
        meteMuestra(juegoID)
        meteMuestra(build)
        hashClave.update(data: trucosActivados
            ? activadoSi : activadoNo)
        meteMuestra(variante)
        meteMuestra(manualRomfs)
        meteMuestra(manualCheats)
        meteMuestra(manualSD)
        for mod in mods
        where mod.juegoID == juegoID && mod.activado {
            meteMuestra(mod.id)
        }
        // Nombre y archivo también: renombrar un
        // truco cambia los bytes de su cabecera en
        // el archivo fusionado (qué entra bajo los
        // 4 MiB) y su archivo declara el build que
        // lo incluye o lo excluye; sin ellos la
        // caché servía la huella vieja.
        for truco in trucos where truco.juegoID == juegoID {
            meteMuestra(truco.id)
            hashClave.update(data: truco.activado
                ? activadoSi : activadoNo)
            meteMuestra(truco.nombre)
            meteMuestra(truco.nombreArchivo)
            meteMuestra(truco.codigo ?? "")
        }
        let clave = ModKits.hexMinusculas(
            hashClave.finalize())
        cerrojoHuella.lock()
        if let cache = cacheHuella, cache.clave == clave {
            // Edad con suelo, como ipLocal (r96).
            let edad = Date().timeIntervalSince(cache.cuando)
            if edad >= 0, edad < 5 {
                cerrojoHuella.unlock()
                return cache.valor
            }
        }
        cerrojoHuella.unlock()
        var lineas = manualCheats.map {
            ["k\tmanual\t"
             + ModKits.sha256Hex(Data($0.utf8))]
        } ?? lineasTrucos(
            trucos.filter { $0.juegoID == juegoID },
            build: build, trucosActivados: trucosActivados)
        // r249 (05-5): un overlay manual vacío o de solo
        // separadores («DM_ROMFS_OVERLAY=», «:», espacios)
        // no monta nada en el motor (hle_fs recorta y
        // strtok no da raíces), pero su marca hacía la
        // huella distinta de «sin mods» y dos dispositivos
        // sin nada corriendo se rechazaban. La zona
        // escenificada sigue sin contar (manualRomfs/SD
        // no son nil y emitir no emite la capa), solo se
        // va la marca. DM_CHEATS vacío no es esto: el
        // motor cae a <DM_ROOT>/cheats y su marca queda.
        func overlaySinRaices(_ valor: String) -> Bool {
            valor.utf8.allSatisfy {
                $0 == 0x20 || $0 == 0x09 || $0 == 0x0D
                    || $0 == 0x0A || $0 == 0x3A
            }
        }
        if let manualRomfs, !overlaySinRaices(manualRomfs) {
            lineas.append("r\t\u{1}manual\t"
                + ModKits.sha256Hex(Data(manualRomfs.utf8)))
        }
        if let manualSD, !overlaySinRaices(manualSD) {
            lineas.append("s\t\u{1}manual\t"
                + ModKits.sha256Hex(Data(manualSD.utf8)))
        }
        if !variante.isEmpty {
            lineas.append("v\t\(variante)\t-")
        }
        if manualRomfs == nil || manualSD == nil,
           let base = RutasJuego.base,
           PartidasJuegoView.componenteSeguro(juegoID),
           // Con «:» sincronizarMods no escenifica nada:
           // contar el staging viejo era la huella de un
           // overlay que no arranca.
           !juegoID.contains(":") {
            var visitadosHuella = 0
            var bytesLineas = 0
            // Los mismos que procesa sincronizarMods: únicos
            // por id y solo los 256 primeros activados. Sin el
            // tope, la huella contaba el romfs escenificado
            // viejo de mods que ya no entran en el overlay y
            // dos dispositivos con lo mismo corriendo se veían
            // incompatibles (el exceso ya se declara «No
            // aplicado» al sincronizar).
            var idsHuella: Set<String> = []
            // Plegado por caja/forma, como sincronizarMods:
            // dos id así comparten carpeta de staging y
            // contarlos dos veces no es lo que arranca.
            let modsHuella = mods.filter {
                $0.juegoID == juegoID && $0.activado
                    && idsHuella.insert(
                        // Resumida (r91): id de megas
                        // plegado y retenido por huella.
                        ModKits.claveAPFSResumida($0.id))
                        .inserted
            }.prefix(256)
            // Romfs (r) y SD (s), cada zona con sus rutas
            // ganadas: el primero en el orden gana cada
            // ruta en su overlay, como al emitirlos.
            var ganadasPorZona: [String: Set<String>] = [:]
            bucleMods: for mod in modsHuella
                // Los mismos ids que escenificar acepta:
                // con «:» o más de 200 bytes el mod no se
                // escenifica ni se marca no-aplicado, y su
                // staging viejo entraba en la huella.
                where PartidasJuegoView.componenteSeguro(mod.id)
                    && mod.id.utf8.count <= 200
                    && !mod.id.contains(":") {
              // No aplicado en la última sincronización
              // (la puerta lo rechazó, su marcador no
              // resuelve…): su staging anterior sigue en
              // disco pero no va en el overlay emitido, y
              // contarlo hacía la huella de un juego que
              // no es el que arranca.
              let dirMod = base
                  .appendingPathComponent("root/mods-stage",
                                          isDirectory: true)
                  .appendingPathComponent(juegoID,
                                          isDirectory: true)
                  .appendingPathComponent(mod.id,
                                          isDirectory: true)
              if !PartidasJuegoView.esEnlace(dirMod),
                 FileManager.default.fileExists(
                     atPath: dirMod.appendingPathComponent(
                         ModsYTrucosAplicados
                             .marcaNoAplicado).path) {
                  continue
              }
              for (carpetaZona, tipo) in [("romfs", "r"),
                                          ("sdcard", "s")]
              where tipo == "r" ? manualRomfs == nil
                                : manualSD == nil {
                let dirZona = base
                    .appendingPathComponent("root/mods-stage",
                                            isDirectory: true)
                    .appendingPathComponent(juegoID, isDirectory: true)
                    .appendingPathComponent(mod.id, isDirectory: true)
                    .appendingPathComponent(carpetaZona,
                                            isDirectory: true)
                // Escenificado como enlace, él o un ancestro
                // (root/, mods-stage/, el juego, el mod):
                // hashear lo apuntado enumeraba y leía un
                // árbol ajeno entero en cada render/arranque
                // armado.
                var ancestro = dirZona
                var hayEnlace = false
                for _ in 0..<5 {
                    if PartidasJuegoView.esEnlace(ancestro) {
                        hayEnlace = true
                        break
                    }
                    ancestro = ancestro.deletingLastPathComponent()
                }
                if hayEnlace { continue }
                var lecturaIncompleta = false
                let enumerador = FileManager.default.enumerator(
                    at: dirZona,
                    includingPropertiesForKeys: [
                        .isRegularFileKey, .isSymbolicLinkKey,
                        .isDirectoryKey],
                    errorHandler: { _, _ in
                        lecturaIncompleta = true
                        return false
                    })
                while let hijo = enumerador?.nextObject() as? URL {
                    // Presupuesto total entre mods: el staging
                    // de cada uno tiene tope, pero la suma de
                    // muchos (o carpetas vacías sin fin) se
                    // enumeraba y se guardaba en líneas en
                    // cada render tras caducar la caché. Pasado
                    // el tope entra una marca determinista:
                    // la huella ya no finge ser la completa.
                    visitadosHuella += 1
                    if visitadosHuella > 200_000
                        || bytesLineas > 16 << 20 {
                        lineas.append(
                            "\(tipo)\t\u{1}demasiados\tunreadable")
                        break bucleMods
                    }
                    let valoresHijo = try? hijo.resourceValues(
                        forKeys: [.isRegularFileKey,
                                  .isSymbolicLinkKey,
                                  .isDirectoryKey])
                    if valoresHijo?.isDirectory == true,
                       valoresHijo?.isSymbolicLink != true {
                        continue
                    }
                    let relativo = String(hijo.path.dropFirst(
                        dirZona.path.count + 1))
                    // Un enlace o especial DENTRO del romfs
                    // escenificado se saltaba en la huella
                    // pero el motor lo sigue al montar el
                    // overlay: contenido fuera de la huella
                    // (o un FIFO que cuelga el juego). Vale
                    // «unreadable», como un archivo ilegible.
                    guard valoresHijo?.isRegularFile == true,
                          valoresHijo?.isSymbolicLink != true
                    else {
                        if ganadasPorZona[tipo, default: []].insert(
                            ModKits.claveAPFS(relativo))
                            .inserted {
                            bytesLineas += relativo.utf8.count + 80
                            lineas.append(
                                "\(tipo)\t\(relativo)\tunreadable")
                        }
                        continue
                    }
                    // La ruta ganada se compara como la monta
                    // el sistema de archivos: sin mayúsculas
                    // ni forma Unicode distinta.
                    guard ganadasPorZona[tipo, default: []].insert(
                        ModKits.claveAPFS(relativo)).inserted
                    else { continue }
                    bytesLineas += relativo.utf8.count + 80
                    lineas.append(
                        "\(tipo)\t\(relativo)\t\(sha256Archivo(hijo))")
                }
                // Una subcarpeta ilegible no es un overlay
                // más pequeño: sin marca, la huella salía
                // de una parte y dos dispositivos con
                // contenido distinto se veían compatibles.
                if lecturaIncompleta,
                   FileManager.default.fileExists(
                       atPath: dirZona.path) {
                    lineas.append(
                        "\(tipo)\t\u{1}ilegible\tunreadable")
                }
              }
            }
        }
        volcarCacheHash()
        let valor = huellaMods(lineas: lineas)
        cerrojoHuella.lock()
        cacheHuella = (clave, valor, Date())
        cerrojoHuella.unlock()
        return valor
    }

    // Caché de hashes como ModsFingerprint.Hashes del
    // original (ruta, tamaño, fecha): la huella se pide en
    // cada fila de sala y en cada arranque, y rehashear un
    // romfs de gigas en LiveContainer es tiempo y memoria.
    private static let cerrojoHash = NSLock()
    private static var cacheHash: [String: String]?
    private static var cacheHashSucia = false

    private static func sha256Archivo(_ url: URL) -> String {
        let valores = try? url.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
            .creationDateKey])
        // Creación en la clave (r83): la caché persiste
        // entre arranques y un archivo sustituido
        // conservando tamaño/mtime heredaba el hash del
        // anterior (huella Local falsa). Las líneas
        // viejas de 4 campos ya no casan y se rehashea.
        let claveCache = "\(url.path)\t\(valores?.fileSize ?? -1)\t"
            + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)\t"
            + "\((valores?.creationDate?.timeIntervalSince1970) ?? 0)"
        let cacheable = !url.path.contains("\t")
            && !url.path.contains("\n")
        if cacheable {
            cerrojoHash.lock()
            if cacheHash == nil {
                cacheHash = [:]
                // base como enlace: la caché salía de la
                // carpeta apuntada y una huella envenenada
                // ahí hacía compatibles mods distintos. Y
                // el archivo mismo como enlace igual: se
                // miraba la carpeta, no la caché.
                if let base = RutasJuego.base,
                   !PartidasJuegoView.esEnlace(base),
                   !PartidasJuegoView.esEnlace(
                       base.appendingPathComponent(
                           "local-hash-cache.tsv")),
                   let datosCache = base.appendingPathComponent(
                           "local-hash-cache.tsv")
                       .datosSiNoPasaDe(8 << 20),
                   let texto = String(data: datosCache,
                                      encoding: .utf8) {
                    // maxSplits (r66): sin él se
                    // materializaban todas las líneas de
                    // los 8 MiB antes del prefix, y todos
                    // los campos de una línea de tabs; las
                    // 20.000 primeras quedan exactas y un
                    // campo de más deja el hash con tab,
                    // que no pasa el filtro hex de abajo.
                    for linea in texto.split(separator: "\n",
                                             maxSplits: 20_000)
                        .prefix(20_000) {
                        let partes = linea.split(separator: "\t",
                                                 maxSplits: 5)
                            .map(String.init)
                        // Clave acotada (r131, 06-5): una línea
                        // artesanal del archivo de 8 MiB retenía
                        // una clave de megas en la caché todo el
                        // proceso (y se reescribía al volcar); una
                        // ruta real con tamaño/fechas no pasa de
                        // unos KiB, y sin casar se rehashea.
                        if partes.count == 5, partes[4].utf8.count == 64,
                           partes[4].allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                            let clave = partes[..<4].joined(
                                separator: "\t")
                            if clave.utf8.count <= 4096 {
                                cacheHash?[clave] = partes[4]
                            }
                        }
                    }
                }
            }
            let guardado = cacheHash?[claveCache]
            cerrojoHash.unlock()
            if let guardado { return guardado }
        }
        guard let lector = ModKits.lectorRegular(url)
        else { return "unreadable" }
        defer { try? lector.close() }
        var hash = SHA256()
        do {
            while let trozo = try lector.read(upToCount: 1 << 16),
                  !trozo.isEmpty {
                hash.update(data: trozo)
            }
        } catch {
            return "unreadable"
        }
        let resultado = ModKits.hexMinusculas(
            hash.finalize())
        if cacheable {
            cerrojoHash.lock()
            // Tope de entradas y escritura por lotes (la
            // vuelca huellaActual al terminar): antes cada
            // archivo nuevo reescribía la caché entera, así
            // que un romfs de miles de archivos escribía el
            // archivo miles de veces en el hilo principal.
            if (cacheHash?.count ?? 0) >= 20_000 {
                cacheHash = [:]
            }
            cacheHash?[claveCache] = resultado
            cacheHashSucia = true
            cerrojoHash.unlock()
        }
        return resultado
    }

    private static func volcarCacheHash() {
        cerrojoHash.lock()
        defer { cerrojoHash.unlock() }
        guard let base = RutasJuego.base,
              !PartidasJuegoView.esEnlace(base) else { return }
        let archivo = base.appendingPathComponent(
            "local-hash-cache.tsv")
        // Caché pura (ruta/tamaño/fecha → hash, y la ruta
        // ni siquiera sobrevive a una restauración, que
        // cambia el contenedor): fuera de la copia. La
        // escritura atómica estrena archivo, así que la
        // marca se repite tras volcar; y la que ya
        // hubiera de antes se marca aunque no haya nada
        // nuevo que volcar.
        guard cacheHashSucia else {
            // Como enlace, excluirDeCopia marcaba el
            // archivo apuntado fuera de la copia.
            if !PartidasJuegoView.esEnlace(archivo) {
                RutasJuego.excluirDeCopia(archivo)
            }
            return
        }
        // r259 (05-5): la sucia se apagaba antes de escribir
        // y la escritura iba con try?: un fallo (disco
        // lleno) daba la caché por volcada y no se
        // reintentaba hasta que entrara un hash nuevo,
        // aunque volcarCacheHash se llama en cada huella.
        // Solo se apaga si la escritura entró (abajo).
        // r251 (05-5): el tope era de entradas
        // (20.000), no de bytes: con rutas largas el
        // volcado pasaba de los 8 MiB que la carga
        // acepta (datosSiNoPasaDe) y la caché entera
        // se descartaba al reabrir, tras ocupar ese
        // total en disco. Se vuelca hasta ese mismo
        // tope agregado; lo que no entra se rehashea.
        var texto = ""
        var bytesTexto = 0
        for linea in (cacheHash ?? [:])
            .map({ "\($0.key)\t\($0.value)" }).sorted() {
            let bytesLinea = linea.utf8.count + 1
            guard bytesTexto + bytesLinea <= 8 << 20
            else { break }
            texto += linea
            texto += "\n"
            bytesTexto += bytesLinea
        }
        if texto.isEmpty { texto = "\n" }
        try? FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
        if (try? texto.write(
                to: archivo, atomically: true,
                encoding: .utf8)) != nil {
            cacheHashSucia = false // r259 (05-5)
        }
        RutasJuego.excluirDeCopia(archivo)
    }

    /// Build principal del pack (pack.tsv), para la clave de
    /// trucos de la huella; nil sin construir.
    private static let cerrojoBuildPack = NSLock()
    private static var cacheBuildPack:
        [String: (sello: String, build: String?)] = [:]

    static func buildDelPack(juegoID: String) -> String? {
        guard let pack = RutasJuego.pack(titleID: juegoID),
              // Gemelo de ofreceLocal/archivoEnPack (r80):
              // pack, ancestro, pack.tsv o cheats/ como
              // enlace servía el build de otra carpeta
              // para huella/sala de un pack que no arranca.
              RutasJuego.packSinEnlaces(pack),
              !PartidasJuegoView.esEnlace(
                  pack.appendingPathComponent("pack.tsv")),
              !PartidasJuegoView.esEnlace(
                  pack.appendingPathComponent("cheats"))
        else { return nil }
        let url = pack.appendingPathComponent("pack.tsv")
        // Cacheado por fecha y tamaño: pack.tsv (hasta
        // 1 MiB) se leía y partía entero en cada render
        // de Local y en cada arranque armado.
        let valores = try? url.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
            .creationDateKey])
        // Y el sello de pack/cheats/: sin main= el build
        // sale de ahí (abajo) y crear ese archivo no
        // tocaba pack.tsv, así que la caché seguía sin
        // build con los trucos ya corriendo.
        let carpetaCheats = pack
            .appendingPathComponent("cheats")
        let valoresCheats = try? carpetaCheats.resourceValues(
            forKeys: [.contentModificationDateKey,
                      .creationDateKey])
        let selloCheats = "\(valoresCheats?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            + "\u{1}\((valoresCheats?.creationDate?.timeIntervalSince1970) ?? 0)"
        // Creación en el sello (r83, como buildsPack):
        // pack restaurado con tamaño/mtime servía el
        // build anterior a la huella/sala.
        let sello = "\(valores?.fileSize ?? -1)\u{1}"
            + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            + "\u{1}\((valores?.creationDate?.timeIntervalSince1970) ?? 0)"
            + "\u{1}\(selloCheats)"
        cerrojoBuildPack.lock()
        if let guardado = cacheBuildPack[url.path],
           guardado.sello == sello {
            cerrojoBuildPack.unlock()
            return guardado.build
        }
        cerrojoBuildPack.unlock()
        var encontrado: String?
        if let datos = url.datosSiNoPasaDe(1 << 20),
           let textoCrudo = String(data: datos, encoding: .utf8) {
            // BOM: la primera fila main= se perdía y la
            // sala salía sin build.
            let texto = textoCrudo.hasPrefix("\u{FEFF}")
                ? String(textoCrudo.dropFirst()) : textoCrudo
            // CRLF: el pack.tsv entero era una fila y
            // la sala salía sin build.
            // Trozos sin copiar (r95): pack.tsv
            // se copiaba línea a línea tras cada
            // toque de fecha, en render.
            for linea in ModKits.trozosFisicos(texto) {
                // RoomCompat.mainBuild tal cual: prefijo
                // exacto y el resto tras el primer «=»
                // entero (una columna extra tras tab, o un
                // tab vacío antes de main=, lo invalida y
                // manda esa fila; aquí se aceptaba el id
                // de la segunda columna). trim() de Java.
                if linea.hasPrefix("build\tmain=")
                    || linea.hasPrefix("mod_build\tmain=") {
                    let id = linea.firstIndex(of: "=").map {
                        ModKits.recortarJavaTrozo(
                            linea[linea.index(after: $0)...])
                    } ?? ""
                    // Bytes (r91): contar grafemas
                    // recorría un id de pack.tsv de
                    // hasta 1 MiB en cada render tras
                    // tocar su fecha; el válido es
                    // hex ASCII.
                    if (16...64).contains(id.utf8.count),
                       id.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                        encontrado = String(id.prefix(16))
                            .uppercased()
                    }
                    // La primera fila main= manda, también
                    // si es inválida (RoomCompat.mainBuild
                    // devuelve null): seguir buscando daba
                    // un build que el otro lado no ve.
                    break
                }
            }
        }
        if encontrado == nil {
            // Sin main= válido la fusión de trucos corre
            // con el build de pack/cheats/<build>.txt
            // (buildsPack en PartidasMods): sin caer aquí,
            // la sala se anunciaba sin build y la huella
            // no contaba trucos que sí corrían, así que
            // dos lados con trucos distintos se veían
            // compatibles. El primero por nombre, como
            // allí; un main= válido sigue mandando.
            // Enumerador acotado como buildsPack, no
            // contentsOfDirectory: traía la carpeta entera
            // sin tope (una pack/cheats/ patológica de
            // millones de notas asignaba todos los URL en
            // cada render tras tocar su fecha), y cortar
            // a 4.096 antes de ordenar dejaba fuera el
            // <build>.txt tras 4.096 notas mientras la
            // fusión sí lo veía (r44). Mismo tope de
            // examinados que la fusión, para elegir el
            // mismo build (r64).
            var candidatos: [String] = []
            var examinados = 0
            let enumeradorCheats = FileManager.default
                .enumerator(
                    at: carpetaCheats,
                    includingPropertiesForKeys: [.isRegularFileKey])
            while examinados < 100_000,
                  let archivo = enumeradorCheats?.nextObject()
                      as? URL {
                examinados += 1
                enumeradorCheats?.skipDescendants()
                guard archivo.pathExtension.lowercased() == "txt",
                      !PartidasJuegoView.esEnlace(archivo),
                      (try? archivo.resourceValues(
                          forKeys: [.isRegularFileKey]))?
                          .isRegularFile == true
                else { continue }
                let stem = archivo.deletingPathExtension()
                    .lastPathComponent
                if (stem.count == 16 || stem.count == 32),
                   stem.allSatisfy({
                       $0.isASCII && $0.isHexDigit }) {
                    candidatos.append(stem)
                }
            }
            // El primero por nombre sin ordenar los
            // hasta 100.000 candidatos (r88): solo se
            // usa el mínimo y ordenarlos todos era
            // O(n log n) en la ruta de sala/huella.
            if let stem = candidatos.min() {
                encontrado = String(stem.prefix(16)).uppercased()
            }
        }
        cerrojoBuildPack.lock()
        if cacheBuildPack.count > 64 { cacheBuildPack.removeAll() }
        cacheBuildPack[url.path] = (sello, encontrado)
        cerrojoBuildPack.unlock()
        return encontrado
    }

    // MARK: Unión armada (caduca a los 2 minutos, por título)

    /// Una unión armada solo vale para el título en el que se
    /// armó y durante 2 minutos: pasado eso, o al arrancar otro
    /// juego, el arranque es normal y la unión guardada se
    /// limpia (antes el endpoint persistía para siempre y cada
    /// arranque entraba como estación de una sala vieja). Se
    /// guarda fuera de AjustesLocal para no tocar el modelo:
    /// title ID -> «endpoint|caduca (epoch)». La clave se
    /// pliega solo en ASCII (mayusculasASCII, r54): con
    /// uppercased() un juegoID con ligadura («0100…\u{FB00}»)
    /// fabricaba la clave «…FF» de otro juego y su unión/
    /// anfitrión armado se consumía al arrancar aquel, y al
    /// revés limpiar este borraba el armado del otro. El
    /// original compara con equalsIgnoreCase al consumir
    /// (ArmedStart.take), que no expande ligaduras.
    static let caducidadUnion: TimeInterval = 120
    private static let claveUnionArmada = "peanuts.local.unionArmada.v1"

    /// Diccionario de armados acotado (r85): una
    /// preferencia restaurada/tocada con cientos de
    /// miles de entradas se materializaba entera en
    /// cada lectura (también al dibujar) y cada
    /// armar/limpiar la reescribía entera en el plist.
    /// Lo que esta app escribe es title ID -> valor
    /// corto y caduca a los 2 minutos: clave/valor
    /// largos o más de 512 entradas no son armados
    /// suyos y no vuelven a guardarse.
    // Caché de 1 s (r92): la pantalla Local y el
    // arranque consultan armados varias veces por
    // render y cada lectura materializaba la
    // preferencia entera —cientos de miles de
    // entradas en una restaurada— y recorría el
    // montículo de selección. Lo que esta app
    // escribe pasa por guardarArmado y actualiza la
    // caché al momento; un cambio de fuera se ve
    // como mucho 1 s tarde, y la caducidad se sigue
    // juzgando con la hora de cada consulta.
    private static let cerrojoArmado = NSLock()
    private static var cacheArmado:
        [String: (cuando: Date, valor: [String: String])] = [:]

    private static func guardarArmado(
        _ valor: [String: String]?, clave: String) {
        if let valor {
            UserDefaults.standard.set(valor, forKey: clave)
        } else {
            UserDefaults.standard.removeObject(forKey: clave)
        }
        cerrojoArmado.lock()
        cacheArmado[clave] = (Date(), valor ?? [:])
        cerrojoArmado.unlock()
    }

    private static func diccionarioArmado(
        _ clave: String) -> [String: String] {
        cerrojoArmado.lock()
        if let guardado = cacheArmado[clave] {
            // Edad con suelo, como ipLocal (r96).
            let edad = Date()
                .timeIntervalSince(guardado.cuando)
            if edad >= 0, edad < 1 {
                cerrojoArmado.unlock()
                return guardado.valor
            }
        }
        cerrojoArmado.unlock()
        guard let crudo = UserDefaults.standard
                .dictionary(forKey: clave)
                as? [String: String] else {
            cerrojoArmado.lock()
            cacheArmado[clave] = (Date(), [:])
            cerrojoArmado.unlock()
            return [:]
        }
        // Los 512 que más tarde caducan (r86): el
        // corte por orden de enumeración del
        // diccionario dejaba fuera al azar el
        // armado vigente de este juego si una
        // preferencia restaurada traía más de 512,
        // y armar/limpiar reescribía ese subconjunto
        // perdiendo el resto en silencio. La
        // caducidad va en el valor («endpoint|epoch»
        // o «epoch» a secas); sin ella, al final.
        func caduca(_ valor: String) -> Double {
            // Sin split ni copia (r94): con una
            // preferencia restaurada de cientos de
            // miles de entradas se partía cada valor
            // al expirar la caché de 1 s. Misma
            // semántica que split("|") omitiendo
            // vacíos: solo con exactamente dos
            // trozos no vacíos manda el segundo
            // («a||123» -> 123; «|123», «a|» y
            // «a|b|c» parsean el entero y dan -1).
            var trozos = 0
            var segundo: Substring?
            var inicio = valor.startIndex
            var i = valor.startIndex
            while i < valor.endIndex {
                if valor[i] == "|" {
                    if inicio < i {
                        trozos += 1
                        if trozos == 2 {
                            segundo = valor[inicio..<i]
                        }
                    }
                    inicio = valor.index(after: i)
                }
                i = valor.index(after: i)
            }
            if inicio < valor.endIndex {
                trozos += 1
                if trozos == 2 {
                    segundo = valor[inicio...]
                }
            }
            let numero = (trozos == 2
                ? segundo.flatMap { Double($0) }
                : Double(valor)) ?? -1
            return numero.isFinite ? numero : -1
        }
        // Selección acotada, sin ordenar la preferencia
        // entera (r87): r86 ordenaba todos los válidos
        // —cientos de miles en una restaurada— en cada
        // lectura, también al dibujar, para quedarse
        // con 512. Montículo de 512 con el peor en la
        // raíz (el que antes caduca; a igualdad, el
        // título mayor, que es el que el corte de r86
        // dejaba fuera): cada entrada cuesta como
        // mucho log 512 y la memoria no crece con la
        // preferencia. La caducidad se calcula una
        // vez por entrada, al mirarla.
        typealias Entrada = (titulo: String, valor: String,
                             caduca: Double)
        func esPeor(_ a: Entrada, _ b: Entrada) -> Bool {
            a.caduca != b.caduca ? a.caduca < b.caduca
                : a.titulo > b.titulo
        }
        var monton: [Entrada] = []
        func subir(_ i0: Int) {
            var i = i0
            while i > 0 {
                let padre = (i - 1) / 2
                guard esPeor(monton[i], monton[padre])
                else { break }
                monton.swapAt(i, padre)
                i = padre
            }
        }
        func bajar() {
            var i = 0
            while true {
                var peor = i
                let izq = 2 * i + 1, der = izq + 1
                if izq < monton.count,
                   esPeor(monton[izq], monton[peor]) {
                    peor = izq
                }
                if der < monton.count,
                   esPeor(monton[der], monton[peor]) {
                    peor = der
                }
                guard peor != i else { break }
                monton.swapAt(i, peor)
                i = peor
            }
        }
        for (titulo, valor) in crudo
        where titulo.utf8.count <= 128
            && valor.utf8.count <= 128 {
            let entrada: Entrada = (titulo, valor,
                                    caduca(valor))
            if monton.count < 512 {
                monton.append(entrada)
                subir(monton.count - 1)
            } else if let raiz = monton.first,
                      esPeor(raiz, entrada) {
                monton[0] = entrada
                bajar()
            }
        }
        var salida: [String: String] = [:]
        for entrada in monton {
            salida[entrada.titulo] = entrada.valor
        }
        cerrojoArmado.lock()
        cacheArmado[clave] = (Date(), salida)
        cerrojoArmado.unlock()
        return salida
    }

    /// Clave de armado de un título (r91): el
    /// diccionario guardado solo conserva claves de
    /// ≤128 bytes, pero cada consulta/armado/limpieza
    /// copiaba a mayúsculas un titleID guardado de
    /// megas —y hayAnfitrionArmado, una vez por
    /// entrada del diccionario—. Más de 128 bytes
    /// nunca está armado ni se puede armar.
    private static func claveArmada(
        _ titleID: String) -> String? {
        titleID.utf8.count <= 128
            ? mayusculasASCII(titleID) : nil
    }

    private static func leerUnionesArmadas() -> [String: String] {
        diccionarioArmado(claveUnionArmada)
    }

    static func armarUnion(titleID: String, endpoint: Endpoint,
                           ahora: Date = Date()) {
        // Caducadas fuera al armar: solo se limpiaba la
        // del título consultado y el diccionario crecía
        // con cada juego al que se unió una vez.
        var armadas = leerUnionesArmadas().filter { _, valor in
            let partes = valor.split(separator: "|")
            guard partes.count == 2,
                  let caduca = Double(partes[1]),
                  caduca.isFinite else { return false }
            return ahora.timeIntervalSince1970 < caduca
                && caduca <= ahora.timeIntervalSince1970
                    + caducidadUnion + 5
        }
        if let clave = claveArmada(titleID) {
            armadas[clave] = endpoint.texto + "|"
                + String(ahora.addingTimeInterval(
                    caducidadUnion).timeIntervalSince1970)
        }
        guardarArmado(armadas, clave: claveUnionArmada)
    }

    /// La unión armada vigente para este título, o nil si no hay,
    /// es de otro título o caducó (y entonces se limpia).
    static func unionArmada(titleID: String,
                            ahora: Date = Date()) -> Endpoint? {
        var armadas = leerUnionesArmadas()
        guard let clave = claveArmada(titleID),
              let guardada = armadas[clave] else {
            return nil
        }
        let partes = guardada.split(separator: "|")
        // Caducidad finita y como mucho a 2 minutos: un
        // valor guardado «inf» o muy futuro no arma una
        // unión eterna.
        guard partes.count == 2, let caduca = Double(partes[1]),
              caduca.isFinite,
              ahora.timeIntervalSince1970 < caduca,
              caduca <= ahora.timeIntervalSince1970
                  + caducidadUnion + 5,
              let endpoint = endpointDeDireccion(
                  String(partes[0])),
              esLAN(endpoint.ip) else {
            armadas[clave] = nil
            guardarArmado(armadas, clave: claveUnionArmada)
            return nil
        }
        return endpoint
    }

    /// ¿Sigue vigente la unión armada de este título y
    /// endpoint? Solo lee (para decidir pestañas al dibujar,
    /// sin limpiar nada en mitad de un render).
    static func hayUnionArmada(titleID: String,
                               endpointTexto: String,
                               ahora: Date = Date()) -> Bool {
        guard let clave = claveArmada(titleID),
              let guardada = leerUnionesArmadas()[clave]
        else { return false }
        let partes = guardada.split(separator: "|")
        guard partes.count == 2, partes[0] == endpointTexto[...],
              let caduca = Double(partes[1]), caduca.isFinite
        else { return false }
        return ahora.timeIntervalSince1970 < caduca
            && caduca <= ahora.timeIntervalSince1970
                + caducidadUnion + 5
    }

    /// ¿Queda una unión armada vigente con este endpoint,
    /// sea del título que sea? Solo lee: abrir Local o
    /// arrancar otro juego no destruye la unión armada
    /// de este (el estado global endpoint/rol es uno solo
    /// y limpiarlo dejaba la unión del otro título sin
    /// casar al arrancar, arranque normal en silencio).
    static func hayUnionArmada(endpointTexto: String,
                               ahora: Date = Date()) -> Bool {
        leerUnionesArmadas().values.contains { guardada in
            // Sin copiar los trozos por valor
            // guardado (r94): hasta 512 entradas
            // por consulta al dibujar.
            let partes = guardada.split(separator: "|")
            guard partes.count == 2,
                  partes[0] == endpointTexto[...],
                  let caduca = Double(partes[1]),
                  caduca.isFinite,
                  let endpoint = endpointDeDireccion(
                      String(partes[0])),
                  esLAN(endpoint.ip) else { return false }
            return ahora.timeIntervalSince1970 < caduca
                && caduca <= ahora.timeIntervalSince1970
                    + caducidadUnion + 5
        }
    }

    static func limpiarUnionArmada(titleID: String? = nil) {
        guard let titleID else {
            guardarArmado(nil, clave: claveUnionArmada)
            return
        }
        var armadas = leerUnionesArmadas()
        if let clave = claveArmada(titleID) {
            armadas[clave] = nil
        }
        guardarArmado(armadas, clave: claveUnionArmada)
    }

    // Anfitrión armado, como ArmedStart.host del original:
    // por título, caduca a los 2 minutos y se consume al
    // arrancar. Antes bastaba salaPreparada (global, sin
    // título ni caducidad ni consumo): crear una sala una
    // vez armaba DM_COOP=auto en cada arranque posterior
    // de cualquier juego, para siempre.
    private static let claveAnfitrionArmado =
        "peanuts.local.anfitrionArmado.v1"

    static func armarAnfitrion(titleID: String,
                               ahora: Date = Date()) {
        var armados = diccionarioArmado(claveAnfitrionArmado)
            .filter { _, valor in
                guard let caduca = Double(valor),
                      caduca.isFinite else { return false }
                return ahora.timeIntervalSince1970 < caduca
                    && caduca <= ahora.timeIntervalSince1970
                        + caducidadUnion + 5
            }
        if let clave = claveArmada(titleID) {
            armados[clave] = String(
                ahora.addingTimeInterval(caducidadUnion)
                    .timeIntervalSince1970)
        }
        guardarArmado(armados, clave: claveAnfitrionArmado)
    }

    static func limpiarAnfitrionArmado(titleID: String? = nil) {
        guard let titleID else {
            guardarArmado(nil, clave: claveAnfitrionArmado)
            return
        }
        var armados = diccionarioArmado(claveAnfitrionArmado)
        if let clave = claveArmada(titleID) {
            armados[clave] = nil
        }
        guardarArmado(armados, clave: claveAnfitrionArmado)
    }

    static func anfitrionArmado(titleID: String,
                                ahora: Date = Date()) -> Bool {
        var armados = diccionarioArmado(claveAnfitrionArmado)
        let clave = claveArmada(titleID)
        guard let clave, let guardado = armados[clave],
              let caduca = Double(guardado), caduca.isFinite,
              ahora.timeIntervalSince1970 < caduca,
              caduca <= ahora.timeIntervalSince1970
                  + caducidadUnion + 5 else {
            if let clave, armados[clave] != nil {
                armados[clave] = nil
                guardarArmado(armados,
                              clave: claveAnfitrionArmado)
            }
            return false
        }
        return true
    }

    /// ¿Queda algún anfitrión armado vigente, de este o de
    /// otro juego? Solo lee: la pantalla Local lo usa para
    /// no dar por muerta la sala de otro juego ni resucitar
    /// una cuyo armado ya caducó.
    static func hayAnfitrionArmado(
        excluyendo titleID: String? = nil,
        ahora: Date = Date()) -> Bool {
        let armados = diccionarioArmado(claveAnfitrionArmado)
        // Una vez (r91), no por entrada.
        let excluido = titleID.flatMap(claveArmada)
        return armados.contains { titulo, guardado in
            if let excluido, titulo == excluido {
                return false
            }
            guard let caduca = Double(guardado),
                  caduca.isFinite else { return false }
            return ahora.timeIntervalSince1970 < caduca
                && caduca <= ahora.timeIntervalSince1970
                    + caducidadUnion + 5
        }
    }

    /// Arranque normal: sin unión armada vigente no queda
    /// endpoint ni rol de estación guardados para el siguiente.
    /// Con un armado ajeno vigente no se toca nada: el
    /// estado global (salaPreparada/rol/endpoint) es suyo,
    /// y limpiarlo al arrancar otro juego —también en un
    /// arranque ready, cuyo `consumirArmado` posterior
    /// pasa por aquí— destruía su sala preparada y su
    /// anuncio sin consumir su armado. Quien consume lo
    /// propio lo limpia antes de llamar, así que un
    /// vigente aquí siempre es de otro título (o del
    /// mismo endpoint armado para otro).
    private static func limpiarArranqueNormal() {
        MainActor.assumeIsolated {
            guard let tienda = Tienda.compartida else { return }
            let endpoint = tienda.superficie.local.endpointUnion
            if hayAnfitrionArmado()
                || (!endpoint.isEmpty
                    && hayUnionArmada(endpointTexto: endpoint)) {
                return
            }
            if !tienda.superficie.local.endpointUnion.isEmpty
                || tienda.superficie.local.rol == "unirse"
                || tienda.superficie.local.salaPreparada {
                tienda.superficie.local.endpointUnion = ""
                tienda.superficie.local.rol = "anfitrion"
                tienda.superficie.local.salaPreparada = false
            }
        }
    }

    // MARK: Juego ofrecido (LdnGames)

    /// `local_play` recortado como el `trim()` de Java
    /// (`LdnGames.value`): ausente llega como "" y un NBSP
    /// pegado no se quita, al contrario que `.whitespaces`.
    private static func valorLocal(_ localPlay: String) -> String {
        ModKits.recortarJava(localPlay)
    }

    /// `LdnGames.tested`: «tested» exacto o primero;
    /// «testedX» no es probado.
    static func localProbado(localPlay: String) -> Bool {
        probadoDe(valorLocal(localPlay))
    }

    private static func probadoDe(_ v: String) -> Bool {
        v == "tested" || v.hasPrefix("tested ")
    }

    /// Probado y palabras en una pasada (r93): la
    /// pantalla Local pedía los dos por render y
    /// cada uno recortaba el campo y palabrasLocal
    /// volvía a juzgar «tested» recortando otra vez.
    static func estadoLocal(localPlay: String)
        -> (probado: Bool, palabras: [String]?) {
        let v = valorLocal(localPlay)
        return (probadoDe(v), palabrasDe(v))
    }

    /// `LdnGames.play`: {nombre corto, modo, dónde sale el
    /// nombre} tras quitar «tested», partidos por «|» con
    /// los campos vacíos conservados («a||c» vale) y cada
    /// campo recortado como Java; nil si «0», vacío o no
    /// son exactamente 3 campos (palabras generales).
    static func palabrasLocal(localPlay: String) -> [String]? {
        palabrasDe(valorLocal(localPlay))
    }

    private static func palabrasDe(_ valor: String)
        -> [String]? {
        var v = valor
        if v == "0" { return nil }
        if probadoDe(v) {
            v = ModKits.recortarJava(
                String(v.dropFirst("tested".count)))
        }
        if v.isEmpty { return nil }
        let palabras = v.split(separator: "|",
                               omittingEmptySubsequences: false)
            .map { ModKits.recortarJava(String($0)) }
        return palabras.count == 3 ? palabras : nil
    }

    /// `LdnGames.offered`: el main del pack importa
    /// `nn::ldn` y `local_play` no es «0». Sin fila ("")
    /// también se ofrece si importa: antes la puerta iOS
    /// exigía fila y un juego sin fila con juego local
    /// quedaba fuera (falso negativo r78). Sin pack o
    /// imagen ilegible, false cerrado como
    /// `LocalStart.offered`. Lee el main de raíz del pack
    /// (la variante iOS vive en subcarpeta con el suyo;
    /// leer el base solo desvía si una variante quitara
    /// `nn::ldn`, no alcanzable hoy, r78-22).
    static func ofreceLocal(juegoID: String,
                            localPlay: String) -> Bool {
        if valorLocal(localPlay) == "0" { return false }
        // Archivo regular sin enlace en el pack ni en sus
        // ancestros visibles: un enlace ahí servía el main
        // de otra carpeta como si fuera el construido.
        guard let main = RutasJuego.archivoEnPack(
            titleID: juegoID, nombre: "main.patched.bin")
        else { return false }
        // Veredicto cacheado por sello tamaño+fecha, como
        // buildDelPack: la puerta se consulta al dibujar y
        // en cada arranque, y releer las tablas dinámicas
        // en cada render era el coste que el original
        // evita leyéndolas fuera del hilo principal.
        // Sustituir el main conservando tamaño y fecha
        // servía lo cacheado (clase aceptada r78-27);
        // con la creación en el sello (r83) una
        // restauración/reconstrucción ya no acierta.
        let valores = try? main.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
            .creationDateKey])
        let sello = "\(valores?.fileSize ?? -1)\u{1}"
            + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            + "\u{1}\((valores?.creationDate?.timeIntervalSince1970) ?? 0)"
        cerrojoOfreceLocal.lock()
        if let guardado = cacheOfreceLocal[main.path],
           guardado.sello == sello {
            cerrojoOfreceLocal.unlock()
            return guardado.ofrece
        }
        cerrojoOfreceLocal.unlock()
        let ofrece = importaLdn(main)
        cerrojoOfreceLocal.lock()
        if cacheOfreceLocal.count > 64 {
            cacheOfreceLocal.removeAll()
        }
        cacheOfreceLocal[main.path] = (sello, ofrece)
        cerrojoOfreceLocal.unlock()
        return ofrece
    }

    private static let cerrojoOfreceLocal = NSLock()
    private static var cacheOfreceLocal:
        [String: (sello: String, ofrece: Bool)] = [:]

    /// Presión de memoria (r287 (09-1)): las
    /// cachés de Local (hashes hasta 20.000
    /// entradas, variante/build/ofrece por pack
    /// e IP/huella de TTL) son puras y el aviso de
    /// iOS no las soltaba, al contrario que las
    /// de Ajustes/Biblioteca/kits/mods/amiibo
    /// (r243/r249). La de hashes sucia se da
    /// por no volcada sin escribir bajo presión:
    /// se recarga del TSV y lo no volcado se
    /// rehashea; sin apagar la marca, el próximo
    /// volcado escribiría la caché vacía encima.
    /// La de armado no se suelta: releerla aplica
    /// el tope de 512 y no es pura del todo.
    static func soltarCachesPresion() {
        cerrojoIpLocal.lock()
        cacheIpLocal = nil
        cerrojoIpLocal.unlock()
        cerrojoHuella.lock()
        cacheHuella = nil
        cerrojoHuella.unlock()
        cerrojoVarianteEnv.lock()
        cacheVarianteEnv.removeAll()
        cerrojoVarianteEnv.unlock()
        cerrojoHash.lock()
        cacheHash = nil
        cacheHashSucia = false
        cerrojoHash.unlock()
        cerrojoBuildPack.lock()
        cacheBuildPack.removeAll()
        cerrojoBuildPack.unlock()
        cerrojoOfreceLocal.lock()
        cacheOfreceLocal.removeAll()
        cerrojoOfreceLocal.unlock()
    }

    /// `LdnGames.importsLdn` con sus bounds exactos: MOD0,
    /// primera aparición de cada tag dinámico (4/5/6/10,
    /// máx. 4.096 entradas; un valor negativo no fija el
    /// tag y otro posterior puede darlo, como el `< 0` de
    /// Java), `n` de `DT_HASH` o `(strtab-symtab)/24`,
    /// topes `n ≤ 2^20` y `strsz ≤ 2^26`, toda lectura
    /// dentro del archivo y símbolo indefinido
    /// (`shndx == 0`) con prefijo `_ZN2nn3ldn` (la
    /// variante Private cuenta; definido no). No carga
    /// el main ni las tablas enteras como Java (hasta
    /// 24+64 MiB): lee por `pread` acotado y solo el
    /// prefijo del nombre de cada indefinido, mismo
    /// veredicto con memoria constante. `O_NOFOLLOW`:
    /// entre el chequeo de `archivoEnPack` y abrir, un
    /// enlace cambiado a mano en el pack visible no se
    /// sigue; `O_NONBLOCK` para que un FIFO puesto en
    /// ese hueco no cuelgue la apertura (el `fstat` de
    /// regular lo rechaza).
    private static func importaLdn(_ main: URL) -> Bool {
        let fd = Darwin.open(main.path,
                             O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var estado = stat()
        guard Darwin.fstat(fd, &estado) == 0,
              (estado.st_mode & S_IFMT) == S_IFREG
        else { return false }
        let len = Int64(estado.st_size)

        func leer(_ posicion: Int64, _ cantidad: Int)
            -> [UInt8]? {
            guard posicion >= 0, cantidad >= 0,
                  posicion <= len - Int64(cantidad)
            else { return nil }
            if cantidad == 0 { return [] }
            // r132 (06-5): sin inicializar; pread rellena todo o
            // se devuelve nil. repeating ponía a cero hasta
            // 96 KiB por trozo de símbolos (256 trozos).
            var fallo = false
            let datos = [UInt8](
                unsafeUninitializedCapacity: cantidad
            ) { bufer, inicializados in
                var leidos = 0
                while leidos < cantidad {
                    let n = Darwin.pread(
                        fd,
                        bufer.baseAddress?
                            .advanced(by: leidos),
                        cantidad - leidos,
                        off_t(posicion + Int64(leidos)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        fallo = true
                        break
                    }
                    if n == 0 { fallo = true; break }
                    leidos += n
                }
                inicializados = fallo ? 0 : cantidad
            }
            return fallo ? nil : datos
        }
        func u32(_ b: [UInt8], _ at: Int) -> UInt64 {
            UInt64(b[at]) | UInt64(b[at + 1]) << 8
                | UInt64(b[at + 2]) << 16
                | UInt64(b[at + 3]) << 24
        }
        func i64(_ b: [UInt8], _ at: Int) -> Int64 {
            Int64(bitPattern: u32(b, at)
                | u32(b, at + 4) << 32)
        }

        guard let cabecera = leer(4, 4) else { return false }
        let mod0 = Int64(u32(cabecera, 0))
        guard let marca = leer(mod0, 4),
              marca == Array("MOD0".utf8),
              let desplazamiento = leer(mod0 + 4, 4)
        else { return false }
        // Desplazamiento con signo, como getInt de Java.
        let dyn = mod0 + Int64(Int32(bitPattern:
            UInt32(u32(desplazamiento, 0))))
        var hash: Int64 = -1, strtab: Int64 = -1
        var symtab: Int64 = -1, strsz: Int64 = -1
        for i in 0..<4096 {
            guard let entrada = leer(dyn + Int64(i) * 16, 16)
            else { return false }
            let tag = i64(entrada, 0), v = i64(entrada, 8)
            if tag == 0 { break }
            if tag == 4 && hash < 0 { hash = v }
            else if tag == 5 && strtab < 0 { strtab = v }
            else if tag == 6 && symtab < 0 { symtab = v }
            else if tag == 10 && strsz < 0 { strsz = v }
        }
        // Fuera del archivo es false cerrado como el
        // IOException de Java, y acotar aquí evita que
        // las restas de abajo desborden con un tag
        // hostil cercano a Int64.max (Java envuelve y
        // falla; Swift traparía).
        guard strtab >= 0, symtab >= 0,
              strtab <= len, symtab <= len else { return false }
        let n: Int64
        if hash >= 0 {
            guard hash <= len - 8,
                  let cuenta = leer(hash + 4, 4)
            else { return false }
            n = Int64(u32(cuenta, 0))
        } else {
            n = (strtab - symtab) / 24
        }
        if strsz < 0 { strsz = min(len - strtab, 1 << 24) }
        guard n >= 0, n <= 1 << 20,
              strsz >= 0, strsz <= 1 << 26,
              symtab <= len - n * 24,
              strtab <= len - strsz else { return false }
        let buscado = Array("_ZN2nn3ldn".utf8)
        // Símbolos por trozos: el 0 es el nulo y Java
        // empieza en 1.
        var indice: Int64 = 1
        while indice < n {
            let trozo = min(n - indice, 4096)
            guard let simbolos = leer(symtab + indice * 24,
                                      Int(trozo) * 24)
            else { return false }
            for j in 0..<Int(trozo) {
                let base = j * 24
                let shndx = UInt16(simbolos[base + 6])
                    | UInt16(simbolos[base + 7]) << 8
                let nombre = Int64(u32(simbolos, base))
                if shndx != 0
                    || nombre + Int64(buscado.count) > strsz {
                    continue
                }
                guard let prefijo = leer(strtab + nombre,
                                         buscado.count)
                else { return false }
                if prefijo == buscado { return true }
            }
            indice += trozo
        }
        return false
    }

    // MARK: Líneas de arranque (LocalStart)

    /// DM_COOP/DM_UID/DM_COOP_MODS/DM_COOP_DISCOVERY=0 del arranque
    /// armado, con el internet siempre apagado
    /// (DM_COOP_INTERNET=0 y DM_COOP_ROOM= vacío: Local es solo
    /// LAN y ninguna sala de internet se hereda de un env viejo).
    /// Las líneas que el jugador escribió van después y ganan,
    /// como el original.
    /// Las líneas DM_COOP* si el arranque está armado de
    /// verdad —sala creada en esta sesión (anfitrión) o
    /// unión armada vigente para este título (2 minutos,
    /// ver arriba)— o, sin armado casado, si el juego se
    /// ofrece (`ofreceLocal`: main con `nn::ldn` y
    /// `local_play` != "0", ausente = ""): arranque ready
    /// del original (`LocalStart.hold`), líneas de
    /// anfitrión `DM_COOP=auto` para que el juego local
    /// del propio juego cree o encuentre salas sin elegir
    /// nada antes. Con armado casado manda el armado.
    /// Ready no consume nada —ni armado ajeno ni lo
    /// guardado, tampoco con `consumirAlEmitir`— y no
    /// limpia la sala preparada de otro juego: si el
    /// arranque sale, `consumirArmado` tras el sí del
    /// host limpia lo propio y conserva lo ajeno
    /// (`limpiarArranqueNormal`); si falla, todo sigue
    /// para el reintento. Sin armar ni ofrecer no se
    /// escribe nada y lo guardado se limpia: el juego
    /// arranca sin nodo coop, como el original sin sala.
    /// La unión vigente se consume al arrancar de verdad
    /// (`consumirArmado`, tras el sí del host): emitir las
    /// líneas antes de preparar consumía el armado aunque
    /// el arranque fallara después (sin JIT, sin RomFS,
    /// sin fuente) y el reintento ya iba sin sala, con el
    /// anuncio Bonjour aún vivo. El DM_UID sale del ajuste;
    /// si no es válido no se inventa uno aquí ni sale
    /// ready sin él —el módulo caería al Uid fijo
    /// compartido y dos dispositivos serían un jugador—:
    /// lo asegura quien arranca antes de llamar, como
    /// `LocalStart.launching` en cada lanzamiento. La
    /// línea manual del jugador va después y gana; que
    /// su `DM_COOP` no-`auto*` cancele pestaña y anuncio
    /// ready es de EnJuego/UI, no de estas líneas.
    static func lineasEntornoArmado(local: AjustesLocal,
                                    trucos: [TrucoJuego],
                                    juegoID: String,
                                    localPlay: String,
                                    consumirAlEmitir: Bool = true)
        -> [String] {
        // Huella completa (mods + trucos) de la Tienda viva,
        // solo si el arranque está armado de verdad o sale
        // ready: antes se enumeraba y hasheaba el romfs
        // escenificado en CADA arranque, también los
        // normales sin sala ni juego local.
        func huella() -> String {
            let tienda = Tienda.compartida
            return huellaActual(
                juegoID: juegoID,
                mods: tienda?.superficie.mods ?? [],
                trucos: trucos,
                trucosActivados: tienda?.ajustesDeJuego(id: juegoID)?
                    .wrappedValue.trucosActivados ?? false,
                build: buildDelPack(juegoID: juegoID))
        }
        // Ready solo con ID válido y juego ofrecido; el
        // lector del main no se toca si el ID ya falla.
        func lineasReady() -> [String]? {
            guard idJugadorValido(local.idJugador),
                  ofreceLocal(juegoID: juegoID,
                              localPlay: localPlay)
            else { return nil }
            return lineasEntorno(rol: "anfitrion",
                                 endpoint: nil,
                                 idJugador: local.idJugador,
                                 huellaMods: huella())
        }
        if local.rol == "unirse" {
            guard let guardado = endpointDeDireccion(
                      local.endpointUnion),
                  let armada = unionArmada(titleID: juegoID),
                  armada == guardado,
                  idJugadorValido(local.idJugador) else {
                // Sin unión casada, ready si se ofrece: la
                // unión vigente ajena (o la propia sin
                // casar) no se consume ni se limpia aquí.
                if let ready = lineasReady() { return ready }
                // Unión vigente de otro juego: este arranque
                // va normal sin destruirla (limpiar el estado
                // global la dejaba sin casar al arrancar su
                // juego). Solo se limpia si ninguna vigente
                // casa con el endpoint guardado.
                if hayUnionArmada(
                    endpointTexto: local.endpointUnion) {
                    return []
                }
                limpiarUnionArmada(titleID: juegoID)
                limpiarArranqueNormal()
                return []
            }
            let huellaMods = huella()
            if consumirAlEmitir { consumirArmado(titleID: juegoID) }
            return lineasEntorno(rol: local.rol, endpoint: armada,
                                 idJugador: local.idJugador,
                                 huellaMods: huellaMods)
        }
        guard local.salaPreparada,
              anfitrionArmado(titleID: juegoID),
              idJugadorValido(local.idJugador) else {
            // Sin anfitrión casado, ready si se ofrece:
            // tampoco apaga la sala preparada ajena ni
            // consume su armado (ver arriba).
            if let ready = lineasReady() { return ready }
            // Sala armada de otro juego: igual que la unión,
            // arrancar este no apaga salaPreparada ni el
            // armado ajeno. Y la propia vigente tampoco se
            // destruye si lo que falla es el ID de jugador
            // (o salaPreparada): la unión vigente se
            // conservaba en ese caso y el anfitrión no, así
            // que corregir el ID ya no servía dentro de los
            // 2 minutos y el anuncio quedaba vivo sin sala.
            if hayAnfitrionArmado(excluyendo: juegoID)
                || anfitrionArmado(titleID: juegoID) {
                return []
            }
            limpiarAnfitrionArmado(titleID: juegoID)
            limpiarArranqueNormal()
            return []
        }
        let huellaMods = huella()
        if consumirAlEmitir { consumirArmado(titleID: juegoID) }
        return lineasEntorno(rol: local.rol, endpoint: nil,
                             idJugador: local.idJugador,
                             huellaMods: huellaMods)
    }

    /// Consume el armado (unión y anfitrión) de este
    /// título y limpia lo guardado: solo cuando el host
    /// aceptó el arranque, también el ready (sin armado
    /// casado limpia lo propio caducado y, vía
    /// `limpiarArranqueNormal`, conserva sala y armado
    /// ajenos vigentes).
    static func consumirArmado(titleID: String) {
        limpiarUnionArmada(titleID: titleID)
        limpiarAnfitrionArmado(titleID: titleID)
        limpiarArranqueNormal()
    }

    static func lineasEntorno(rol: String, endpoint: Endpoint?,
                              idJugador: String,
                              huellaMods: String) -> [String] {
        // Sin endpoint válido no hay «join::puerto», y un
        // ID/huella con saltos no inyecta líneas de entorno.
        guard idJugadorValido(idJugador),
              ModKits.esHexASCII(huellaMods, minimo: 16,
                                 maximo: 16,
                                 soloMinusculas: true),
              rol != "unirse" || endpoint != nil else { return [] }
        let coop = rol == "unirse"
            ? "join:\(endpoint?.direccion ?? ""):\(endpoint?.puerto ?? puertoPorDefecto)"
            : "auto"
        return [
            "DM_COOP=\(coop)",
            "DM_UID=\(idJugador)",
            "DM_COOP_MODS=\(huellaMods)",
            "DM_COOP_DISCOVERY=0",
            "DM_COOP_INTERNET=0",
            "DM_COOP_ROOM=",
        ]
    }

    // MARK: Sala del motor (dlsym)

    struct Nodo: Identifiable, Equatable {
        let indice: Int
        let direccion: String
        let nombre: String
        var id: Int { indice }
    }

    struct SalaMotor: Equatable {
        var rol = ""
        var fase = ""
        var motivo: String?
        var buscando = false
        var puerto = 0
        var maximo = 0
        var cuenta = 0
        var propio = -1
        var nodos: [Nodo] = []
    }

    // r272 (05-3): size_t de la C ABI es UInt, no Int.
    private typealias FnSala = @convention(c)
        (UnsafeMutablePointer<CChar>?, UInt) -> UInt
    private typealias FnExpulsar = @convention(c) (Int32) -> Int32
    private typealias FnAnfitriones = @convention(c)
        (UnsafePointer<CChar>?) -> Int32

    /// Handle del proceso, abierto una vez: la sala se
    /// consulta periódicamente y dlopen sin dlclose
    /// sumaba una referencia por consulta.
    nonisolated(unsafe) private static let procesoDlopen:
        UnsafeMutableRawPointer? = dlopen(nil, RTLD_NOW)

    private static func simbolo<T>(_ nombre: String, como tipo: T.Type) -> T? {
        guard let proceso = procesoDlopen,
              let direccion = dlsym(proceso, nombre) else { return nil }
        return unsafeBitCast(direccion, to: T.self)
    }

    /// La sala en curso según el motor; nil sin nodo coop en este
    /// arranque (DM_COOP sin poner) o sin símbolo.
    static func salaDelMotor() -> SalaMotor? {
        guard let funcion = simbolo("nxhost_peanuts_local_room",
                                    como: FnSala.self) else { return nil }
        // r134 (06-8): sin inicializar; solo se lee el prefijo
        // que el motor dice haber escrito (largo).
        var largo = 0
        let buffer = [CChar](unsafeUninitializedCapacity: 4096) {
            puntero, inicializados in
            largo = Int(clamping: funcion(
                puntero.baseAddress, UInt(puntero.count)))
            inicializados = largo > 0
                ? min(largo, puntero.count) : 0
        }
        guard largo > 0 else { return nil }
        var sala = SalaMotor()
        // Hasta el primer cero y como mucho lo que el motor
        // dice que escribió: String(cString:) leía fuera
        // del buffer si lo llenaba sin terminar en cero.
        let textoSala = String(decoding: buffer
            .prefix(min(largo, buffer.count))
            .prefix { $0 != 0 }
            .map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // RoomState.parse del original: sin línea v ni role
        // no hay sala (NONE), una fase que no conoce no pisa
        // la anterior, el motivo solo vale con phase=left y
        // un número fuera de rango cae a su defecto, no se
        // recorta al rango («max=9» es 0, no una sala de 8
        // que se anuncia; «count=9» es 0). num() recorta con
        // trim() de Java y parseInt acepta el signo.
        func numero(_ texto: String, defecto: Int,
                    _ rango: ClosedRange<Int>) -> Int {
            // parseInt entero tras el trim, dígitos
            // Unicode Nd incluidos, como RoomState.num
            // (r53); el motor emite ASCII, pero la
            // clase queda cerrada igual que en feed y
            // manifiesto.
            guard let v = ModKits.enteroJava(
                    ModKits.recortarJava(texto), bits: 32),
                  rango.contains(Int(v)) else { return defecto }
            return Int(v)
        }
        var haySala = false
        for lineaCruda in textoSala.split(separator: "\n",
                                     omittingEmptySubsequences: false) {
            // CRLF (r98): «role=host\r» no era anfitrión
            // para nadie (anuncio, expulsar, cuenta) y
            // «phase=left\r» no cerraba la sala; los
            // números ya se recortaban con trim de Java.
            let linea = lineaCruda.hasSuffix("\r")
                ? lineaCruda.dropLast() : lineaCruda
            guard let igual = linea.firstIndex(of: "="),
                  igual != linea.startIndex else { continue }
            let clave = String(linea[..<igual])
            let valor = String(linea[linea.index(after: igual)...])
            switch clave {
            case "v": haySala = true
            case "role": sala.rol = valor; haySala = true
            case "phase":
                if ["none", "open", "joined", "left"]
                    .contains(valor) {
                    sala.fase = valor
                }
            case "reason": sala.motivo = valor
            case "looking": sala.buscando = valor == "1"
            case "port":
                sala.puerto = numero(valor, defecto: 0, 0...65535)
            case "max":
                sala.maximo = numero(valor, defecto: 0, 0...8)
            case "count":
                sala.cuenta = numero(valor, defecto: 0, 0...8)
            case "self":
                sala.propio = numero(valor, defecto: -1, -1...7)
            case "node":
                let campos = valor.split(separator: "\t",
                                             omittingEmptySubsequences: false)
                    .map(String.init)
                // RoomState: índice 0..7, dos campos bastan
                // (sin nombre) y el último nodo de un índice
                // manda (TreeMap.put), no el primero.
                if campos.count >= 2 {
                    let indice = numero(campos[0], defecto: -1,
                                        0...7)
                    if indice >= 0 {
                    // Nombre y dirección vienen de un par de
                    // red vía el motor: sin limpiar, un nombre
                    // con bidi/invisibles se pintaba tal cual
                    // en la lista y en el aviso de expulsión
                    // (el TXT de sala sí pasa por
                    // nombreVisibleSeguro). Acotado y recortado;
                    // si queda vacío la vista pone «Jugador N».
                    // La dirección solo si es IPv4 de verdad.
                        let nombre = textoAcotado(
                            ModsYTrucosAplicados
                                .nombreVisibleSeguro(
                                    campos.dropFirst(2)
                                        .joined(separator: "\t"))
                                .trimmingCharacters(
                                    in: .whitespaces),
                            maximo: 128)
                        sala.nodos.removeAll {
                            $0.indice == indice
                        }
                        sala.nodos.append(Nodo(
                            indice: indice,
                            direccion: endpointDeDireccion(
                                campos[1])?.direccion ?? "",
                            nombre: nombre))
                    }
                }
            default: break
            }
        }
        guard haySala else { return nil }
        if sala.fase != "left" { sala.motivo = nil }
        sala.nodos.sort { $0.indice < $1.indice }
        return sala
    }

    /// Expulsa a un jugador (solo anfitrión): 0 hecho, otro código
    /// el error del módulo, -1 sin símbolo.
    static func expulsar(nodo: Int) -> Int32 {
        guard let expulsar = simbolo("nxhost_peanuts_local_kick",
                                     como: FnExpulsar.self),
              let indice = Int32(exactly: nodo) else { return -1 }
        return expulsar(indice)
    }

    /// Las salas encontradas, al nodo coop: «nombre\tip\tpuerto»
    /// por línea. Devuelve cuántas guardó, -1 sin nodo aún (se
    /// reenvían cuando el juego use el inalámbrico local).
    static func pasarAnfitriones(_ salas: [SalaAnunciada]) -> Int32 {
        guard let funcion = simbolo("nxhost_peanuts_local_hosts",
                                    como: FnAnfitriones.self)
        else { return -1 }
        let texto = salas.compactMap { sala -> String? in
            // Dirección IPv4 y puerto de verdad: una con
            // tabulador/salto inyectaba anfitriones falsos.
            let octetos = sala.direccion.split(separator: ".")
            guard octetos.count == 4,
                  octetos.allSatisfy({ octeto in
                      !octeto.isEmpty && octeto.count <= 3
                          && octeto.allSatisfy { $0.isASCII && $0.isNumber }
                          && (Int(octeto) ?? 256) <= 255
                  }),
                  (1...65535).contains(sala.puerto),
                  // Solo LAN también aquí: una sala Bonjour
                  // puede anunciar una IP pública y pasarla al
                  // motor lo conectaba fuera de la red local
                  // pese a DM_COOP_INTERNET=0.
                  let endpoint = endpointDeDireccion(
                      sala.direccion),
                  esLAN(endpoint.ip) else { return nil }
            let nombre = ModsYTrucosAplicados
                .nombreVisibleSeguro(sala.nombre)
            return "\(nombre)\t\(sala.direccion)\t\(sala.puerto)"
        }.joined(separator: "\n")
        return texto.withCString { funcion($0) }
    }
}

/// Buscador y anuncio Bonjour de salas, como RoomBrowser/RoomBeacon:
/// busca `_peanuts-local._tcp`, resuelve cada sala a su IPv4 y lee
/// su TXT; anuncia la propia sin ligar el puerto de control.
@MainActor
final class RedLocalBonjour: NSObject, ObservableObject,
    NetServiceBrowserDelegate, NetServiceDelegate {
    /// La red local de la app, compartida: el anuncio es de
    /// la sala, no de la pantalla. Como @StateObject de
    /// LocalView moría al salir de Peanuts Local (volver a
    /// la página o cerrar el menú en juego) y la sala
    /// dejaba de anunciarse con salaPreparada en true y
    /// «Sala anunciada en tu Wi-Fi» en el menú rápido:
    /// nadie la veía hasta reabrir la pantalla. Solo se
    /// para al cerrar la sala o unirse a otra
    /// (pararAnuncio); la búsqueda sí se para al salir.
    static let compartida = RedLocalBonjour()

    @Published var salas: [LocalRed.SalaAnunciada] = []
    @Published var buscando = false
    @Published var anunciando = false
    @Published var error: String?

    private let navegador = NetServiceBrowser()
    private var servicios: [String: NetService] = [:]
    private var anuncio: NetService?
    private var nombreAnuncio = ""
    private var puertoAnuncio = 0
    private var anuncioFallo = false
    private var ultimoTXT: [String: String]?
    private var temporizadorAnuncio: Timer?
    private var falloAnuncioDesde: Date?
    private var reintentoAnuncio = false
    private var intentosResolver: [String: Int] = [:]

    override init() {
        super.init()
        navegador.delegate = self
        // Tras la suspensión el temporizador no corrió,
        // la búsqueda pudo morir y la lista guarda salas
        // que ya no están: al volver, buscar de nuevo y
        // disparar el refresco del anuncio (caducidad
        // del armado y reintento se juzgan con el reloj
        // de pared, no con ticks perdidos dormido).
        NotificationCenter.default.addObserver(
            forName: UIApplication
                .willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.alVolver() }
        }
    }

    private func alVolver() {
        if buscando {
            pararBusqueda()
            buscar()
        }
        temporizadorAnuncio?.fire()
    }

    func buscar() {
        guard !buscando else { return }
        buscando = true
        error = nil
        navegador.searchForServices(
            ofType: LocalRed.tipoServicio, inDomain: "local.")
    }

    func pararBusqueda() {
        // Antes de parar: el aviso de parada del navegador
        // distingue así la parada pedida de la del sistema
        // (permiso de red local revocado, Wi-Fi caída).
        buscando = false
        navegador.stop()
        // Al parar, lo descubierto deja de ser «cercano»:
        // la lista vieja no se une a salas que ya no están.
        // Y se deja de monitorizar: sin esto, un TXT nuevo
        // repoblaba la lista (y pasaba anfitriones al
        // motor) con la pantalla ya cerrada.
        for servicio in servicios.values {
            servicio.stopMonitoring()
            servicio.stop()
        }
        servicios.removeAll()
        intentosResolver.removeAll()
        salas.removeAll()
    }

    /// Anuncia la sala del anfitrión; al cambiar el TXT (jugadores,
    /// puerto) se vuelve a registrar, como el original cada segundo.
    func anunciar(txt: [String: String], puerto: Int,
                  reintento: Bool = false) {
        ultimoTXT = txt
        if !reintento { reintentoAnuncio = false }
        if nombreAnuncio.isEmpty {
            nombreAnuncio = LocalRed.nombreServicioNuevo()
        }
        let puertoSeguro = (1...65535).contains(puerto)
            ? puerto : LocalRed.puertoPorDefecto
        let datosTXT = NetService.data(
            fromTXTRecord: txt.mapValues { Data($0.utf8) })
        // Mismo puerto: solo cambia el TXT, sin parar y
        // republicar con el mismo nombre (la republicación
        // inmediata chocaba con el anuncio anterior aún sin
        // retirar y la sala dejaba de anunciarse).
        if let anuncio, puertoAnuncio == puertoSeguro,
           !anuncioFallo {
            if anuncio.setTXTRecord(datosTXT) {
                arrancarRefrescoAnuncio()
                return
            }
            // No aceptó el TXT (servicio muerto): republicar
            // en vez de dar la sala por anunciada.
        }
        if anuncioFallo {
            // Nombre nuevo: el anterior pudo chocar con otro
            // anuncio y republicar el mismo fallaba siempre.
            nombreAnuncio = LocalRed.nombreServicioNuevo()
            anuncioFallo = false
            falloAnuncioDesde = nil
        }
        pararAnuncio(limpiar: false)
        let servicio = NetService(
            domain: "local.", type: LocalRed.tipoServicio,
            name: nombreAnuncio, port: Int32(puertoSeguro))
        servicio.delegate = self
        servicio.setTXTRecord(datosTXT)
        anuncio = servicio
        puertoAnuncio = puertoSeguro
        servicio.publish()
        arrancarRefrescoAnuncio()
    }

    /// La sala se anuncia al prepararla, antes de que el
    /// motor la abra en el juego: sin refresco, el TXT se
    /// quedaba con cuenta «-» y el puerto por defecto para
    /// siempre y los demás veían «sala aún no abierta» (o
    /// intentaban unirse a un puerto que no era) aunque la
    /// sala ya estuviera abierta y con jugadores. Cada 2 s
    /// se releen cuenta y puerto del motor y se republica
    /// solo si cambian, como el original cada segundo.
    private func arrancarRefrescoAnuncio() {
        guard temporizadorAnuncio == nil else { return }
        temporizadorAnuncio = Timer.scheduledTimer(
            withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, var txt = self.ultimoTXT,
                  self.anuncio != nil else { return }
            // Armado caducado sin arrancar: el anuncio no
            // sigue vivo para siempre anunciando una sala
            // que ningún arranque va a abrir (los demás la
            // veían «aún no abierta» y se unían a nada, y
            // esta pantalla decía «Sala anunciada»). Con la
            // sala del motor abierta manda ella, y tras
            // arrancar salaPreparada ya se limpió al
            // consumir el armado, así que cargar el juego
            // no mata el anuncio.
            if LocalRed.salaDelMotor()?.rol != "host",
               let tienda = Tienda.compartida,
               tienda.superficie.local.salaPreparada,
               let titleID = txt["t"],
               !LocalRed.anfitrionArmado(titleID: titleID) {
                tienda.superficie.local.salaPreparada = false
                self.pararAnuncio()
                return
            }
            if self.anuncioFallo {
                // Anuncio caído (permiso de red local
                // denegado o revocado, Wi-Fi): reintento a
                // los ~30 s de reloj de pared desde el
                // fallo, no tras 15 ticks: dormido el
                // temporizador no corre y al volver se
                // esperaban otros 30 s con la sala ya
                // invisible. Mientras tanto no se escanea
                // build ni huella cada 2 s para un anuncio
                // que no está publicado.
                // Edad negativa también reintenta
                // (r96): con el reloj movido atrás tras
                // el fallo, «>= 30» no llegaba hasta
                // que el reloj alcanzaba el sello y la
                // sala quedaba sin anunciar horas.
                guard let desde = self.falloAnuncioDesde
                else { return }
                let edadFallo = Date()
                    .timeIntervalSince(desde)
                guard edadFallo >= 30 || edadFallo < 0
                else { return }
                self.anunciar(txt: txt,
                              puerto: self.puertoAnuncio,
                              reintento: true)
                return
            }
            // Sin sala del motor (aún no abierta o sin
            // nodo coop) cuenta «-» y puerto por defecto:
            // salaDelMotor() es opcional y usarlo tal cual
            // no compilaba. Y solo la sala anfitriona dice
            // cuenta/puerto: como estación, su cuenta y su
            // puerto no son los de la sala anunciada y los
            // demás veían una sala abierta que no era.
            let sala = LocalRed.salaDelMotor()
                .flatMap { $0.rol == "host" ? $0 : nil }
                ?? LocalRed.SalaMotor()
            txt["c"] = (1...8).contains(sala.maximo)
                ? "\(min(max(sala.cuenta, 0), sala.maximo))"
                    + "/\(sala.maximo)"
                : "-"
            let puerto = (1...65535).contains(sala.puerto)
                ? sala.puerto : LocalRed.puertoPorDefecto
            txt["p"] = String(puerto)
            // Build y huella también al día: se fijaban al
            // crear la sala y construir el pack o tocar
            // mods/trucos después (antes de jugar) dejaba
            // el anuncio con «sin build» y la huella
            // vieja, y los demás se veían incompatibles
            // con la sala que ya corría.
            if let tienda = Tienda.compartida,
               let titleID = txt["t"] {
                let build = LocalRed.buildDelPack(
                    juegoID: titleID)
                txt["b"] = build?.lowercased() ?? "-"
                txt["m"] = LocalRed.huellaActual(
                    juegoID: titleID,
                    mods: tienda.superficie.mods,
                    trucos: tienda.superficie.trucos,
                    trucosActivados: tienda
                        .ajustesDeJuego(id: titleID)?
                        .wrappedValue.trucosActivados
                        ?? false,
                    build: build)
            }
            if txt != self.ultimoTXT
                || puerto != self.puertoAnuncio {
                self.anunciar(txt: txt, puerto: puerto)
            }
        }
        // r262 (01-3): sin tolerancia el refresco
        // despertaba cada 2 s exactos sin coalescer
        // con el vigilante de sala (también 2 s) ni
        // con otro trabajo; el TXT solo se republica
        // si cambia y medio segundo no deja la sala
        // invisible ni con la cuenta vieja más que
        // ese margen, como r256 (01-4).
        temporizadorAnuncio?.tolerance = 0.5
        // r288 (06-1): scheduledTimer solo va en el
        // modo por defecto: durante el seguimiento
        // de un scroll/menú el refresco de 2 s se
        // paraba entero (TXT/cuenta viejos y la
        // caducidad del armado sin juzgar), como el
        // poll Joy-Con antes de r257 y el contador
        // fps antes de r112. En common, como ellos
        // y TiempoJugado.
        if let temporizadorAnuncio {
            RunLoop.main.add(temporizadorAnuncio,
                             forMode: .common)
        }
    }

    func pararAnuncio(limpiar: Bool = true) {
        anuncio?.stop()
        anuncio = nil
        puertoAnuncio = 0
        anunciando = false
        anuncioFallo = false
        falloAnuncioDesde = nil
        if limpiar {
            ultimoTXT = nil
            reintentoAnuncio = false
            temporizadorAnuncio?.invalidate()
            temporizadorAnuncio = nil
        }
    }

    // MARK: NetServiceBrowserDelegate

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didFind service: NetService,
                           moreComing: Bool) {
        // Aviso tardío tras parar la búsqueda: repoblaba
        // servicios monitorizados y al buscar otra vez la
        // sala vieja volvía sin haber sido descubierta.
        guard buscando else {
            service.stopMonitoring()
            service.stop()
            return
        }
        // Tope en la LAN: miles de anuncios falsos dejaban
        // miles de NetService resolviendo y monitorizando
        // en el hilo principal, y la lista ordenándose en
        // cada TXT. Salas de verdad hay unas pocas.
        guard servicios[service.name] != nil
            || servicios.count < 64 else { return }
        // Sustituido por otro objeto con el mismo nombre:
        // el viejo seguía monitorizando y su TXT repoblaba
        // la lista aunque ya no fuera el descubierto.
        if let viejo = servicios[service.name], viejo !== service {
            viejo.stopMonitoring()
            viejo.stop()
        }
        servicios[service.name] = service
        intentosResolver[service.name] = 0
        service.delegate = self
        service.resolve(withTimeout: 5)
        service.startMonitoring()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didRemove service: NetService,
                           moreComing: Bool) {
        // Parar de monitorizar: sin esto, un TXT posterior
        // del servicio retirado volvía a meter su sala en
        // la lista (y a pasarla al motor) ya cerrada.
        // Pero solo el objeto vigente: el aviso tardío de
        // un objeto sustituido con el mismo nombre paraba
        // y borraba la sala nueva que lo reemplazó.
        if let vigilado = servicios[service.name],
           vigilado !== service {
            service.stopMonitoring()
            service.stop()
            return
        }
        let vigilado = servicios[service.name] ?? service
        vigilado.stopMonitoring()
        vigilado.stop()
        servicios[service.name] = nil
        intentosResolver[service.name] = nil
        salas.removeAll { $0.servicio == service.name }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didNotSearch errorDict: [String: NSNumber]) {
        // La búsqueda murió: lo monitorizado no se queda
        // vivo para repoblar la lista al buscar otra vez.
        for servicio in servicios.values {
            servicio.stopMonitoring()
            servicio.stop()
        }
        servicios.removeAll()
        intentosResolver.removeAll()
        salas.removeAll()
        buscando = false
        error = "No se pudo buscar salas en esta Wi-Fi. Revisa el "
            + "permiso de red local de la app."
    }

    func netServiceBrowserDidStopSearch(
        _ browser: NetServiceBrowser) {
        // Parada no pedida (permiso revocado, Wi-Fi caída):
        // sin esto «Buscando salas…» quedaba para siempre y
        // buscar() no reintentaba porque buscando seguía
        // en true. La parada pedida ya puso buscando=false.
        guard buscando else { return }
        buscando = false
        error = "La búsqueda de salas se detuvo. Revisa el "
            + "permiso de red local de la app y la Wi-Fi."
    }

    // MARK: NetServiceDelegate

    func netServiceDidStop(_ sender: NetService) {
        // El sistema paró el anuncio (permiso revocado):
        // anunciando no se queda en true fingiendo una sala
        // visible; el refresco lo reintenta. La parada
        // pedida ya dejó anuncio en nil o sustituido.
        if sender === anuncio, ultimoTXT != nil {
            anunciando = false
            anuncioFallo = true
            if falloAnuncioDesde == nil {
                falloAnuncioDesde = Date()
            }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard servicios[sender.name] === sender else { return }
        intentosResolver[sender.name] = 0
        actualizar(sender)
    }

    func netService(_ sender: NetService,
                    didNotResolve errorDict: [String: NSNumber]) {
        guard servicios[sender.name] === sender else { return }
        // Sin reintento, una resolución que caduca dejaba la
        // sala sin dirección para siempre (fila visible pero
        // imposible de unir) hasta salir y volver.
        let intentos = (intentosResolver[sender.name] ?? 0) + 1
        intentosResolver[sender.name] = intentos
        if intentos <= 3, servicios[sender.name] === sender {
            sender.resolve(withTimeout: 5)
        }
    }

    func netService(_ sender: NetService,
                    didUpdateTXTRecord data: Data) {
        actualizar(sender)
    }

    func netServiceDidPublish(_ sender: NetService) {
        if sender === anuncio {
            anunciando = true
            anuncioFallo = false
            falloAnuncioDesde = nil
            reintentoAnuncio = false
            // publish() puede auto-renombrar ante un
            // conflicto mDNS (p. ej. republicar el mismo
            // nombre al cambiar de puerto o reabrir la
            // sala con el anuncio anterior aún en caché):
            // el nombre real es sender.name, y sin
            // adoptarlo actualizar() no reconocía el
            // anuncio propio descubierto y la sala salía
            // como cercana de sí misma (r73).
            let anterior = nombreAnuncio
            nombreAnuncio = sender.name
            salas.removeAll {
                $0.servicio == anterior
                    || $0.servicio == sender.name
            }
        }
    }

    func netService(_ sender: NetService,
                    didNotPublish errorDict: [String: NSNumber]) {
        if sender === anuncio {
            anunciando = false
            // Sin esto, el siguiente anunciar() solo cambiaba
            // el TXT de un servicio que nunca se publicó y la
            // sala no se anunciaba nunca.
            anuncioFallo = true
            if falloAnuncioDesde == nil {
                falloAnuncioDesde = Date()
            }
            error = "La sala no se pudo anunciar en esta Wi-Fi. "
                + "Revisa el permiso de red local de la app; "
                + "se reintentará solo."
            // Un reintento con nombre nuevo sin esperar a
            // que la pantalla vuelva a anunciar: si no,
            // «Anunciando la sala…» era para siempre.
            if !reintentoAnuncio, let ultimoTXT {
                reintentoAnuncio = true
                anunciar(txt: ultimoTXT, puerto: puertoAnuncio,
                         reintento: true)
            }
        }
    }

    private func actualizar(_ servicio: NetService) {
        // Solo el objeto descubierto y vigente: un servicio
        // retirado o sustituido que aún avisa no repuebla.
        guard buscando,
              servicios[servicio.name] === servicio else { return }
        // El propio anuncio nunca es una sala cercana,
        // también tras parar el anuncio (anuncio ya nil).
        guard servicio !== anuncio,
              servicio.name != nombreAnuncio,
              let datosTXT = servicio.txtRecordData() else { return }
        // UTF-8 estricto por valor, como RoomTxt.decode:
        // String(decoding:) ponía U+FFFD y una sala con
        // el nombre no UTF-8 se enseñaba «�» aquí y no
        // existe allí; el valor malo es campo ausente.
        var txt: [String: String] = [:]
        for (clave, valor) in NetService.dictionary(
            fromTXTRecord: datosTXT) {
            if let texto = String(data: valor, encoding: .utf8) {
                txt[clave] = texto
            }
        }
        guard var sala = LocalRed.decodificarTXT(txt) else {
            // TXT que pasó a inválido: la sala vieja no
            // sigue en la lista como compatible.
            salas.removeAll { $0.servicio == servicio.name }
            return
        }
        sala.servicio = servicio.name
        sala.direccion = Self.ipv4(de: servicio) ?? ""
        if let i = salas.firstIndex(where: {
            $0.servicio == servicio.name
        }) {
            // TXT repetido sin cambios (un anuncio que
            // republica en bucle en la LAN): ni reordenar
            // ni republicar la lista en cada aviso (r71).
            if salas[i] == sala { return }
            salas[i] = sala
        } else if salas.count < 64 {
            salas.append(sala)
        } else {
            return
        }
        // Orden Java (r59): lowercased()+«<» ordenaba por
        // escalares y «Ábaco» iba antes que «Zoo».
        salas.sort { antesNombreJava($0.nombre, $1.nombre) }
    }

    private static func ipv4(de servicio: NetService) -> String? {
        var primera: String?
        var enlaceLocal: String?
        for datos in servicio.addresses ?? [] {
            var direccion = sockaddr()
            datos.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress {
                    memcpy(&direccion, base,
                           min(buffer.count, MemoryLayout<sockaddr>.size))
                }
            }
            guard direccion.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            // r135 (06-3): sin poner a cero el bufer; inet_ntop
            // escribe la direccion terminada en NUL o falla, y
            // solo se inicializa hasta ese NUL.
            var copia = direccion
            var resultado: UnsafePointer<CChar>?
            let texto = [CChar](
                unsafeUninitializedCapacity: Int(INET_ADDRSTRLEN)
            ) { bufer, inicializados in
                bufer[0] = 0
                resultado = withUnsafePointer(to: &copia) { puntero in
                    puntero.withMemoryRebound(to: sockaddr_in.self,
                                              capacity: 1) { entrada in
                        var addr = entrada.pointee.sin_addr
                        return inet_ntop(AF_INET, &addr,
                                         bufer.baseAddress,
                                         socklen_t(bufer.count))
                    }
                }
                var n = 0
                while n < bufer.count && bufer[n] != 0 { n += 1 }
                inicializados = min(n + 1, bufer.count)
            }
            if resultado != nil {
                let direccion = String(cString: texto)
                let ip = LocalRed.endpointDeDireccion(
                    direccion)?.ip
                // Loopback nunca (r97): esLAN lo incluye
                // para la dirección tecleada, pero una
                // sala cercana que resuelve a 127.x es
                // este mismo dispositivo —el anuncio
                // propio ya se filtra por nombre— y
                // unirse armaba la unión contra el nodo
                // coop propio, no contra el anfitrión.
                if let ip, ip >> 24 == 127 { continue }
                if primera == nil { primera = direccion }
                // La de la LAN manda: un servicio puede
                // resolver también a una IP pública o de VPN
                // y quedarse con la primera hacía la sala
                // inunible pese a estar en la misma Wi-Fi.
                // La link-local (169.254) es solo reserva,
                // como en ipLocalSinCache: devuelta en
                // cuanto salía, ganaba a la LAN de verdad
                // que resolvía después y la unión iba a
                // una dirección que el otro lado puede no
                // tener en esta Wi-Fi.
                if let ip, LocalRed.esLAN(ip) {
                    if ip >> 16 == 0xA9FE {
                        if enlaceLocal == nil {
                            enlaceLocal = direccion
                        }
                    } else {
                        return direccion
                    }
                }
            }
        }
        return enlaceLocal ?? primera
    }
}

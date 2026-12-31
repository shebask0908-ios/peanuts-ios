import CoreFoundation // r127 (05-10): CFData below, not via UIKit/Foundation
import CoreGraphics // r127 (05-10): CGSize/CGImage below
import CryptoKit
import Darwin
import Foundation
import UIKit

/// Companion en el panel, traducción de `companion/*` del original
/// 0.2.3 a una sola pantalla: el paquete `.dsmod.zip` (formato de
/// Eden Duo) se valida entero como `CompanionFile.java` (CRC de cada
/// entrada vía el lector zip, title ID de package.json y del
/// manifiesto, SHA-256 de la librería del módulo, runtime mínimo),
/// el catálogo es el de releases de eden-duo-companions y solo se
/// lee cuando el jugador lo pide, y el panel dibuja el frame RGBA
/// del runtime ya enlazado en el motor (`nxhost_peanuts_frame*`,
/// `rt_state`, `touch`, `panel`, `present`, `haptic`, por `dlsym`
/// como KitsPnk).
///
/// Lo que iOS no puede: el módulo nativo de un companion es una
/// librería `android-arm64-v8a` dentro del paquete; el runtime del
/// motor no tiene plataforma para ella en iOS (`Platform()` en
/// mod_module.cpp devuelve vacío fuera de Android/Linux), así que
/// un companion que la necesita no carga aquí y se dice tal cual.
/// Instalar sí se hace aquí: `instalar` extrae el paquete validado
/// a `packs/peanuts/<paquete>/`, la raíz que escanea
/// `rt_find_package`, con el intercambio .new/.old del original.
enum CompanionRuntime {
    /// Runtime que implementa el motor (DualScreenRuntimeVersion).
    static let versionRuntime = 25
    static let urlReleases = "https://api.github.com/repos/igawa6"
        + "/eden-duo-companions/releases?per_page=100"
    static let urlNombres = "https://raw.githubusercontent.com/igawa6"
        + "/eden-duo-companions/main/catalog.json"

    struct Info: Equatable {
        let titleID: String
        let version: String
        let nombre: String
        let paqueteArchivo: String?
        let runtimeMinimo: Int
        let traeModuloAndroid: Bool
    }

    /// Nombre de paquete del catálogo, por bytes
    /// (r93): «^hex16(-[A-Za-z0-9]+-version)?\.dsmod
    /// \.zip\z» con version «[0-9][0-9A-Za-z.\-]*».
    /// La regex se compilaba por paquete leído y
    /// corría por activo del catálogo (10.000). El
    /// sufijo se quita primero: la versión voraz de
    /// la regex también puede llevar «.dsmod.zip»
    /// dentro y manda el último sufijo.
    static func analizarNombrePaquete(_ nombre: String)
        -> (titulo: String, paquete: String?,
            version: String?)? {
        guard nombre.hasSuffix(".dsmod.zip") else {
            return nil
        }
        let cuerpo = nombre.dropLast(10)
        // r162 (05-7): utf8.count recorría el nombre entero
        // por activo del catálogo para juzgar >= 16; los
        // primeros 16 bytes bastan, mismo veredicto.
        guard cuerpo.utf8.prefix(16).count >= 16
        else { return nil }
        let titulo = String(cuerpo.prefix(16))
        guard ModKits.esHexASCII(titulo, minimo: 16,
                                 maximo: 16) else {
            return nil
        }
        let resto = cuerpo.dropFirst(16)
        if resto.isEmpty { return (titulo, nil, nil) }
        guard resto.hasPrefix("-") else { return nil }
        let trasGuion = resto.dropFirst()
        guard let guion = trasGuion.firstIndex(of: "-")
        else { return nil }
        let paquete = trasGuion[..<guion]
        let version = trasGuion[trasGuion.index(after: guion)...]
        guard !paquete.isEmpty,
              paquete.utf8.allSatisfy({ b in
                  (48...57).contains(b)
                      || (65...90).contains(b)
                      || (97...122).contains(b)
              }),
              let primero = version.utf8.first,
              (48...57).contains(primero),
              version.utf8.allSatisfy({ b in
                  (48...57).contains(b)
                      || (65...90).contains(b)
                      || (97...122).contains(b)
                      || b == 46 || b == 45
              })
        else { return nil }
        return (titulo, String(paquete), String(version))
    }

    /// Primer 64-hex del texto (con «sha256:»
    /// delante si se pide), por bytes (r93): la
    /// regex se compilaba por activo con digest y
    /// por descarga de huella hermana. Como la
    /// regex, un «sha256:» sin 64 hex detrás no
    /// tapa uno posterior que sí los trae.
    static func shaEnTexto(_ texto: String,
                           conPrefijo: Bool) -> String? {
        // r172 (05-2): Array(utf8) copiaba el texto entero
        // (digest por activo del catálogo, huella hermana
        // de hasta 64 KiB) solo para escanearlo; sobre el
        // almacenamiento contiguo, misma huella.
        var texto = texto
        return texto.withUTF8 { b in
        // r201 (05-7): b.count se releia en hex64
        // (dos juicios por candidato) y en la
        // guarda y el tope de cada escaneo, por
        // activo del catalogo (10.000); una vez.
        let cuentaBytes = b.count
        func esHex(_ byte: UInt8) -> Bool {
            (48...57).contains(byte)
                || (65...70).contains(byte)
                || (97...102).contains(byte)
        }
        func hex64(desde i: Int) -> String? {
            // Frontera no-hex a ambos lados (r107,
            // 05-5): una racha de 65+ hex (un SHA-512
            // de 128) se leía como el SHA-256 de sus
            // primeros 64 dígitos —o de los últimos,
            // al avanzar el escaneo sin prefijo— y la
            // descarga se rechazaba por no casar con
            // una huella que no era un SHA-256. Con
            // prefijo, una racha larga no tapa una
            // aparición posterior válida: el bucle
            // sigue buscando.
            // r202 (05-7): i + 64 se calculaba en los
            // dos juicios de frontera y en los dos
            // cortes, por candidato del catalogo
            // (10.000); una vez, misma huella.
            let finHex = i + 64
            guard finHex <= cuentaBytes,
                  i == 0 || !esHex(b[i - 1]),
                  finHex == cuentaBytes || !esHex(b[finHex]),
                  b[i..<finHex].allSatisfy(esHex)
            else { return nil }
            // r173 (05-6): lowercased() copiaba la
            // huella por activo; hex ya juzgado, solo
            // A-F baja, misma huella.
            return String(decoding: b[i..<finHex] // r202 (05-7)
                .lazy.map {
                    $0 >= 65 && $0 <= 70 ? $0 + 32 : $0
                }, as: UTF8.self)
        }
        if conPrefijo {
            // r174 (05-2): Array(«sha256:») se construía
            // por activo del catálogo (10.000) y por
            // huella hermana; los 7 bytes se juzgan en
            // el sitio, misma huella.
            guard cuentaBytes >= 7 + 64 else {
                return nil
            }
            for i in 0...(cuentaBytes - 7 - 64)
            where b[i] == 115 && b[i + 1] == 104
                && b[i + 2] == 97 && b[i + 3] == 50
                && b[i + 4] == 53 && b[i + 5] == 54
                && b[i + 6] == 58 {
                if let sha = hex64(desde: i + 7) {
                    return sha
                }
            }
            return nil
        }
        guard cuentaBytes >= 64 else { return nil }
        for i in 0...(cuentaBytes - 64) {
            if let sha = hex64(desde: i) { return sha }
        }
        return nil
        }
    }

    enum Rechazo: Error {
        case noEsCompanion
        case danado(String)
        case otroJuego(String)
        case necesitaAppNueva(Int)
        var texto: String {
            switch self {
            case .noEsCompanion:
                return "Eso no es un companion de segunda pantalla. "
                    + "Elige un archivo .dsmod.zip."
            case .danado(let porque):
                // Sin «descárgalo otra vez»: varios motivos
                // (sin huella, dirección no válida, ya hay
                // una instalación en curso) darían lo mismo
                // al reintentar tal cual.
                return "No se ha instalado el companion: "
                    + "\(porque)."
            case .otroJuego(let titleID):
                return "Este companion es para otro juego "
                    + "(title ID \(titleID)), no para este."
            case .necesitaAppNueva(let runtime):
                return "Este companion necesita una versión más nueva "
                    + "de la app (runtime \(runtime), esta app tiene "
                    + "\(CompanionRuntime.versionRuntime))."
            }
        }
    }

    /// Lee y comprueba el paquete entero, como `CompanionFile.read`.
    static func leer(_ zip: Data, nombreArchivo: String?) throws -> Info {
        try leerConEntradas(zip, nombreArchivo: nombreArchivo).info
    }

    /// Como `leer`, devolviendo también las entradas ya
    /// infladas: instalar las volvía a inflar enteras
    /// (hasta 512 MiB otra copia en memoria, y descargar
    /// leía antes de instalar: tres infladas del mismo
    /// paquete en LiveContainer).
    private static func leerConEntradas(
        _ zip: Data, nombreArchivo: String?
    ) throws -> (info: Info,
                 entradas: [(nombre: String, datos: Data)]) {
        // Total descomprimido antes de inflar: el tope de
        // instalar (512 MiB) se miraba después de cargar
        // todas las entradas en memoria dos veces.
        guard ModKits.totalDescomprimidoEnZip(
                zip, maximo: 512 << 20, maximoEntradas: 20000),
              let entradas = try? ZipPnc.leer(
                  zip, maximoTotal: 512 << 20,
                  maximoEntradas: 20000) else {
            throw Rechazo.noEsCompanion
        }
        var packageJson: String?
        var manifiesto: String?
        var clavesVistas: Set<String> = []
        var clavesCarpeta: Set<String> = []
        // r136 (05-3): hasta 20.000 entradas; sin reserva los
        // conjuntos rehasheaban al crecer en cada validación.
        // r180 (05-8): reservaban las 20.000 entradas
        // aunque solo entren claves distintas.
        // r201 (05-9): min(entradas.count, 8192) se
        // recalculaba en las cuatro reservas de
        // conjuntos por paquete leido; una vez.
        let reservaEntradas = min(entradas.count, 8192)
        clavesVistas.reserveCapacity(reservaEntradas)
        clavesCarpeta.reserveCapacity(reservaEntradas)
        // Ancestros de lo ya visto (r107, 05-3):
        // «dualscreen» archivo junto a
        // «dualscreen/manifest.json», o «a» junto a
        // «a/b», pasaban la validación (las claves
        // eran por ruta exacta) y morían al extraer
        // con el error genérico del sistema.
        // Huellas, no las cadenas prefijo: retenerlas
        // todas con 20.000 entradas de 64 componentes
        // inflaba la validación como en
        // huellasRutaClave (r95), de donde sale el
        // SHA-256 truncado a 64 bits.
        var clavesAncestro: Set<UInt64> = []
        clavesAncestro.reserveCapacity(reservaEntradas) // r180 (05-8), r201 (05-9)
        func huellaDe(_ clave: String) -> UInt64 {
            // r154 (05-1): Data(clave.utf8) copiaba la clave
            // entera por entrada (20.000) solo para hashearla;
            // y ancestrosDe copiaba cada componente a Data,
            // con otro Data([0x2F]) por componente. Mismos
            // bytes hasheados, sin copias (como sha256HexLineas).
            var contexto = SHA256()
            if clave.utf8.withContiguousStorageIfAvailable({
                contexto.update(bufferPointer:
                    UnsafeRawBufferPointer($0))
            }) == nil {
                contexto.update(data: Data(clave.utf8))
            }
            var huella: UInt64 = 0
            for byte in contexto.finalize().prefix(8) {
                huella = huella << 8 | UInt64(byte)
            }
            return huella
        }
        // r149 (05-4): solo huellas, sin construir cada
        // prefijo ancestro como String (copiarlo, retenerlo
        // y hashearlo en clavesVistas por entrada era
        // cuadrático en la profundidad: 20.000 entradas de
        // 64 componentes con prefijos largos). La dirección
        // contraria ya comparaba por huella truncada a 64
        // bits (clavesAncestro); ahora esta también, con el
        // mismo riesgo de colisión ya aceptado allí: una
        // colisión rechazaría un paquete válido como
        // archivo y carpeta a la vez.
        func ancestrosDe(_ clave: String) -> [UInt64] {
            // r152 (05-5): split materialised every component
            // and Data(parte.utf8) copied it again, after a
            // reduce pass just to reserve (20.000 entradas de
            // hasta 64 componentes). One byte pass: components
            // are the runs between barras, empty ones skipped
            // as split did, and the last run is not an
            // ancestor. Same prefixes hashed, same huellas.
            var salida: [UInt64] = []
            salida.reserveCapacity(8)
            // r173 (05-1): Array(utf8) copiaba la clave
            // entera por entrada (20.000, hasta 1 KiB);
            // sobre el almacenamiento contiguo, mismas
            // huellas.
            var clave = clave
            return clave.withUTF8 { bytes in
            var contexto = SHA256()
            var primero = true
            var inicio = 0
            var i = 0
            // Último byte que no es barra: un componente es
            // ancestro si termina en o antes de él (queda otro
            // componente no vacío detrás, el que split
            // dropLast conserva fuera).
            let ultimoUtil = bytes.lastIndex(where: { $0 != 0x2F }) ?? -1
            // r201 (05-8): bytes.count se releia en
            // la condicion y en cada vuelta del
            // bucle por byte (20.000 entradas de
            // hasta 1 KiB); una vez.
            let cuentaBytes = bytes.count
            while i <= cuentaBytes {
                if i == cuentaBytes || bytes[i] == 0x2F {
                    let esUltimo = i > ultimoUtil
                    if i > inicio, !esUltimo {
                        // r154 (05-1): sin Data por componente
                        // ni por barra; la barra es el byte
                        // que precede al componente en bytes.
                        contexto.update(bufferPointer:
                            UnsafeRawBufferPointer(
                                UnsafeBufferPointer(
                                    rebasing: bytes[
                                        (primero ? inicio
                                         : inicio - 1)..<i])))
                        primero = false
                        var copia = contexto
                        var huella: UInt64 = 0
                        for byte in copia.finalize().prefix(8) {
                            huella = huella << 8 | UInt64(byte)
                        }
                        salida.append(huella)
                    }
                    inicio = i + 1
                }
                i += 1
            }
            return salida
            }
        }
        // r152 (05-3): la clave de duplicados pasaba por cinco
        // transformaciones enteras por entrada (reemplazar
        // barras, split, join, folding, precompuesta: 20.000
        // entradas de hasta 1 KiB). Una clave ASCII sin barra
        // invertida ni componentes vacíos solo cambia por la
        // caja ASCII: folding caseInsensitive y la forma
        // precompuesta son la identidad sobre el resto. La
        // barra final de carpeta la quitaba el split/join.
        func claveDe(_ nombre: String) -> String {
            // r165 (05-4): Array(utf8) copiaba el
            // nombre por entrada (20.000) aunque la
            // clave saliera el propio nombre (r161);
            // se juzga sobre la vista y los bytes
            // solo se materializan si hay que plegar
            // mayúsculas o quitar la barra final.
            // Misma clave y mismo repliegue.
            var resto = nombre.utf8[...]
            var cambiada = resto.last == 0x2F
            if cambiada { resto = resto.dropLast() }
            var anteriorBarra = true
            var hayMayuscula = false
            var repliegue = resto.last == 0x2F
            for byte in resto {
                guard byte < 0x80, byte != 0x5C,
                      !(byte == 0x2F && anteriorBarra)
                else {
                    repliegue = true
                    break
                }
                anteriorBarra = byte == 0x2F
                if byte >= 65, byte <= 90 {
                    hayMayuscula = true
                }
            }
            if repliegue {
                return nombre
                    .replacingOccurrences(of: "\\", with: "/")
                    .split(separator: "/")
                    .joined(separator: "/")
                    .folding(options: [.caseInsensitive],
                             locale: nil)
                    .precomposedStringWithCanonicalMapping
            }
            if !cambiada, !hayMayuscula {
                return nombre // r161 (05-10)
            }
            var bytes = Array(resto)
            for i in bytes.indices
            where bytes[i] >= 65 && bytes[i] <= 90 {
                bytes[i] += 32
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        let huellaInstalled = huellaDe("installed.json")
        var huellasVistas: Set<UInt64> = []
        huellasVistas.reserveCapacity(reservaEntradas) // r180 (05-8), r201 (05-9)
        // Ruta imposible (megas o miles de componentes):
        // la clave de duplicados y la extracción la
        // transformaban/construían cuadrática y ningún
        // sistema de archivos la admite.
        // r152 (05-4): split dos veces por entrada (cuenta y
        // componentes) materializaba los componentes de las
        // 20.000 entradas. Una pasada por bytes: componentes
        // no vacíos como split, cada uno <=255 (r143: más
        // pasaba leer y solo moría al extraer) y <=64 en total.
        // r156 (05-10): utf8.count recorría el nombre entero
        // y el bucle de componentes lo recorría otra vez por
        // entrada (20.000 de hasta 1 KiB); la cuenta va en la
        // misma pasada, mismo veredicto.
        guard entradas.allSatisfy({ entrada in
            var componentes = 0
            var largo = 0
            var total = 0
            for byte in entrada.nombre.utf8 {
                total += 1
                if total > 1024 { return false }
                if byte == 0x2F {
                    if largo > 0 {
                        componentes += 1
                        if largo > 255 || componentes > 64 {
                            return false
                        }
                        largo = 0
                    }
                } else {
                    largo += 1
                }
            }
            if largo > 0 {
                componentes += 1
                if largo > 255 || componentes > 64 {
                    return false
                }
            }
            return true
        }) else {
            throw Rechazo.danado("trae una ruta imposible")
        }
        for entrada in entradas {
            // Carpeta contra archivo (r106, 05-9): las
            // entradas de carpeta no entraban en la clave
            // de duplicados y «dualscreen/manifest.json/»
            // junto al manifiesto (o «installed.json/»,
            // donde va la marca) solo fallaba al extraer,
            // con el error genérico del sistema.
            if entrada.nombre.hasSuffix("/") {
                let claveDir = claveDe(entrada.nombre) // r152 (05-3)
                let ancestrosDir = ancestrosDe(claveDir)
                if claveDir == "installed.json"
                    || ancestrosDir.contains(huellaInstalled)
                    || clavesVistas.contains(claveDir)
                    || ancestrosDir.contains(where: {
                        huellasVistas.contains($0)
                    }) {
                    throw Rechazo.danado(
                        "trae \(textoSeguroAcotado(entrada.nombre, maximo: 256)) como carpeta y como archivo")
                }
                clavesCarpeta.insert(claveDir)
                clavesAncestro.formUnion(ancestrosDir)
                continue
            }
            // Duplicada: la huella comprobada sería la de una
            // y la instalada la otra (la última al extraer).
            // También por mayúsculas, normalización Unicode
            // y barra invertida: al extraer son la misma ruta.
            // Con conjunto: recorrer las claves transformando
            // cada una era cuadrático con 20k entradas.
            // Componentes vacíos fuera de la clave: al
            // extraer, «dualscreen//manifest.json» cae sobre
            // «dualscreen/manifest.json» y pisaba el
            // manifiesto ya validado (otro juego, otro
            // módulo) sin salir como duplicada.
            // Plegado completo, no lowercased(): en APFS
            // «dualſcreen/manifest.json» y
            // «dualscreen/manifest.json» son la misma
            // ruta (ſ pliega a s; también ß→ss, ﬀ→ff y
            // K→k) y lowercased() los veía distintos, así
            // que la segunda entrada pisaba al extraer el
            // manifiesto ya validado (r53).
            // r199 (05-5): nombre de la entrada una
            // vez (clave, dos avisos, manifiesto y
            // UTF-8 lo releian por entrada, 20.000).
            let nombreEntrada = entrada.nombre
            let claveEntrada = claveDe(nombreEntrada) // r152 (05-3)
            let ancestrosEntrada = ancestrosDe(claveEntrada)
            let huellaEntrada = huellaDe(claveEntrada)
            guard !ancestrosEntrada.contains(huellaInstalled),
                  !ancestrosEntrada.contains(where: {
                      huellasVistas.contains($0)
                  }),
                  !clavesAncestro.contains(huellaEntrada)
            else {
                throw Rechazo.danado(
                    "trae \(textoSeguroAcotado(nombreEntrada, maximo: 256)) como archivo y como carpeta")
            }
            clavesAncestro.formUnion(ancestrosEntrada)
            guard clavesVistas.insert(claveEntrada).inserted,
                  !clavesCarpeta.contains(claveEntrada) else {
                throw Rechazo.danado(
                    "trae \(textoSeguroAcotado(nombreEntrada, maximo: 256)) dos veces")
            }
            huellasVistas.insert(huellaEntrada)
            if nombreEntrada == "package.json"
                || nombreEntrada == "dualscreen/manifest.json" {
                // El tope del original (CompanionFile
                // MAX_JSON, 64 MiB): el manifiesto más
                // grande de hoy pasa de 1 MiB (queda bajo
                // 2 MiB, dice su comentario) y con 1 MiB
                // esos companions legítimos se rechazaban
                // como enormes. Las entradas ya vienen
                // acotadas a 512 MiB en total.
                guard entrada.datos.count <= 64 << 20 else {
                    throw Rechazo.danado("\(nombreEntrada) es enorme")
                }
                // r143 (05-5): String(decoding:) reemplaza
                // los bytes no UTF-8 y el JSON saneado
                // validaba e instalaba; el runtime parsea el
                // archivo tal cual con nlohmann, que rechaza
                // UTF-8 inválido en cadenas, así que el
                // companion quedaba instalado y enseñado como
                // tal sin cargar nunca. UTF-8 de verdad o
                // paquete dañado, como lo ve el motor.
                guard let texto = String(
                    data: entrada.datos, encoding: .utf8)
                else {
                    throw Rechazo.danado(
                        "\(nombreEntrada) no es UTF-8 válido")
                }
                if nombreEntrada == "package.json" {
                    packageJson = texto
                } else {
                    manifiesto = texto
                }
            }
        }
        guard let packageJson, let manifiesto else {
            throw Rechazo.noEsCompanion
        }
        func tituloValido(_ texto: String?,
                          conPrefijo0x: Bool = false) -> String? {
            // trim() de Java, no .whitespaces: este dejaba
            // el salto final (el $ de la regex casa antes
            // de él y el titleID viajaba con «\n», otro
            // juego) y quitaba el NBSP que field() deja.
            // Tope antes de recortar (r91): un
            // title_id de megas con un espacio al
            // extremo se copiaba entero desde un JSON
            // de hasta 64 MiB para no ser hex16; el
            // relleno absurdo ya no nombra juego.
            guard let crudo = texto, crudo.utf8.prefix(129).count <= 128 // r164 (05-8)
            else { return nil }
            var t = ModKits.recortarJava(crudo)
            // Como CompanionFile.read: el «0x» solo se
            // quita del manifiesto; en package.json un
            // title_id con «0x» no nombra ningún juego y
            // aceptarlo instalaba un companion que el
            // runtime (que busca en el manifiesto) nunca
            // carga. El recorte es el de su field().
            if conPrefijo0x,
               t.hasPrefix("0x") || t.hasPrefix("0X") {
                t = String(t.dropFirst(2))
            }
            // Por bytes (r93): regex compilada por
            // title_id y por paquete candidato.
            return ModKits.esHexASCII(t, minimo: 16,
                                      maximo: 16)
                ? mayusculasASCII(t) : nil
        }
        // JSON de verdad para los campos: la regex cogía la
        // primera clave que apareciera, también dentro de
        // otro objeto o de una cadena, y el runtime lee otra.
        // sinClavesDuplicadas primero (r69): es el
        // lector con guarda de profundidad (256) y
        // objetoJSON parseaba antes sin ella un
        // package.json/manifiesto de hasta 64 MiB
        // con decenas de miles de «[[[[…».
        guard sinClavesDuplicadas(packageJson),
              sinClavesDuplicadas(manifiesto),
              let paqueteObj = objetoJSON(packageJson),
              let manifiestoObj = objetoJSON(manifiesto) else {
            throw Rechazo.danado("su package.json o su manifiesto "
                + "no es JSON válido o repite una clave")
        }
        let tituloPaquete = tituloValido(
            paqueteObj["title_id"] as? String)
        let tituloManifiesto = tituloValido(
            tituloEnManifiesto(manifiesto), conPrefijo0x: true)
        let tituloManifiestoEntero = tituloValido(
            manifiestoObj["title_id"] as? String,
            conPrefijo0x: true)
        // title_id presente pero no cadena válida
        // (r108, 05-3): con {"title_id":123,
        // "0100…":"x"} nadie rechazaba el tipo, se
        // instalaba por package.json para un juego
        // y el escaneo del motor leía tras la
        // siguiente comilla la clave hex como
        // título de otro. Discover lo salta si no
        // es cadena; aquí es paquete dañado.
        if manifiestoObj["title_id"] != nil,
           tituloManifiestoEntero == nil {
            throw Rechazo.danado(
                "el title_id de su manifiesto no es "
                + "un title ID válido")
        }
        if let entero = tituloManifiestoEntero,
           tituloManifiesto != entero {
            throw Rechazo.danado(
                "el title_id del manifiesto no está en sus "
                + "primeros 4 KiB, donde lo busca el runtime")
        }
        guard tituloPaquete != nil || tituloManifiesto != nil else {
            throw Rechazo.danado("no nombra ningún juego")
        }
        if let a = tituloPaquete, let b = tituloManifiesto, a != b {
            throw Rechazo.danado(
                "su package.json y su manifiesto nombran juegos distintos")
        }
        let titleID = tituloManifiesto ?? tituloPaquete ?? ""
        // Nombre de catálogo: <TITLEID>-<Nombre>-<versión>.dsmod.zip
        var paqueteArchivo: String?
        var versionArchivo: String?
        if let nombreArchivo,
           let nombre = analizarNombrePaquete(nombreArchivo),
           mayusculasASCII(nombre.titulo) == titleID {
            paqueteArchivo = nombre.paquete
            versionArchivo = nombre.version
        }
        // field() del original recorta el valor: una
        // versión con espacios alrededor es la misma.
        // Tope antes de recortar (r91), como el
        // title_id: una versión de megas con relleno
        // se copiaba entera; manda la del archivo.
        let version = (paqueteObj["version"] as? String)
            .flatMap {
                $0.utf8.prefix(129).count <= 128 // r164 (05-8)
                    ? ModKits.recortarJava($0) : nil
            }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? versionArchivo
        guard let version,
              ModKits.esVersionCompanion(version),
              !version.contains("..")
        else { throw Rechazo.danado("no nombra ninguna versión") }
        // La librería del módulo para Android: su SHA-256 tiene que
        // ser el del manifiesto, como en el original. En iOS no se
        // carga (ver cabecera), pero un paquete dañado se rechaza
        // igual antes de guardarlo.
        var traeModulo = false
        if let bloque = buscarModuloAndroid(manifiesto) {
            // Bloque acotado antes de `campo` (r86):
            // el manifiesto admite 64 MiB y un bloque
            // «android-arm64-v8a» de megas con miles
            // de «"path": "» sin cerrar hacía
            // retroceder la regex de `campo` por
            // cada intento al instalar un paquete
            // artesanal. El bloque real trae ruta y
            // huella; 1 MiB sobra.
            guard bloque.utf8.prefix((1 << 20) + 1).count <= 1 << 20 else { // r164 (05-8)
                throw Rechazo.danado(
                    "su módulo Android no nombra ruta y huella")
            }
            traeModulo = true
            // field() recorta ruta y huella: con salto
            // final la regex $ casaba y la comparación
            // de huella fallaba contra la suya.
            guard let ruta = campo(bloque, "path"),
                  let quiere = campo(bloque, "sha256")
            else {
                throw Rechazo.danado(
                    "su módulo Android no nombra ruta y huella")
            }
            // r163 (05-7): ruta.count segmentaba la ruta
            // entera (bloque de hasta 1 MiB) para juzgar
            // <= 512 y el split se hacía dos veces (aquí
            // para «..» y abajo para normalizar). Los
            // primeros 513 grafemas y un solo split,
            // mismo veredicto.
            // r167 (05-1): el split materializaba los
            // componentes de una ruta de hasta 1 MiB
            // antes de juzgar el tope 512 que la
            // rechaza; la guarda de largo primero y
            // el split solo si puede casar, mismo
            // veredicto.
            guard ruta.prefix(513).count <= 512,
                  !ruta.hasPrefix("/"), !ruta.contains("\\"),
                  ModKits.esHexASCII(quiere, minimo: 64,
                                     maximo: 64)
            else {
                throw Rechazo.danado(
                    "su módulo Android no nombra ruta y huella")
            }
            let componentesRuta = ruta.split(separator: "/")
            guard !componentesRuta.contains("..") else {
                throw Rechazo.danado(
                    "su módulo Android no nombra ruta y huella")
            }
            // Solo se hashea el módulo: hashear todas las
            // entradas (hasta 512 MiB) en cada lectura era
            // trabajo y memoria sin uso.
            // r144 (05-8): la ruta se buscaba exacta, así
            // que «./lib.so», «a//lib.so», «a/./lib.so» o
            // otra caja que la entrada —la misma ruta al
            // extraer y para el runtime en APFS— salía
            // como «falta» con el módulo presente y su
            // huella buena. Se normaliza como la clave de
            // duplicados (sin vacíos ni «.», plegada); el
            // «..» ya se rechazó arriba.
            // r184 (05-9): filter+joined reconstruia la
            // ruta tambien sin componentes vacios ni «.»,
            // donde el unido es la propia ruta.
            // r201 (05-10): !ruta.hasPrefix("/") ya
            // lo garantiza la guarda de arriba; se
            // rejuzgaba para la ruta normal.
            let rutaNormal = !componentesRuta.contains(".")
                    && !ruta.hasSuffix("/")
                    && !ruta.contains("//")
                ? ruta
                : componentesRuta // r163 (05-7)
                    .filter { $0 != "." }
                    .joined(separator: "/")
            // r153 (05-2): claveRuta pasaba por cinco
            // transformaciones enteras por entrada (hasta
            // 20.000) y la búsqueda exacta reconstruía
            // «dualscreen/»+ruta por entrada. Una ruta
            // ASCII sin barra invertida, sin componentes
            // vacíos ni «.» solo cambia por la caja ASCII
            // (folding y precompuesta son la identidad
            // sobre el resto; la barra final la quitaba
            // el split/join); cualquier otra forma cae a
            // la transformación original intacta.
            func claveRuta(_ nombre: String) -> String {
                // r165 (05-5): Array(utf8) copiaba la
                // ruta por entrada (20.000) aunque la
                // clave saliera el propio nombre
                // (r161); se juzga sobre la vista y
                // los bytes solo se materializan si
                // hay que plegar o quitar la barra
                // final. Misma clave y mismo repliegue.
                var resto = nombre.utf8[...]
                var cambiada = resto.last == 0x2F // r161 (05-10)
                if cambiada { resto = resto.dropLast() }
                var anteriorBarra = true
                var inicioComponente = 0
                var primerByteComponente: UInt8 = 0
                var hayMayuscula = false
                var repliegue = resto.last == 0x2F
                var total = 0
                for byte in resto {
                    if total == inicioComponente {
                        primerByteComponente = byte
                    }
                    guard byte < 0x80, byte != 0x5C,
                          !(byte == 0x2F && anteriorBarra),
                          !(byte == 0x2F
                            && total - inicioComponente == 1
                            && primerByteComponente == 0x2E)
                    else {
                        repliegue = true
                        break
                    }
                    if byte == 0x2F {
                        inicioComponente = total + 1
                    }
                    anteriorBarra = byte == 0x2F
                    if byte >= 65, byte <= 90 {
                        hayMayuscula = true
                    }
                    total += 1
                }
                if repliegue
                    || (total - inicioComponente == 1
                        && primerByteComponente == 0x2E) {
                    return nombre
                        .replacingOccurrences(
                            of: "\\", with: "/")
                        .split(separator: "/")
                        .filter { $0 != "." }
                        .joined(separator: "/")
                        .folding(
                            options: [.caseInsensitive],
                            locale: nil)
                        .precomposedStringWithCanonicalMapping
                }
                if !cambiada, !hayMayuscula {
                    return nombre // r161 (05-10)
                }
                var bytes = Array(resto)
                for i in bytes.indices
                where bytes[i] >= 65 && bytes[i] <= 90 {
                    bytes[i] += 32
                }
                return String(decoding: bytes, as: UTF8.self)
            }
            let claveModulo = claveRuta(
                "dualscreen/" + rutaNormal)
            let nombreExacto = "dualscreen/" + ruta
            guard let entradaModulo = entradas.first(where: {
                      $0.nombre == nombreExacto
                  }) ?? entradas.first(where: {
                      claveRuta($0.nombre) == claveModulo
                  }) else {
                throw Rechazo.danado(
                    "falta \(textoSeguroAcotado(ruta, maximo: 256))")
            }
            let tiene = ModKits.sha256Hex(entradaModulo.datos)
            // r163 (05-8): lowercased() copiaba ambas
            // huellas; «tiene» ya es hex en minúsculas
            // (hexMinusculas) y «quiere» es hex64 ASCII
            // validado, así que basta plegar su caja.
            guard tiene.utf8.elementsEqual(
                quiere.utf8.lazy.map {
                    $0 >= 65 && $0 <= 70 ? $0 + 32 : $0
                }) else {
                throw Rechazo.danado(
                    "\(textoSeguroAcotado(ruta, maximo: 256)) no coincide con su huella")
            }
        }
        // format del manifiesto (r109, 05-2): Discover
        // salta todo paquete cuyo format no sea el
        // entero 1, y aquí se instalaba y se enseñaba
        // instalado sin cargar nunca.
        if let formato = manifiestoObj["format"] {
            let numero = formato as? NSNumber
            // r173 (05-5): array literal y
            // String(cString:) por paquete leído, como
            // numeroJSON ya evitaba (r164); el tipo es
            // un byte y su NUL, mismo veredicto.
            // r199 (05-6): objCType se pedia cinco
            // veces por paquete leido; una vez.
            let tipoNumero = numero?.objCType
            // r203 (05-8): tipoNumero[0] se leia en
            // los cuatro juicios de tipo por paquete;
            // una vez, mismo veredicto.
            let primerTipo = tipoNumero?[0]
            guard let numero, let tipoNumero,
                  tipoNumero[1] == 0,
                  primerTipo != 99
                    && primerTipo != 66
                    && primerTipo != 100
                    && primerTipo != 102,
                  numero.int64Value == 1 else {
                throw Rechazo.danado(
                    "su manifiesto trae un format que "
                    + "esta versión no carga")
            }
        }
        let minimo = max(
            numeroJSON(paqueteObj, "min_runtime"),
            numeroJSON(manifiestoObj, "min_runtime"))
        // r262 (05-1): name ausente/vacío/solo
        // invisibles salía en blanco en el aviso y
        // la confirmación (paqueteArchivo ?? nombre),
        // gemelo del instalado de r256 (05-1). Sin
        // nombre visible manda el del archivo o el
        // DualScreen-<title ID> de nombrePaquete.
        let nombreInfo = ModsYTrucosAplicados
            .nombreVisibleSeguro(textoAcotado(
                paqueteObj["name"] as? String ?? "",
                maximo: 128))
        return (Info(titleID: titleID, version: version,
                    nombre: enBlancoVisible(nombreInfo)
                        ? (paqueteArchivo
                           ?? "DualScreen-\(titleID)")
                        : nombreInfo,
                    paqueteArchivo: paqueteArchivo,
                    runtimeMinimo: minimo,
                    traeModuloAndroid: traeModulo), entradas)
    }

    /// Qué haría instalarlo para este juego, o el rechazo.
    static func decidir(_ info: Info, para titleID: String) throws {
        // Hex16 real (r91): info.titleID es hex16 y
        // un titleID guardado de megas se copiaba
        // entero para rechazar igual.
        // r163 (05-9): utf8.count recorría un titleID
        // guardado de megas entero para juzgar == 16;
        // los primeros 17 bytes bastan.
        guard titleID.utf8.prefix(17).count == 16,
              info.titleID == mayusculasASCII(titleID) else {
            throw Rechazo.otroJuego(info.titleID)
        }
        guard info.runtimeMinimo <= versionRuntime else {
            throw Rechazo.necesitaAppNueva(info.runtimeMinimo)
        }
    }

    /// El title_id donde lo busca el runtime
    /// (rt_scan_root: fread de 4095 BYTES y strstr). Cortar
    /// a 4095 caracteres aceptaba un manifiesto con
    /// multibyte antes del title_id que el runtime no ve:
    /// se instalaba como de este juego y nunca cargaba, y
    /// «instalado»/quitar lo veían donde el motor no.
    private static func tituloEnManifiesto(_ texto: String)
        -> String? {
        // r172 (05-6): Data + String + Array en campo
        // copiaban tres veces los 4.095 bytes; el trozo
        // contiguo basta (un escalar partido en el corte
        // no puede cerrar el valor, como antes).
        var texto = texto
        return texto.withUTF8 { bytes in
            campoBytes(UnsafeBufferPointer(
                start: bytes.baseAddress,
                count: min(4095, bytes.count)), "title_id")
        }
    }

    /// ¿El manifiesto instalado nombra este juego, como
    /// lo reconoce el escaneo del original
    /// (`CompanionSection.manifestTitle`: primera
    /// «"title_id"», siguiente comilla, blancos de Java,
    /// «0x»/«0X» opcional y hasta 16 dígitos hex leídos
    /// como número)? Comparar el texto en mayúsculas
    /// dejaba invisible —sin «instalado», sin quitar y
    /// sin freno de bajada de versión— un companion cuyo
    /// manifiesto trae «0x0100…» (que instalar acepta) o
    /// 15 dígitos con el cero inicial omitido, y en
    /// cambio contaba como de este juego, y quitar lo
    /// borraba, uno con ligadura «ﬀ» que al subir a
    /// mayúsculas fabricaba el title ID (r53).
    private static func tituloManifiestoEs(
        _ texto: String, titleID: String) -> Bool {
        guard let quiere = UInt64(titleID, radix: 16),
              quiere != 0,
              let clave = texto.range(of: "\"title_id\"")
        else { return false }
        let resto = texto[clave.upperBound...]
        guard let comilla = resto.firstIndex(of: "\"")
        else { return false }
        // r154 (05-2): Array(unicodeScalars) materializaba
        // el resto del manifiesto (hasta 4.095 bytes) por
        // candidata del escaneo de la raíz (hasta 4.096),
        // para saltar blancos y leer hasta 16 dígitos, todos
        // ASCII: un byte >= 0x80 no es blanco ni dígito, como
        // su escalar tampoco. Por bytes, mismo veredicto.
        // Blancos alcanzables en el original: lee los
        // bytes como ISO-8859-1, así que un espacio em
        // (U+2003 en UTF-8) allí es «â€ƒ» y para la
        // lectura; aquí se saltaba y casaba (r56).
        // r172 (05-1): Array copiaba el resto entero del
        // manifiesto (hasta 4.095 bytes por candidata del
        // escaneo) para saltar blancos y leer 18 bytes;
        // iterador y cabeza acotada, mismo veredicto.
        var iterador = resto[resto.index(after: comilla)...]
            .utf8.makeIterator()
        var actual = iterador.next()
        while let byte = actual,
              byte == 0x09 || byte == 0x0A || byte == 0x0B
                || byte == 0x0C || byte == 0x0D
                || (0x1C...0x20).contains(byte) {
            actual = iterador.next()
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(18)
        while bytes.count < 18, let byte = actual {
            bytes.append(byte)
            actual = iterador.next()
        }
        var inicio = 0
        // r204 (05-8): bytes[inicio + 1] se reindexaba
        // en los dos juicios del prefijo 0x por
        // candidata; el segundo byte, una vez tras
        // la cota (inicio es 0 aqui), mismo veredicto.
        if bytes.count >= 2, bytes[0] == 0x30,
           bytes[1] == 0x78 || bytes[1] == 0x58 {
            inicio += 2
        }
        func digito(_ byte: UInt8) -> UInt64? {
            switch byte {
            case 0x30...0x39: return UInt64(byte - 0x30)
            case 0x41...0x46: return UInt64(byte - 0x41 + 10)
            case 0x61...0x66: return UInt64(byte - 0x61 + 10)
            // Sin ancho completo ni otros Nd: en
            // ISO-8859-1 esos dígitos no existen y
            // Character.digit nunca los ve (r56).
            default: return nil
            }
        }
        var valor: UInt64 = 0
        var digitos = 0
        while digitos < 16, inicio + digitos < bytes.count,
              let d = digito(bytes[inicio + digitos]) {
            valor = valor * 16 + d
            digitos += 1
        }
        return digitos > 0 && valor == quiere
    }

    /// Busca «"clave"» y devuelve el índice tras
    /// «:» y los blancos Java, como el principio
    /// de las regex de campo/numero (r93: se
    /// compilaba una por llamada y por paquete
    /// candidato al escanear instalados). Prueba
    /// cada aparición en orden, como firstMatch.
    private static func trasClave(
        _ bytes: UnsafeBufferPointer<UInt8>,
        buscado: [UInt8],
        desde: Int) -> (siguiente: Int, valor: Int)? {
        // r155 (05-8): «buscado» se reconstruía (concatenar
        // y copiar a Array) en cada reintento de campo/
        // numero —un bloque artesanal con miles de
        // apariciones sin valor lo pagaba miles de veces—.
        // Una vez por llamada, en el llamador.
        // r200 (05-5): buscado.count/bytes.count se
        // releian por byte del bloque (hasta 1 MiB)
        // en la guarda, el bucle, el rango y j.
        let cuentaBuscado = buscado.count
        let cuentaBytes = bytes.count
        guard cuentaBytes >= cuentaBuscado else {
            return nil
        }
        var i = desde
        while i + cuentaBuscado <= cuentaBytes {
            // r153 (05-3): Array(...) asignaba una copia
            // por cada comilla del bloque (hasta 1 MiB)
            // solo para comparar con la clave buscada.
            if bytes[i] == 34,
               bytes[i..<(i + cuentaBuscado)]
                   .elementsEqual(buscado) {
                var j = i + cuentaBuscado
                // r172 (05-5): el array literal de blancos
                // se construía por byte blanco del bloque.
                func esBlanco(_ byte: UInt8) -> Bool {
                    byte == 0x20 || byte == 0x09
                        || byte == 0x0A || byte == 0x0B
                        || byte == 0x0C || byte == 0x0D
                }
                while j < cuentaBytes, esBlanco(bytes[j]) {
                    j += 1
                }
                if j < cuentaBytes, bytes[j] == 58 {
                    j += 1
                    while j < cuentaBytes,
                          esBlanco(bytes[j]) {
                        j += 1
                    }
                    return (i + 1, j)
                }
            }
            i += 1
        }
        return nil
    }

    private static func campo(_ json: String, _ clave: String) -> String? {
        // r172 (05-5): Array(utf8) copiaba el bloque entero
        // (hasta 1 MiB, prefijo de 256 KiB) por campo; sobre
        // el almacenamiento contiguo, mismo valor.
        var json = json
        return json.withUTF8 { campoBytes($0, clave) }
    }

    private static func campoBytes(
        _ bytes: UnsafeBufferPointer<UInt8>,
        _ clave: String) -> String? {
        // \s de Java ([ \t\n\x0B\f\r]), no el de ICU:
        // con NBSP entre clave y «:» campo() encontraba
        // un title_id que field() del original no ve y
        // el paquete se rechazaba por nombrar otro juego
        // (o entraba sin title en package.json) (r53).
        // Valor: "((?:[^"\\]|\\.)*)" — el «.» de ICU
        // no casa terminadores de línea tras la barra.
        let buscado = Array(("\"" + clave + "\"").utf8) // r155 (05-8)
        var desde = 0
        // r146 (05-10): un valor sin cerrar con apariciones
        // internas de la clave sin comilla final
        // re-escaneaba hasta el final desde cada aparición:
        // O(n^2) sobre bloques de hasta 1 MiB. Presupuesto
        // total de escaneo de valores; agotado, el campo se
        // trata como ausente. Un JSON legítimo no necesita
        // re-escanear más de unas pocas veces su tamaño.
        // r202 (05-8): bytes.count se releia en el
        // presupuesto, la guarda del valor y cada
        // vuelta y escape del escaneo (hasta 1 MiB);
        // una vez, mismo valor.
        let cuentaBytes = bytes.count
        var presupuesto = max(1_048_576, cuentaBytes * 4)
        while let hallazgo = trasClave(bytes, buscado: buscado,
                                       desde: desde) {
            desde = hallazgo.siguiente
            var i = hallazgo.valor
            guard i < cuentaBytes, bytes[i] == 34 // r202 (05-8)
            else { continue }
            i += 1
            let inicioValor = i
            var unidadesUTF16 = 0
            var finValor: Int? = nil
            while i < cuentaBytes { // r202 (05-8)
                presupuesto -= 1
                if presupuesto < 0 { return nil }
                let b = bytes[i]
                if b == 34 {
                    finValor = i
                    break
                }
                if b == 92 {
                    // \\. : el siguiente escalar no
                    // puede ser terminador de línea.
                    guard i + 1 < cuentaBytes else { break } // r202 (05-8)
                    let siguiente = bytes[i + 1]
                    if siguiente == 0x0A || siguiente == 0x0D {
                        break
                    }
                    // U+0085/U+2028/U+2029 en UTF-8.
                    if siguiente == 0xC2, i + 2 < cuentaBytes, // r202 (05-8)
                       bytes[i + 2] == 0x85 { break }
                    if siguiente == 0xE2, i + 3 < cuentaBytes, // r202 (05-8)
                       bytes[i + 2] == 0x80,
                       bytes[i + 3] == 0xA8
                           || bytes[i + 3] == 0xA9 {
                        break
                    }
                    // La pareja entera: la comilla
                    // escapada no cierra el valor.
                    unidadesUTF16 += 1
                    i += 1
                    let escapado = bytes[i]
                    unidadesUTF16 += escapado >= 0xF0 ? 2 : 1
                    i += escapado < 0x80 ? 1
                        : escapado < 0xE0 ? 2
                        : escapado < 0xF0 ? 3 : 4
                    continue
                }
                // Unidades UTF-16 del escalar que
                // empieza aquí (continuaciones no
                // cuentan; el plano astral, dos).
                if b < 0x80 || (0xC0...0xEF).contains(b) {
                    unidadesUTF16 += 1
                } else if b >= 0xF0 {
                    unidadesUTF16 += 2
                }
                i += 1
            }
            guard let fin = finValor else { continue }
            // Valor enorme (package.json admite 64 MiB): se
            // copiaba entero y se transformaba tres veces
            // para campos que luego se acotan a ≤128 o se
            // validan cortos (versión/ruta/huella/title ID).
            // Pasado el tope, solo el nombre conserva su
            // principio; lo demás no puede validar igual.
            var corte = fin
            if unidadesUTF16 > 8192 {
                guard clave == "name" else { return nil }
                // 8.192 unidades UTF-16 sin partir un
                // par surrogate, como el rango de la
                // regex y su repliegue a 8.191.
                var unidades = 0
                var j = inicioValor
                while j < fin {
                    let b = bytes[j]
                    let suma = b < 0x80
                        || (0xC0...0xEF).contains(b) ? 1
                        : b >= 0xF0 ? 2 : 0
                    if unidades + suma > 8192 { break }
                    unidades += suma
                    j += 1
                }
                corte = j
            }
            let crudo = String(
                decoding: bytes[inicioValor..<corte],
                as: UTF8.self)
            // r142 (05-9): tres replacingOccurrences
            // recorrían y copiaban el valor entero
            // aunque no trajera ni una barra.
            let valorCrudo = crudo.contains("\\")
                ? crudo
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\/", with: "/")
                    .replacingOccurrences(of: "\\\\", with: "\\")
                : crudo
            let valor = ModKits.recortarJava(valorCrudo)
            return valor.isEmpty ? nil : valor
        }
        return nil
    }

    /// Sin nada visible: blancos y los que se
    /// pintan en blanco sin serlo (U+2800/
    /// U+FFFC, KitsPnk r120; r265 (05-3): el
    /// juicio de r256/r262 solo recortaba
    /// blancos y un nombre/version de solo
    /// eso salia en blanco igual).
    private static func enBlancoVisible(
        _ texto: String) -> Bool {
        texto.unicodeScalars.allSatisfy({
            CharacterSet.whitespaces.contains($0)
                || $0.value == 0x2800
                || $0.value == 0xFFFC
        })
    }

    /// Los primeros bytes de un JSON instalado, sin cargar
    /// el archivo entero: un manifiesto/package enorme en
    /// packs/peanuts (puesto a mano o dañado) se cargaba
    /// entero en cada consulta de «instalado».
    private static func textoPrefijo(_ url: URL,
                                     maximo: Int = 8192) -> String? {
        // Solo regular y sin bloquear (r114, 05-10): se
        // juzgaba regular y luego se abría por nombre, así
        // que un FIFO cambiado entre el juicio y la apertura
        // colgaba cada consulta de «instalado» en
        // packs/peanuts (visible). lectorRegular abre
        // O_NONBLOCK y juzga el descriptor abierto.
        guard let lector = ModKits.lectorRegular(url),
              let datos = try? lector.read(upToCount: maximo)
        else { return nil }
        try? lector.close()
        return String(decoding: datos, as: UTF8.self)
    }

    private static func numero(_ json: String, _ clave: String) -> Int {
        // Como campo: \s y \b de Java son ASCII; en
        // ICU «123é» no tiene boundary tras el 3 y el
        // min_runtime salía 0 donde number() lee 123.
        // «([0-9]{1,9})(?![0-9A-Za-z_])» por bytes
        // (r93): una racha de 10+ dígitos no casa en
        // esa aparición, como el backtracking.
        // r174 (05-1): Array(utf8) copiaba el JSON
        // entero, como campo antes de r172; sobre el
        // almacenamiento contiguo, mismo valor.
        var json = json
        return json.withUTF8 { bytes in
        let buscado = Array(("\"" + clave + "\"").utf8) // r155 (05-8)
        // r202 (05-9): bytes.count y bytes[i] se
        // releian por digito (juicio y resta) y la
        // cuenta otra vez en la frontera; una vez
        // cada uno, mismo numero.
        let cuentaBytes = bytes.count
        var desde = 0
        while let hallazgo = trasClave(bytes, buscado: buscado,
                                       desde: desde) {
            desde = hallazgo.siguiente
            var i = hallazgo.valor
            var valor = 0
            var digitos = 0
            while i < cuentaBytes {
                let byteDigito = bytes[i]
                guard (48...57).contains(byteDigito)
                else { break }
                if digitos < 9 {
                    valor = valor * 10
                        + Int(byteDigito - 48)
                }
                digitos += 1
                i += 1
            }
            guard digitos >= 1, digitos <= 9 else {
                continue
            }
            if i < cuentaBytes { // r202 (05-9)
                let b = bytes[i]
                if (48...57).contains(b)
                    || (65...90).contains(b)
                    || (97...122).contains(b) || b == 95 {
                    continue
                }
            }
            return valor
        }
        return 0
        }
    }

    private static func objetoJSON(_ texto: String)
        -> [String: Any]? {
        // BOM de editor de Windows fuera: field() del
        // original lo atraviesa y JSONSerialization no.
        var limpio = texto.hasPrefix("\u{FEFF}")
            ? String(texto.dropFirst()) : texto
        // r172 (05-4): Data(utf8) copiaba el JSON entero
        // (hasta 64 MiB, dos veces por paquete); sin copia
        // mientras limpio vive en la llamada, mismo objeto.
        return limpio.withUTF8 { bytes in
            guard let base = bytes.baseAddress,
                  !bytes.isEmpty else {
                return (try? JSONSerialization.jsonObject(
                    with: Data())) as? [String: Any]
            }
            let datos = Data(
                bytesNoCopy: UnsafeMutableRawPointer(
                    mutating: base),
                count: bytes.count, deallocator: .none)
            return (try? JSONSerialization.jsonObject(
                with: datos)) as? [String: Any]
        }
    }


    /// Sin claves repetidas en ningún objeto: el
    /// original lee con `field()`/`number()` (la
    /// PRIMERA aparición, también anidada) y aquí
    /// JSONSerialization se queda con la ÚLTIMA, así
    /// que un package.json con «version» dos veces
    /// («9.0» y luego «1.0») se instalaba como 1.0 y
    /// «instalado» (campo, la primera) leía 9.0: la
    /// 2.0 legítima se rechazaba por bajada. Igual
    /// min_runtime (999 y luego 1: entraba en una app
    /// que no lo sostiene) y el bloque del módulo.
    /// JSON válido de verdad no repite claves (r54).
    private static func sinClavesDuplicadas(
        _ texto: String) -> Bool {
        // Por bytes UTF-8 y sin construir los valores
        // cadena (r85): Array(unicodeScalars) de un
        // package.json/manifiesto de 64 MiB eran ~256 MiB
        // y cadena() construía además cada valor entero
        // (una cadena de decenas de MiB se copiaba para
        // tirarla), en LiveContainer antes de parsear.
        // Solo las claves se decodifican, que son las que
        // se comparan; el resto se recorre validando
        // escapes y pares surrogate como antes.
        // r172 (05-3): Array(utf8) copiaba el JSON entero
        // (hasta 64 MiB, dos veces por paquete) para
        // recorrerlo; sobre el almacenamiento contiguo.
        var texto = texto
        return texto.withUTF8 { bytes in
        var i = 0
        func blanco() {
            while i < bytes.count,
                  bytes[i] == 0x20 || bytes[i] == 0x09
                    || bytes[i] == 0x0A
                    || bytes[i] == 0x0D { i += 1 }
        }
        func cadena(devolver: Bool) -> String? {
            guard i < bytes.count,
                  bytes[i] == 0x22 else { return nil }
            i += 1
            var salida = String.UnicodeScalarView()
            while i < bytes.count {
                let v = bytes[i]
                i += 1
                if v == 0x22 {
                    return devolver ? String(salida) : ""
                }
                if v != 0x5C {
                    if v < 0x80 {
                        if devolver {
                            salida.append(UnicodeScalar(v))
                        }
                        continue
                    }
                    // Secuencia multibyte del texto ya
                    // válido: se salta entera y solo se
                    // decodifica si es clave.
                    var valor: UInt32
                    var extra: Int
                    switch v {
                    case 0xC0...0xDF:
                        valor = UInt32(v & 0x1F); extra = 1
                    case 0xE0...0xEF:
                        valor = UInt32(v & 0x0F); extra = 2
                    default:
                        valor = UInt32(v & 0x07); extra = 3
                    }
                    for _ in 0..<extra {
                        guard i < bytes.count,
                              bytes[i] >= 0x80 && bytes[i] <= 0xBF
                        else { return nil }
                        valor = valor << 6
                            | UInt32(bytes[i] & 0x3F)
                        i += 1
                    }
                    if devolver {
                        guard let escalar =
                                UnicodeScalar(valor)
                        else { return nil }
                        salida.append(escalar)
                    }
                    continue
                }
                guard i < bytes.count else { return nil }
                let e = bytes[i]
                i += 1
                switch e {
                case 0x22: if devolver { salida.append("\"") }
                case 0x5C: if devolver { salida.append("\\") }
                case 0x2F: if devolver { salida.append("/") }
                case 0x62: if devolver { salida.append("\u{08}") }
                case 0x66: if devolver { salida.append("\u{0C}") }
                case 0x6E: if devolver { salida.append("\n") }
                case 0x72: if devolver { salida.append("\r") }
                case 0x74: if devolver { salida.append("\t") }
                case 0x75:
                    func hex4() -> UInt32? {
                        guard i + 4 <= bytes.count
                        else { return nil }
                        var valor: UInt32 = 0
                        for k in 0..<4 {
                            let d = bytes[i + k]
                            let digito: UInt32
                            switch d {
                            case 0x30...0x39:
                                digito = UInt32(d - 0x30)
                            case 0x41...0x46:
                                digito = UInt32(d - 0x41 + 10)
                            case 0x61...0x66:
                                digito = UInt32(d - 0x61 + 10)
                            default: return nil
                            }
                            valor = valor * 16 + digito
                        }
                        i += 4
                        return valor
                    }
                    guard var valor = hex4() else { return nil }
                    if (0xD800...0xDBFF).contains(valor),
                       i + 1 < bytes.count,
                       bytes[i] == 0x5C,
                       bytes[i + 1] == 0x75 {
                        i += 2
                        guard let bajo = hex4(),
                              (0xDC00...0xDFFF).contains(bajo)
                        else { return nil }
                        valor = 0x10000
                            + ((valor - 0xD800) << 10)
                            + (bajo - 0xDC00)
                    }
                    guard let escalar = UnicodeScalar(valor)
                    else { return nil }
                    if devolver { salida.append(escalar) }
                default: return nil
                }
            }
            return nil
        }
        func valor(_ profundidad: Int) -> Bool {
            guard profundidad <= 256 else { return false }
            blanco()
            guard i < bytes.count else { return false }
            switch bytes[i] {
            case 0x7B:  // {
                i += 1
                blanco()
                if i < bytes.count,
                   bytes[i] == 0x7D {
                    i += 1
                    return true
                }
                var claves: Set<String> = []
                while true {
                    blanco()
                    guard let clave = cadena(devolver: true),
                          claves.insert(clave).inserted
                    else { return false }
                    blanco()
                    guard i < bytes.count,
                          bytes[i] == 0x3A
                    else { return false }
                    i += 1
                    guard valor(profundidad + 1)
                    else { return false }
                    blanco()
                    guard i < bytes.count else {
                        return false
                    }
                    if bytes[i] == 0x7D {
                        i += 1
                        return true
                    }
                    guard bytes[i] == 0x2C
                    else { return false }
                    i += 1
                }
            case 0x5B:  // [
                i += 1
                blanco()
                if i < bytes.count,
                   bytes[i] == 0x5D {
                    i += 1
                    return true
                }
                while true {
                    guard valor(profundidad + 1)
                    else { return false }
                    blanco()
                    guard i < bytes.count else {
                        return false
                    }
                    if bytes[i] == 0x5D {
                        i += 1
                        return true
                    }
                    guard bytes[i] == 0x2C
                    else { return false }
                    i += 1
                }
            case 0x22:
                return cadena(devolver: false) != nil
            default:
                // Número o literal: hasta el separador.
                let inicio = i
                while i < bytes.count,
                      ![0x2C, 0x7D, 0x5D, 0x20, 0x09,
                        0x0A, 0x0D].contains(
                            bytes[i]) { i += 1 }
                return i > inicio
            }
        }
        if bytes.count >= 3, bytes[0] == 0xEF,
           bytes[1] == 0xBB, bytes[2] == 0xBF { i = 3 }
        guard valor(0) else { return false }
        blanco()
        return i == bytes.count
        }
    }

    /// min_runtime como PackageMinRuntime del
    /// runtime (r108, 05-4): ausente o null es 0,
    /// entero no negativo su valor (con tope
    /// UINT32_MAX) y cadena de 1-9 dígitos su
    /// número; negativo, decimal (también 25.0),
    /// booleano, objeto, array o cadena que no
    /// sea eso es «desconocido» allí y bloquea
    /// con UINT32_MAX, así que aquí es
    /// necesita-app-nueva, no dañado genérico ni
    /// el 25 que el decimal fingía.
    private static func numeroJSON(_ objeto: [String: Any],
                                   _ clave: String) -> Int {
        let desconocido = Int(UInt32.max)
        guard let valor = objeto[clave] else { return 0 }
        if valor is NSNull { return 0 }
        if let texto = valor as? String {
            guard !texto.isEmpty,
                  texto.utf8.prefix(10).count <= 9, // r164 (05-10)
                  texto.utf8.allSatisfy({
                      (48...57).contains($0)
                  }) else { return desconocido }
            return Int(texto) ?? desconocido
        }
        guard let numero = valor as? NSNumber else {
            return desconocido
        }
        // r164 (05-10): String(cString:) y dos arrays
        // literales por número; el código objC es un
        // byte y su NUL, mismo veredicto.
        let tipo = numero.objCType
        // r184 (05-8): el comentario decia sin arrays
        // literales pero seguian construyendose por
        // numero; comparaciones directas, mismo juicio.
        guard tipo[1] == 0,
              tipo[0] != 99, tipo[0] != 66,
              tipo[0] != 100, tipo[0] != 102 else {
            return desconocido
        }
        if tipo[0] == 67 || tipo[0] == 83 || tipo[0] == 73
            || tipo[0] == 76 || tipo[0] == 81 {
            return Int(min(numero.uint64Value,
                           UInt64(UInt32.max)))
        }
        let entero = numero.int64Value
        return entero < 0 ? desconocido
            : Int(min(entero, Int64(UInt32.max)))
    }

    /// Bloque del módulo como la regex del original
    /// (CompanionFile.read): el primero en el texto y
    /// sin llaves dentro. Buscar en el objeto JSON
    /// iteraba `values` —con dos bloques ganaba el que
    /// diera el orden del diccionario— y aceptaba un
    /// bloque con objetos anidados que allí no casa y
    /// no se comprueba (r56).
    private static func buscarModuloAndroid(
        _ manifiesto: String) -> String? {
        // «"android-arm64-v8a"\s*:\s*\{([^{}]*)\}»
        // sin regex ni copia (r93): la regex se
        // compilaba y corría sobre el manifiesto
        // entero (hasta 64 MiB) en cada lectura de
        // paquete, y Array(utf8) lo copiaría entero.
        // Cada aparición se prueba en orden, como
        // firstMatch; un bloque con llaves dentro
        // no casa en esa aparición.
        let clave = "\"android-arm64-v8a\""
        // r199 (05-7): vista utf8 y fin se
        // reconstruian por byte blanco y por
        // juicio del bloque (manifiesto 64 MiB).
        let utf8Manifiesto = manifiesto.utf8
        let finManifiesto = manifiesto.endIndex
        var desde = manifiesto.startIndex
        while let rango = manifiesto.range(
            of: clave, range: desde..<finManifiesto) {
            desde = manifiesto.index(after: rango.lowerBound)
            var i = rango.upperBound
            func blancos() {
                // r173 (05-7): el array literal de
                // blancos se construía por byte blanco
                // del manifiesto (hasta 64 MiB).
                while i < finManifiesto {
                    let byte = utf8Manifiesto[i]
                    guard byte == 0x20 || byte == 0x09
                        || byte == 0x0A || byte == 0x0B
                        || byte == 0x0C || byte == 0x0D
                    else { break }
                    i = utf8Manifiesto.index(after: i)
                }
            }
            blancos()
            guard i < finManifiesto,
                  utf8Manifiesto[i] == 58 else { continue }
            i = utf8Manifiesto.index(after: i)
            blancos()
            guard i < finManifiesto,
                  utf8Manifiesto[i] == 123 else { continue }
            i = utf8Manifiesto.index(after: i)
            let inicio = i
            // r202 (05-10): el byte del bloque se leia
            // dos veces por byte (llaves de apertura y
            // cierre) en manifiestos de hasta 64 MiB;
            // una vez, mismo bloque.
            while i < finManifiesto {
                let byteModulo = utf8Manifiesto[i]
                if byteModulo == 123
                    || byteModulo == 125 { break }
                i = utf8Manifiesto.index(after: i)
            }
            guard i < finManifiesto,
                  utf8Manifiesto[i] == 125 else { continue }
            return String(manifiesto[inicio..<i])
        }
        return nil
    }

    /// «.*-([0-9][0-9.]*)$» sustituido por $1,
    /// sin regex por release (r93). El «.» no
    /// cruza terminadores y el «$» casa al final o
    /// ante el terminador final: la versión es la
    /// racha final de dígitos/puntos tras un «-»
    /// en el último tramo sin terminadores, y lo
    /// anterior a ese tramo se conserva.
    static func versionDeTag(_ tag: String) -> String {
        // r184 (05-10): Array(unicodeScalars) copiaba el
        // tag entero (hasta 256 bytes, 10.000 releases)
        // para mirar su cola; indices sobre la vista,
        // misma version y mismo sufijo.
        let escalares = tag.unicodeScalars
        // r199 (05-8): startIndex se pedia en cada
        // guarda y vuelta de los dos recorridos.
        let inicioEscalares = escalares.startIndex
        var fin = escalares.endIndex
        var sufijo = ""
        if fin > inicioEscalares {
            let ultimoIdx = escalares.index(before: fin)
            let ultimo = escalares[ultimoIdx].value
            if ultimo == 0x0A || ultimo == 0x0D
                || ultimo == 0x85 || ultimo == 0x2028
                || ultimo == 0x2029 {
                // \r\n es un solo terminador para $.
                if ultimo == 0x0A,
                   ultimoIdx > inicioEscalares,
                   escalares[escalares.index(
                       before: ultimoIdx)].value == 0x0D {
                    sufijo = "\r\n"
                    fin = escalares.index(before: ultimoIdx)
                } else {
                    sufijo = String(escalares[ultimoIdx])
                    fin = ultimoIdx
                }
            }
        }
        var i = fin
        while i > inicioEscalares {
            // r200 (05-6): index(before:) se calculaba
            // para leer el escalar y otra vez para
            // retroceder, por digito/punto del tag.
            let anterior = escalares.index(before: i)
            let v = escalares[anterior].value
            guard (48...57).contains(v) || v == 46
            else { break }
            i = anterior
        }
        guard i < fin, i > inicioEscalares,
              escalares[escalares.index(before: i)].value == 45,
              (48...57).contains(escalares[i].value)
        else { return tag }
        // Inicio del tramo sin terminadores que
        // contiene el guion: el «.*» empieza ahí.
        var inicio = escalares.index(before: i)
        while inicio > inicioEscalares {
            let v = escalares[escalares.index(
                before: inicio)].value
            if v == 0x0A || v == 0x0D || v == 0x85
                || v == 0x2028 || v == 0x2029 {
                break
            }
            inicio = escalares.index(before: inicio)
        }
        var salida = String(tag[..<inicio])
        salida += tag[i..<fin]
        salida += sufijo
        return salida
    }

    // MARK: Catálogo (solo cuando el jugador lo pide)

    struct EntradaCatalogo: Identifiable, Equatable {
        let titleID: String
        let paquete: String
        let version: String
        let url: String
        let tamano: Int
        let sha256: String?
        /// Activo hermano «<zip>.sha256» cuando el
        /// digest no viene (Catalog/Installer.verify
        /// del original): sin él esas entradas se
        /// listaban y siempre se rechazaban (r71).
        var sha256URL: String? = nil
        // Separador que ningún campo trae (title ID
        // hex, paquete [A-Za-z0-9-] y versión
        // [0-9A-Za-z.-]): con «-» el activo viejo
        // (paquete «DualScreen-<title ID>», versión
        // «1») y otro «DualScreen» con versión
        // «<title ID>-1» daban el mismo id y
        // sinDuplicados tiraba una de las dos
        // entradas del catálogo (r96).
        var id: String { "\(titleID)/\(paquete)/\(version)" }
    }

    /// El catálogo de eden-duo-companions para un juego. Red solo
    /// tras el toque del jugador que lo pide; sin eso no se lee.
    /// Como Catalog.fetchVersions del original: todas las
    /// páginas (Link rel=next, hasta 20), sin borradores ni
    /// prereleases, versión del tag si el activo viejo no
    /// la trae y huella del activo hermano .sha256.
    static func catalogo(titleID: String) async throws -> [EntradaCatalogo] {
        // Invariante una vez (r90) y hex16 real
        // (r91): el grupo del activo es hex16, así
        // que con otro titleID —uno guardado de
        // megas se copiaba entero— no hay entrada
        // posible y no se descarga el catálogo.
        // Hex16 de verdad (r105, 05-3): 16 bytes no hex
        // nunca casan con un activo y aun así se
        // descargaban hasta 20 páginas del catálogo.
        guard ModKits.esHexASCII(titleID, minimo: 16,
                                 maximo: 16) else { return [] }
        let titulo = mayusculasASCII(titleID)
        var salida: [EntradaCatalogo] = []
        // Tope de activos mirados: la respuesta admite
        // 16 MiB y cien mil assets con regex cada uno
        // colgaban la búsqueda; para un juego hay unos
        // pocos companions publicados.
        var mirados = 0
        var siguiente: String? = urlReleases
        var pagina = 0
        var paginasVistas: Set<String> = []
        paginasVistas.reserveCapacity(20) // r139 (05-7): tope de páginas
        busqueda: while let urlTexto = siguiente, pagina < 20 {
            // Link «next» que se repite (catálogo tocado):
            // 20 descargas de hasta 16 MiB de la misma
            // página sin activos que agoten el tope (r84).
            guard paginasVistas.insert(urlTexto).inserted
            else { break }
            pagina += 1
            siguiente = nil
            guard let url = URL(string: urlTexto),
                  url.scheme == "https",
                  url.host == "api.github.com" else {
                throw Rechazo.danado("el catálogo no respondió")
            }
            var peticion = URLRequest(url: url)
            peticion.timeoutInterval = 30
            peticion.setValue("PeanutsNative-iOS",
                              forHTTPHeaderField: "User-Agent")
            // Con tope durante la transferencia: la
            // respuesta se cargaba entera sin límite.
            let (datos, respuesta) = try await ModKits
                .descargarAcotado(peticion, maximo: 16 << 20,
                                  anfitriones: ["api.github.com"])
            guard let http = respuesta as? HTTPURLResponse,
                  http.statusCode == 200,
                  !ValorJSON.anidamientoExcesivo(datos),
                  let releasesCrudas = try? JSONSerialization
                    .jsonObject(with: datos) as? [Any]
            else {
                throw Rechazo.danado("el catálogo no respondió")
            }
            // Link: <url>; rel="next" (Catalog.nextLink).
            // Cabecera acotada (r87): no cuenta en el
            // tope de cuerpo de 16 MiB y una enorme se
            // partía y copiaba trozo a trozo, y su URL
            // quedaba guardada en paginasVistas. Una
            // página real de GitHub trae un Link corto;
            // pasado el tope se deja de paginar con lo
            // ya encontrado, sin fingir más páginas.
            if let enlace = http.value(
                forHTTPHeaderField: "Link"),
               enlace.utf8.prefix(16385).count <= 16384 {
                // r172 (05-7): String(trozo) y filter/Array
                // copiaban cada trozo de la cabecera Link;
                // recorte en trozo y comparación por bytes
                // sin 0x20 (r164), mismo veredicto.
                let buscadoRel: [UInt8] = [
                    114, 101, 108, 61, 34, 110, 101, 120,
                    116, 34]
                for parte in enlace.split(separator: ",") {
                    let trozos = parte.split(separator: ";")
                    guard trozos.count >= 2 else { continue }
                    let u = ModKits.recortarJavaTrozo(trozos[0])
                    guard u.hasPrefix("<"), u.hasSuffix(">"),
                          trozos.dropFirst().contains(where: {
                              trozo in
                              var indice = 0
                              for byte in ModKits
                                  .recortarJavaTrozo(trozo).utf8
                              where byte != 0x20 {
                                  guard indice < buscadoRel.count,
                                        byte
                                            == buscadoRel[indice]
                                  else { return false }
                                  indice += 1
                              }
                              return indice == buscadoRel.count
                          }) else { continue }
                    let candidata = String(
                        u.dropFirst().dropLast())
                    if candidata.utf8.prefix(8193).count <= 8192 {
                        siguiente = candidata
                    }
                }
            }
            for releaseCruda in releasesCrudas {
                // Las releases también cuentan
                // (r108, 05-5): mirados solo acotaba
                // activos y cientos de miles de
                // releases sin activos (16 MiB por
                // página, 20 páginas) pasaban por
                // esCiertoJSON y versionDeTag sin
                // contador que cortara.
                mirados += 1
                if mirados > 10_000 { break busqueda }
                guard let release = releaseCruda
                    as? [String: Any] else { continue }
                // Borrador/prerelease no se ofrece: aquí
                // salía como una versión normal (r71).
                // Solo el booleano JSON: NSNumber puentea
                // el 1 a Bool y un draft numérico (feed
                // tocado) escondía la release (r73).
                func esCiertoJSON(_ valor: Any?) -> Bool {
                    // r124 (05-1): el booleano JSON también
                    // llega como "B", no solo "c" (como ya
                    // juzgan format/min_runtime): un draft
                    // "B" se ofrecía como release normal.
                    // r167 (05-10): el array y el String
                    // se construían por release (10.000);
                    // el tipo de un carácter por bytes,
                    // como el tamaño de abajo.
                    // r200 (05-7): objCType se pedia tres
                    // veces por release juzgada (10.000).
                    guard let n = valor as? NSNumber
                    else { return false }
                    let tipoNumero = n.objCType
                    guard tipoNumero[1] == 0,
                          tipoNumero[0] == 99
                            || tipoNumero[0] == 66
                    else { return false }
                    return n.boolValue
                }
                if esCiertoJSON(release["draft"])
                    || esCiertoJSON(release["prerelease"]) {
                    continue
                }
                let activos = release["assets"] as? [Any] ?? []
                // Hermanos .sha256 solo si un candidato
                // de esta release los necesita (r94):
                // el mapa se construía recorriendo los
                // primeros 10.000 activos antes de
                // saber si alguno casaba con el título
                // —en un catálogo sin este juego, por
                // cada release y página, para nada— y
                // luego el bucle principal volvía a
                // recorrerlos. Ahora los candidatos sin
                // digest quedan pendientes y el mapa se
                // busca al final de la release, solo
                // con los nombres pedidos, entre los
                // mismos primeros 10.000 activos y con
                // el último duplicado ganando, como
                // antes.
                var pendientes: [(indice: Int,
                                   nombre: String)] = []
                var agotado = false
                // Versión del tag, una vez por release
                // (r88): se contaba en grafemas y se
                // pasaba por la regex por cada activo sin
                // versión en el nombre, y el tag es
                // compartido: uno de megas en una release
                // tocada (respuesta de 16 MiB, hasta
                // 10.000 activos mirados) se recorría
                // miles de veces. Tag acotado antes de la
                // regex (r86), por bytes: una versión
                // válida sale de un tag corto.
                let tagCrudo = release["tag_name"]
                    as? String ?? ""
                let versionTag = versionDeTag(
                    tagCrudo.utf8.prefix(257).count <= 256 ? tagCrudo : "")
                for activoCrudo in activos {
                    // Todo activo examinado cuenta
                    // (r107, 05-9): los no-diccionario
                    // no subían `mirados` y millones de
                    // ellos se recorrían enteros sin
                    // agotar el tope, como ya contaban
                    // las releases.
                    mirados += 1
                    if mirados > 10_000 {
                        // No break busqueda aún: los
                        // pendientes de esta release
                        // resuelven su hermano abajo,
                        // como cuando el mapa se
                        // construía antes del bucle.
                        agotado = true
                        break
                    }
                    guard let activo = activoCrudo
                        as? [String: Any] else { continue }
                    // r164 (05-5): utf8.count recorría
                    // nombre/descarga enteros (de megas en
                    // una respuesta tocada) por activo
                    // mirado (10.000) para juzgar el tope.
                    guard let nombre = activo["name"] as? String,
                          nombre.utf8.prefix(257).count <= 256,
                          let descarga = activo[
                            "browser_download_url"] as? String,
                          descarga.utf8.prefix(2049).count <= 2048,
                          descarga.hasPrefix("https://github.com/")
                    else { continue }
                    // Por bytes (r93): la regex corría
                    // por activo mirado (10.000) y la
                    // de versión/digest se compilaba
                    // por activo que casaba.
                    guard let nombrePaquete =
                            analizarNombrePaquete(nombre),
                          mayusculasASCII(
                              nombrePaquete.titulo) == titulo
                    else { continue }
                    let paquete = nombrePaquete.paquete
                        ?? "DualScreen-\(titulo)"
                    // Activo viejo sin versión: la del tag
                    // («…-1.2» -> 1.2; si no casa, el tag
                    // entero) y se valida como allí; aquí
                    // salía «Versión · …» en blanco (r71).
                    var version = nombrePaquete.version ?? ""
                    if version.isEmpty {
                        version = versionTag
                    }
                    guard ModKits.esVersionCompanion(version),
                          !version.contains("..")
                    else { continue }
                    // digestOf: busca sha256:<64 hex> en
                    // el texto, no solo como prefijo.
                    var sha: String?
                    // Digest acotado antes de la regex
                    // (r86): el de verdad es «sha256:»
                    // + 64 hex; uno de megas se buscaba
                    // entero por activo.
                    if let digest = activo["digest"] as? String,
                       digest.utf8.prefix(513).count <= 512 {
                        sha = shaEnTexto(digest,
                                         conPrefijo: true)
                    }
                    if sha == nil {
                        // r167 (05-8): la clave del hermano
                        // se construía al pedir y otra vez
                        // al recoger por pendiente; una vez.
                        pendientes.append(
                            (salida.count, nombre + ".sha256"))
                    }
                    // Tamaño solo si es número entero
                    // JSON: un true puenteaba a 1 y la
                    // descarga se cortaba a 1 byte con
                    // «no llegó entera»; desconocido = 0
                    // y manda el tope de 256 MiB (r73).
                    let tamanoJSON = (activo["size"]
                        as? NSNumber).flatMap { n -> Int? in
                        let d = n.doubleValue
                        // r124 (05-1): idem, un true "B"
                        // puenteaba a tamaño 1.
                        // r204 (05-4): objCType se pedia tres
                        // veces por activo del catalogo
                        // (10.000); una vez, mismo veredicto.
                        let tipoTamano = n.objCType
                        return !(tipoTamano[1] == 0
                                 && (tipoTamano[0] == 99
                                     || tipoTamano[0] == 66)) // r164 (05-10)
                            && d >= 0 && d < 9e15
                            && d == d.rounded() ? Int(d) : nil
                    } ?? 0
                    salida.append(EntradaCatalogo(
                        titleID: titulo,
                        paquete: paquete,
                        version: version, url: descarga,
                        tamano: tamanoJSON,
                        sha256: sha, sha256URL: nil))
                }
                if !pendientes.isEmpty {
                    let pedidos = Set(pendientes.map(\.nombre)) // r167 (05-8)
                    var porNombre: [String: String] = [:]
                    // r139 (05-8): a lo sumo un hermano por pedido.
                    porNombre.reserveCapacity(pedidos.count)
                    for activoCrudo in activos.prefix(10_000) {
                        // También cuentan (r111, 05-7): esta
                        // búsqueda del hermano no subía
                        // `mirados` y cada release con
                        // pendientes recorría otros 10.000
                        // activos fuera del tope.
                        mirados += 1
                        if mirados > 10_000 {
                            agotado = true
                            break
                        }
                        guard let activo = activoCrudo
                                as? [String: Any],
                            let nombre = activo["name"]
                                as? String,
                            // r164 (05-6): idem en la
                            // búsqueda del hermano.
                            nombre.utf8.prefix(513).count <= 512,
                            pedidos.contains(nombre),
                            let descarga = activo[
                                "browser_download_url"]
                                as? String,
                            descarga.utf8.prefix(2049).count <= 2048
                        else { continue }
                        porNombre[nombre] = descarga
                    }
                    for pendiente in pendientes {
                        if let hermano = porNombre[
                            pendiente.nombre], // r167 (05-8)
                           hermano.hasPrefix(
                            "https://github.com/") {
                            salida[pendiente.indice]
                                .sha256URL = hermano
                        }
                    }
                }
                if agotado { break busqueda }
            }
        }
        // Sin repetidos: id es el del ForEach del catálogo.
        // r181 (05-8): seleccion acotada de las 200
        // mejores entradas de id distinto (montón con la
        // peor arriba) en vez de claves de las hasta
        // 10.000 y ordenacion completa para quedarse con
        // el 2 %. Orden: clave de version descendente y,
        // a igual clave, indice original (el orden
        // estable de antes). Un id ya seleccionado solo
        // se sustituye por una entrada mejor suya; uno
        // expulsado puede volver si llega una mejor, y
        // el umbral (la peor seleccionada) nunca baja,
        // asi que las mismas 200 en el mismo orden.
        typealias Candidata = (clave: [Int], indice: Int,
                               id: String)
        var seleccionadas: [String: Candidata] = [:]
        seleccionadas.reserveCapacity(200)
        var monton: [Candidata] = []
        monton.reserveCapacity(200)
        func esPeor(_ a: Candidata, _ b: Candidata) -> Bool {
            let cmp = ModKits.compararClavesVersion(
                a.clave, b.clave)
            return cmp != 0 ? cmp < 0 : a.indice > b.indice
        }
        func esMejor(_ a: Candidata, _ b: Candidata) -> Bool {
            esPeor(b, a)
        }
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
        func bajar(_ i0: Int) {
            // r204 (05-5): monton.count se releia en
            // los dos juicios de hijo por nivel del
            // heapify; la cuenta no cambia al bajar.
            let cuentaMonton = monton.count
            var i = i0
            while true {
                var peor = i
                let izq = 2 * i + 1
                let der = izq + 1
                if izq < cuentaMonton,
                   esPeor(monton[izq], monton[peor]) {
                    peor = izq
                }
                if der < cuentaMonton,
                   esPeor(monton[der], monton[peor]) {
                    peor = der
                }
                guard peor != i else { break }
                monton.swapAt(i, peor)
                i = peor
            }
        }
        func empujar(_ c: Candidata) {
            monton.append(c)
            // r200 (05-8): monton.count se releia tras
            // empujar para subir y para el tope.
            let cuentaMonton = monton.count
            subir(cuentaMonton - 1)
            // Entradas obsoletas de ids mejorados: se
            // reconstruye antes de que el montón crezca
            // con las mejoras de un mismo id.
            if cuentaMonton > 512 {
                monton = Array(seleccionadas.values)
                // r203 (05-9): monton.count se releia
                // tras reconstruir para la guarda y
                // el arranque del heapify; una vez.
                let cuentaReconstruido = monton.count
                if cuentaReconstruido > 1 {
                    for i in stride(
                        from: cuentaReconstruido / 2 - 1,
                        through: 0, by: -1) {
                        bajar(i)
                    }
                }
            }
        }
        func peorVigente() -> Candidata? {
            while let cima = monton.first {
                if seleccionadas[cima.id]?.indice
                    == cima.indice {
                    return cima
                }
                // Obsoleta: fuera del montón.
                let ultima = monton.removeLast()
                if !monton.isEmpty {
                    monton[0] = ultima
                    bajar(0)
                }
            }
            return nil
        }
        for (indice, entrada) in salida.enumerated() {
            let candidata: Candidata = (
                clave: ModKits.claveVersion(entrada.version),
                indice: indice, id: entrada.id)
            // r200 (05-9): candidata.id se releia en
            // cada acceso al diccionario por entrada.
            let idCandidata = candidata.id
            if let previa = seleccionadas[idCandidata] {
                if esMejor(candidata, previa) {
                    seleccionadas[idCandidata] = candidata
                    empujar(candidata)
                }
            } else if seleccionadas.count < 200 {
                seleccionadas[idCandidata] = candidata
                empujar(candidata)
            } else if let peor = peorVigente(),
                      esMejor(candidata, peor) {
                seleccionadas.removeValue(forKey: peor.id)
                // La peor sale del montón (es la cima).
                let ultima = monton.removeLast()
                if !monton.isEmpty {
                    monton[0] = ultima
                    bajar(0)
                }
                seleccionadas[idCandidata] = candidata
                empujar(candidata)
            }
        }
        let ordenadas = seleccionadas.values.sorted {
            esMejor($0, $1)
        }
        var salidaFinal: [EntradaCatalogo] = []
        salidaFinal.reserveCapacity(ordenadas.count)
        for candidata in ordenadas {
            salidaFinal.append(salida[candidata.indice])
        }
        return salidaFinal
    }

    // MARK: Instalar donde el runtime lo busca (Installer.java)

    /// Raíz que escanea `rt_find_package` del motor: el pack vive
    /// en Documents/Peanuts/packs/<title ID> y el companion activo
    /// en su carpeta hermana `packs/peanuts/<paquete>/` (el
    /// `<pack>/../peanuts` de peanuts.c). Sin esto el paquete
    /// validado nunca cargaba y el panel solo daba estadísticas.
    static var raizInstalacion: URL? {
        RutasJuego.visible?.appendingPathComponent(
            "packs/peanuts", isDirectory: true)
    }

    /// La raíz como enlace simbólico redirige instalar,
    /// quitar y la reparación de .old a la carpeta apuntada
    /// (packs/ es visible en Archivos): ahí se borra y se
    /// renombra, así que con enlace no se toca nada.
    private static var raizEsEnlace: Bool {
        guard let raiz = raizInstalacion else { return false }
        // r186 (05-1): deletingLastPathComponent se
        // reconstruía dos veces para el padre y el
        // abuelo; el padre, una vez, mismos enlaces.
        let padre = raiz.deletingLastPathComponent()
        return PartidasJuegoView.esEnlace(raiz)
            || PartidasJuegoView.esEnlace(padre)
            || PartidasJuegoView.esEnlace(
                padre.deletingLastPathComponent())
    }

    /// Carpeta del paquete, como CompanionFile.packageName:
    /// la que este juego ya tiene activa (una por juego), si
    /// no la del nombre de archivo del catálogo, si no
    /// DualScreen-<title ID>. Antes salía del nombre visible
    /// y dos companions con el mismo nombre para juegos
    /// distintos se pisaban la carpeta, y una actualización
    /// con otro nombre dejaba dos activos para un juego.
    private static func nombrePaquete(
        _ info: Info,
        instalado: InstaladoEnDisco?? = nil) -> String {
        // El ya mirado al instalar (r92): sin él se
        // repetía el escaneo entero de la raíz.
        let activo = instalado
            ?? instaladoEnDiscoInterno(
                titleID: info.titleID, reparar: true)
        if let activo {
            return activo.carpeta.lastPathComponent
        }
        if let paquete = info.paqueteArchivo, !paquete.isEmpty {
            return paquete
        }
        return "DualScreen-\(info.titleID)"
    }

    private static func versionInstalada(en carpeta: URL) -> String? {
        for nombre in ["installed.json", "package.json"] {
            // Prefijo mayor que 8 KiB (r108, 05-7):
            // un name largo antes de version en un
            // package.json puesto a mano (o un tag
            // largo en installed.json) dejaba la
            // versión fuera, salía nil y el freno
            // de bajada se saltaba en silencio.
            if let texto = textoPrefijo(
                carpeta.appendingPathComponent(nombre),
                maximo: 256 << 10),
               let version = campo(texto, "version") {
                // r256 (05-1): campo() ya da nil en
                // «»/blancos Java, pero una versión de
                // solo invisibles (ZWSP/BOM de un
                // installed.json viejo o puesto a mano)
                // salía « » de textoSeguroAcotado: no
                // era nil, el freno de bajada la
                // comparaba como 0 y la fila enseñaba
                // un blanco. Sin nada visible no hay
                // versión legible: se prueba el otro
                // archivo y, si no, nil como ausente.
                let segura = textoSeguroAcotado(
                    version, maximo: 64)
                    .trimmingCharacters(in: .whitespaces)
                if !enBlancoVisible(segura) {
                    return segura
                }
            }
        }
        return nil
    }

    /// Valida (`leer` + `decidir`), extrae a `<paquete>.new`
    /// rechazando rutas que escapen (zip slip) y activa con el
    /// intercambio del original: el activo anterior se archiva en
    /// `.peanuts-versions/<paquete>/<versión>/` (fuera del escaneo
    /// del runtime por el punto) y el nuevo entra por renombrado.
    /// `installed.json` se escribe el último, como el original:
    /// su presencia marca una extracción completa y comprobada.
    /// Devuelve la Info instalada; lanza Rechazo con el motivo.
    // Una operación de disco a la vez (instalar/descargar/
    // quitar): salir de la pantalla no cancela la tarea y
    // reentrar permitía otra instalación concurrente sobre
    // la misma raíz, o quitar a mitad de extracción y que
    // la instalación registrara después lo contrario.
    private static let cerrojoOperacion = NSLock()
    // r205 (05-7): solo bajo cerrojoOperacion, como
    // las demas estaticas con cerrojo del arbol.
    nonisolated(unsafe) private static var operacionEnCurso = false

    private static func adquirirOperacion() -> Bool {
        cerrojoOperacion.lock()
        defer { cerrojoOperacion.unlock() }
        guard !operacionEnCurso else { return false }
        operacionEnCurso = true
        return true
    }

    private static func liberarOperacion() {
        cerrojoOperacion.lock()
        operacionEnCurso = false
        cerrojoOperacion.unlock()
    }

    @discardableResult
    static func instalar(datos: Data, nombreArchivo: String?,
                         para titleID: String,
                         verificado: Bool = false,
                         origen: String = "archivo") throws -> Info {
        guard adquirirOperacion() else {
            throw Rechazo.danado(
                "ya hay una instalación o descarga de "
                + "companion en curso; espera a que termine")
        }
        defer { liberarOperacion() }
        return try instalarInterno(
            datos: datos, nombreArchivo: nombreArchivo,
            para: titleID, verificado: verificado,
            origen: origen)
    }

    private static func instalarInterno(
        datos: Data, nombreArchivo: String?,
        para titleID: String, verificado: Bool,
        origen: String) throws -> Info {
        let (info, entradas) = try leerConEntradas(
            datos, nombreArchivo: nombreArchivo)
        try decidir(info, para: titleID)
        // Más vieja que la instalada no entra en silencio
        // (CompanionFile.decide: OLDER se pregunta; aquí no
        // hay pregunta, así que se rechaza con el motivo y
        // queda la nueva). La misma versión sí reinstala.
        let instalada = instaladoEnDiscoInterno(
            titleID: info.titleID, reparar: true)
        if let instalada {
            // Instalado sin versión legible no es
            // vía libre (r108, 05-7): sin ella no
            // se puede comprobar la bajada.
            guard let versionInstalada = instalada.version
            else {
                throw Rechazo.danado(
                    "ya hay un companion instalado para "
                    + "este juego pero no se lee su "
                    + "versión: no se instala encima sin "
                    + "poder comprobar que no es una "
                    + "bajada de versión")
            }
            if ModKits.compararVersiones(
                   info.version, versionInstalada) < 0 {
                throw Rechazo.danado(
                    "es la versión \(info.version) y ya tienes la "
                    + "\(versionInstalada) instalada: no se baja de "
                    + "versión sin decirlo")
            }
        }
        guard entradas.count <= 20000 else {
            throw Rechazo.danado("trae demasiados archivos")
        }
        guard let raiz = raizInstalacion, !raizEsEnlace else {
            throw Rechazo.danado(
                "la carpeta packs/peanuts es un enlace "
                + "simbólico o no hay dónde guardarlo")
        }
        let fm = FileManager.default
        var paquete = nombrePaquete(info, instalado: instalada)
        // Carpeta ya ocupada por otro juego (r107,
        // 05-1): sin activo propio, la carpeta sale
        // del nombre de catálogo («DualScreen») sin
        // mirar de quién es la que ya hay con ese
        // nombre, y el intercambio la apartaba a
        // .old y la archivaba: el otro juego se
        // quedaba sin companion por instalar este.
        // Si la ocupada no nombra este juego, la
        // nueva va a «<paquete>-<title ID>», y si
        // esa también está ocupada por otro, se
        // rechaza; nunca se aparta un activo ajeno.
        func ocupadaPorOtro(_ nombre: String) -> Bool {
            let carpeta = raiz.appendingPathComponent(
                nombre, isDirectory: true)
            // r186 (05-2): esEnlace (lstat) se repetía
            // en el guard y en el juicio siguiente con
            // un enlace roto; una vez, mismo veredicto.
            let carpetaEsEnlace =
                PartidasJuegoView.esEnlace(carpeta)
            guard fm.fileExists(atPath: carpeta.path)
                    || carpetaEsEnlace
            else { return false }
            // Carpeta o dualscreen enlace (r108,
            // 05-2): el manifiesto se leía a través
            // del enlace intermedio y la carpeta
            // contaba como de este juego; no se
            // aparta ni se pisa, es de otro sitio.
            if carpetaEsEnlace
                || !dualscreenReal(carpeta) {
                return true
            }
            return textoPrefijo(
                carpeta.appendingPathComponent(
                    "dualscreen/manifest.json"),
                maximo: 4095).map {
                    tituloManifiestoEs(
                        $0, titleID: info.titleID)
                } != true
        }
        if ocupadaPorOtro(paquete) {
            paquete = "\(paquete)-\(info.titleID)"
            guard !ocupadaPorOtro(paquete) else {
                throw Rechazo.danado(
                    "la carpeta del paquete en "
                    + "packs/peanuts ya es de otro "
                    + "companion y no se aparta")
            }
        }
        // Con sitio para «.new»/«.old» (r85): una carpeta
        // activa de 252-255 bytes pasaba componenteSeguro
        // y cada actualización moría al crear el trabajo
        // con el error genérico del sistema.
        guard PartidasJuegoView.componenteSeguro(paquete),
              paquete.utf8.count <= 251,
              !paquete.hasPrefix(".") else {
            throw Rechazo.danado("la carpeta del paquete no es válida")
        }
        let activo = raiz.appendingPathComponent(paquete, isDirectory: true)
        let nuevo = raiz.appendingPathComponent(paquete + ".new",
                                               isDirectory: true)
        let viejo = raiz.appendingPathComponent(paquete + ".old",
                                               isDirectory: true)
        try fm.createDirectory(at: raiz, withIntermediateDirectories: true)
        // r187 (05-1..05-3): esEnlace(viejo) se juzgaba
        // hasta tres veces (lstat), dualscreenReal(viejo)
        // dos, el manifiesto del .old se reconstruía dos
        // y .path de activo/viejo/nuevo se repetía entre
        // juicios; una vez cada uno (dual, perezoso: solo
        // si algún juicio lo pide), mismos veredictos.
        let rutaActivo = activo.path
        let rutaViejo = viejo.path
        let rutaNuevo = nuevo.path
        let manifiestoViejo = viejo.appendingPathComponent(
            "dualscreen/manifest.json")
        let rutaManifiestoViejo = manifiestoViejo.path
        let viejoEsEnlace =
            PartidasJuegoView.esEnlace(viejo)
        var viejoDualReal: Bool?
        func dualRealViejo() -> Bool {
            if let viejoDualReal { return viejoDualReal }
            let valor = dualscreenReal(viejo)
            viejoDualReal = valor
            return valor
        }
        // Un .old de otro juego no se resucita ni se
        // archiva como versión anterior de este
        // (r109, 05-3): ocupadaPorOtro solo miraba el
        // activo, y con el activo ausente la
        // reparación subía el .old ajeno y el
        // intercambio lo archivaba bajo este paquete,
        // dejando al otro juego sin su companion.
        if fm.fileExists(atPath: rutaViejo),
           !viejoEsEnlace,
           !(dualRealViejo()
             && textoPrefijo(
                 manifiestoViejo,
                 maximo: 4095).map {
                     tituloManifiestoEs(
                         $0, titleID: info.titleID)
                 } == true) {
            throw Rechazo.danado(
                "hay un \(paquete).old que no es de "
                + "este juego en packs/peanuts: no se "
                + "instala encima ni se archiva como "
                + "versión anterior; revísalo en "
                + "Archivos y vuelve a intentarlo")
        }
        // Reparación de un intercambio interrumpido, como
        // Installer.repair: sin activo, el .old usable vuelve; el
        // .new sin installed.json es extracción a medias y se tira.
        // Un .old enlace no vuelve como activo: el runtime
        // escanearía la carpeta apuntada, fuera de la raíz.
        if !fm.fileExists(atPath: rutaActivo),
           !viejoEsEnlace,
           dualRealViejo(),
           fm.fileExists(atPath: rutaManifiestoViejo) {
            try? fm.moveItem(at: viejo, to: activo)
        }
        try? fm.removeItem(at: nuevo)
        if fm.fileExists(atPath: rutaActivo),
           fm.fileExists(atPath: rutaViejo)
               || viejoEsEnlace {
            // Un .old junto al activo es la versión
            // anterior sin archivar (r108, 05-6):
            // se reintenta el archivado antes de
            // tocar nada y, si no entra, se dice y
            // se conserva; borrarlo aquí era
            // perderla sin haber entrado nunca en
            // .peanuts-versions.
            guard archivarVersionAnterior(
                raiz: raiz, paquete: paquete,
                viejo: viejo) else {
                throw Rechazo.danado(
                    "la versión anterior quedó en "
                    + "\(paquete).old y no se pudo "
                    + "archivar en .peanuts-versions: "
                    + "no se instala encima ni se "
                    + "borra; revisa esa carpeta en "
                    + "Archivos y vuelve a intentarlo")
            }
        }
        // Extraer sobre un .new que no se pudo borrar (con
        // subcarpetas enlace dentro) escribía el paquete
        // fuera de packs/peanuts siguiendo el enlace.
        // Enlace roto incluido (r112, 05-5): fileExists lo
        // sigue y daba el .new por limpio; crear la carpeta
        // moría con el error genérico del sistema.
        guard !fm.fileExists(atPath: rutaNuevo),
              !PartidasJuegoView.esEnlace(nuevo) else {
            throw Rechazo.danado(
                "no se pudo limpiar la extracción anterior")
        }
        // Espacio para lo extraído antes de escribir: el
        // activo anterior sigue en su sitio hasta el cambio
        // y un paquete de 512 MiB llenaba el disco a mitad
        // de extracción. Sin dato del sistema no se bloquea.
        let bytesExtraidos = entradas.reduce(0) {
            $0 + $1.datos.count
        }
        // Metadatos por entrada (r110, 05-10): hasta 20.000
        // entradas pequeñas ocupan en disco mucho más que sus
        // bytes; el margen fijo de 16 MiB pasaba la
        // comprobación y la extracción moría a mitad. Como
        // ss_read cuenta 4096 por entrada.
        if let libre = (try? raiz.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage,
           libre < Int64(bytesExtraidos)
               + Int64(entradas.count) * 4096 + (16 << 20) {
            throw Rechazo.danado(
                "no hay espacio libre para extraerlo "
                + "(necesita unos \(numeroEspanol(bytesExtraidos / (1 << 20))) "
                + "MiB además del companion actual); libera "
                + "espacio y vuelve a intentarlo")
        }
        do {
            try fm.createDirectory(at: nuevo,
                                   withIntermediateDirectories: true)
            // r246 (05-1): marcador antes de la
            // primera entrada (ver
            // extraccionCortadaDe); si el paquete trae
            // ese nombre, manda el suyo y el barrido
            // se apoya en el manifiesto, como antes.
            let marcadorExtraccion = nuevo
                .appendingPathComponent(marcaExtraccion)
            let marcadorPuesto = !entradas.contains {
                $0.nombre == marcaExtraccion
                    || $0.nombre.hasPrefix(
                        marcaExtraccion + "/")
            }
            if marcadorPuesto {
                try Data(info.titleID.utf8).write(
                    to: marcadorExtraccion,
                    options: .atomic)
            }
            var total = 0
            // Carpetas ya creadas (r95), como al
            // escenificar: createDirectory por
            // archivo recorría la cadena hasta
            // 20.000 veces por instalación.
            // r185 (05-5): nuevo.path se reconstruia y se
            // copiaba dos veces por entrada (hasta 20.000);
            // prefijo una vez, misma ruta destino.
            let prefijoDestino = nuevo.path + "/"
            var carpetasCreadas: Set<String> = [nuevo.path]
            for entrada in entradas {
                // Sin omitir vacíos: «a//b» extraía sobre
                // «a/b» y pisaba la entrada validada de ese
                // nombre. Solo vale el vacío final de una
                // carpeta («a/»).
                // r153 (05-1): split materializaba los
                // componentes y luego se re-recorrían
                // (allSatisfy de 255, tres contains) y se
                // segmentaban los escalares para controles,
                // por entrada (20.000), con hasSuffix tres
                // veces más abajo. Una pasada por bytes con
                // los mismos veredictos: componentes entre
                // barras sin vacíos (solo vale el vacío
                // final de carpeta), ninguno «.»/«..» ni de
                // más de 255 bytes, <=64, sin barra inicial
                // ni invertida y sin controles
                // U+0000-001F/U+007F-009F por su UTF-8
                // (C2 80-9F para los últimos). Sin vacíos,
                // el joined de antes es el nombre sin su
                // barra final.
                let esCarpetaEntrada =
                    entrada.nombre.hasSuffix("/")
                // r165 (05-3): utf8.count recorría el
                // nombre entero y el bucle de bytes lo
                // re-recorría (20.000 entradas); el
                // tope se juzga en la misma pasada.
                var rutaValida = !entrada.nombre.isEmpty
                var bytesNombre = 0
                var componentes = 1
                var largoComponente = 0
                var puntosComponente = 0
                var anterior: UInt8 = 0
                var primero = true
                for byte in entrada.nombre.utf8 {
                    bytesNombre += 1
                    if bytesNombre > 1024 {
                        rutaValida = false
                        break
                    }
                    if byte < 0x20 || byte == 0x7F
                        || byte == 0x5C
                        || (anterior == 0xC2
                            && (0x80...0x9F).contains(byte)) {
                        rutaValida = false
                        break
                    }
                    if byte == 0x2F {
                        // Barra inicial o tras otra barra:
                        // componente vacío (el vacío final
                        // de carpeta es esta misma barra
                        // cerrando un componente con largo).
                        // Y el componente que cierra no es
                        // «.» ni «..».
                        if primero
                            || largoComponente == 0
                            || (largoComponente <= 2
                                && puntosComponente
                                    == largoComponente) {
                            rutaValida = false
                            break
                        }
                        componentes += 1
                        largoComponente = 0
                        puntosComponente = 0
                    } else {
                        largoComponente += 1
                        if byte == 0x2E {
                            puntosComponente += 1
                        }
                        if largoComponente > 255 {
                            rutaValida = false
                            break
                        }
                    }
                    primero = false
                    anterior = byte
                }
                if rutaValida {
                    // Cierre: el último componente (o el
                    // vacío final de carpeta, que no cuenta)
                    // no es «.»/«..» ni vacío sin carpeta.
                    let efectivos = esCarpetaEntrada
                        ? componentes - 1 : componentes
                    if efectivos < 1 || efectivos > 64
                        || (!esCarpetaEntrada
                            && largoComponente == 0)
                        || (largoComponente > 0
                            && largoComponente <= 2
                            && puntosComponente
                                == largoComponente) {
                        rutaValida = false
                    }
                }
                guard rutaValida else {
                    throw Rechazo.danado(
                        "una ruta sale del paquete: \(textoSeguroAcotado(entrada.nombre, maximo: 256))")
                }
                total += entrada.datos.count
                guard total <= 512 << 20 else {
                    throw Rechazo.danado("el paquete es enorme")
                }
                // r149 (05-5): ruta construida una vez, no
                // appendPathComponent por componente (hasta
                // 20.000 entradas x 64 componentes, cada uno
                // reconstruyendo la ruta entera), como en el
                // escenificado de mods (r148, 06-4). Las
                // partes ya están juzgadas arriba: sin
                // vacíos, sin «.»/«..», sin barra inicial ni
                // invertida. Equivalencia de la URL así
                // construida sin verificar en dispositivo
                // (barra final/caracteres especiales), como
                // allí.
                let destino = URL(fileURLWithPath:
                    prefijoDestino
                        + (esCarpetaEntrada
                           ? String(
                               entrada.nombre.dropLast())
                           : entrada.nombre))
                let carpetaDestino =
                    esCarpetaEntrada
                    ? destino
                    : destino.deletingLastPathComponent()
                if carpetasCreadas.insert(
                    carpetaDestino.path).inserted {
                    try fm.createDirectory(
                        at: carpetaDestino,
                        withIntermediateDirectories: true)
                }
                if !esCarpetaEntrada {
                    // r243 (05-1): sin .atomic en la
                    // extracción .new recién creada: el
                    // temporal atómico duplicaba la
                    // entrada mayor (hasta 512 MiB)
                    // sobre el preflight, que cuenta
                    // cada entrada una vez, y el disco
                    // se llenaba a mitad pese a pasar
                    // el chequeo. Nadie lee .new hasta
                    // el intercambio; un corte lo
                    // retira entero en el catch.
                    try entrada.datos.write(to: destino)
                }
            }
            // Extracción completa: el marcador sale
            // antes de installed.json; morir entre
            // ambos deja un .new con manifiesto, que
            // el barrido ya reconocía (r246, 05-1).
            if marcadorPuesto {
                try fm.removeItem(at: marcadorExtraccion)
            }
            // JSON serializado: el origen (una URL del
            // catálogo) con comillas inyectaba claves.
            let marcaObj: [String: Any] = [
                "version": info.version, "tag": origen,
                "verified": verificado]
            let marca = try JSONSerialization.data(
                withJSONObject: marcaObj, options: [.sortedKeys])
            try marca.write(
                to: nuevo.appendingPathComponent("installed.json"),
                options: .atomic)
        } catch {
            try? fm.removeItem(at: nuevo)
            throw error
        }
        // Intercambio: activo -> .old -> archivo de versiones,
        // .new -> activo. Si el renombrado final falla, el .old
        // vuelve a su sitio: nunca queda «sin companion» por esto.
        if fm.fileExists(atPath: activo.path) {
            do {
                try fm.moveItem(at: activo, to: viejo)
            } catch {
                // r144 (05-9): si apartar el activo fallaba,
                // la extracción .new quedaba junto a él
                // hasta la siguiente instalación (el gemelo
                // del renombrado final, r143). El activo no
                // se tocó; la extracción sí se retira.
                try? fm.removeItem(at: nuevo)
                throw Rechazo.danado(
                    "no se pudo apartar el companion actual")
            }
        }
        do {
            try fm.moveItem(at: nuevo, to: activo)
        } catch {
            if fm.fileExists(atPath: viejo.path) {
                try? fm.moveItem(at: viejo, to: activo)
            }
            // r143 (05-8): la extracción .new quedaba junto
            // al activo repuesto hasta la siguiente
            // instalación; es de esta instalación fallida,
            // se retira como en el catch de extracción.
            try? fm.removeItem(at: nuevo)
            throw Rechazo.danado("no se pudo activar el paquete")
        }
        if fm.fileExists(atPath: viejo.path)
            || PartidasJuegoView.esEnlace(viejo) {
            // Si el archivado falla, el .old se
            // queda junto al activo nuevo (r108,
            // 05-6): la próxima instalación lo
            // reintenta antes de borrarlo y
            // «quitar» también lo archiva o falla
            // diciéndolo. Antes todo era try? y la
            // versión anterior desaparecía en la
            // siguiente instalación sin decirlo.
            _ = archivarVersionAnterior(
                raiz: raiz, paquete: paquete,
                viejo: viejo)
        }
        return info
    }

    struct InstaladoEnDisco: Equatable {
        let nombre: String
        let version: String?
        let carpeta: URL
        var texto: String {
            version.map { "\(nombre) \($0)" } ?? nombre
        }
    }

    /// El companion activo de este juego según el disco, no según
    /// el registro guardado: carpetas de packs/peanuts cuyo
    /// manifiesto nombra este title ID. Si se borró a mano o se
    /// instaló fuera de esta pantalla, esto lo dice tal cual.
    /// Hijos de la raíz examinados con tope, sin asignar
    /// ni ordenar todos: contentsOfDirectory(...).sorted()
    /// .prefix(4096) cargaba millones de hijos antes del
    /// corte. Se examinan 4096 y se ordenan esos; un
    /// companion entre más carpetas ajenas puede quedar
    /// fuera, como ya declaraba el tope.
    private static func hijosRaiz(_ raiz: URL) -> [URL] {
        // r182 (05-10): pares (nombre, hijo) con reserva
        // acotada, ordenados en el sitio; sin arrays de
        // nombres ni de indices intermedios.
        var pares: [(nombre: String, hijo: URL)] = []
        pares.reserveCapacity(1024)
        let enumerador = FileManager.default.enumerator(
            at: raiz, includingPropertiesForKeys: nil)
        while let hijo = enumerador?.nextObject() as? URL,
              pares.count < 4096 {
            enumerador?.skipDescendants()
            pares.append((hijo.lastPathComponent, hijo))
        }
        // Orden de bytes, como el strcmp del runtime
        // (r106, 05-6): con dos activos del mismo juego
        // la app enseñaba/actualizaba el primero en
        // UTF-16 y el motor cargaba el primero en bytes.
        // r152 (05-6): el comparador pedía lastPathComponent
        // (y su utf8) en cada comparación de los hasta 4.096
        // hijos. Nombre una vez por hijo; mismo orden de
        // bytes y ordenación estable como antes.
        // r165 (05-8): Array(utf8) copiaba el nombre
        // de cada hijo (4.096) y dos map construían
        // tuplas y la lista final; índices estables
        // sobre los nombres, mismo orden de bytes.
        pares.sort {
            $0.nombre.utf8
                .lexicographicallyPrecedes($1.nombre.utf8)
        }
        return pares.map(\.hijo)
    }

    /// dualscreen carpeta real, no enlace
    /// (r108, 05-2): textoPrefijo sigue el
    /// componente intermedio y un dualscreen
    /// enlace cargaba el manifiesto (y el
    /// runtime, las páginas) de fuera de la
    /// raíz enseñándolo como instalado normal.
    private static func dualscreenReal(
        _ carpeta: URL) -> Bool {
        let dual = carpeta.appendingPathComponent(
            "dualscreen", isDirectory: true)
        return !PartidasJuegoView.esEnlace(dual)
            && (try? dual.resourceValues(
                    forKeys: [.isDirectoryKey]))?
                .isDirectory == true
    }

    /// r246 (05-1): extracción cortada antes de que
    /// entrara dualscreen/manifest.json: el .new no
    /// casaba esDeEste y ni la reparación al relanzar
    /// ni «quitar» lo barrían (hasta 512 MiB para
    /// siempre si no se reinstalaba). Instalar deja
    /// este marcador con el title ID antes de la
    /// primera entrada y lo retira al completar; con
    /// él, el .new es de este juego aunque el
    /// manifiesto aún no haya entrado.
    private static let marcaExtraccion =
        ".peanuts-extrayendo"

    private static func extraccionCortadaDe(
        _ carpeta: URL, titleID: String) -> Bool {
        !PartidasJuegoView.esEnlace(carpeta)
            && textoPrefijo(
                carpeta.appendingPathComponent(
                    marcaExtraccion),
                maximo: 64)?.lowercased()
                == titleID.lowercased()
    }

    /// Archiva un .old en
    /// .peanuts-versions/<paquete>/<versión>/ y
    /// dice si llegó (r108, 05-6). Un enlace
    /// .old solo se retira él; un enlace en el
    /// archivo de versiones no se sigue ni se
    /// borra el .old por ello: se conserva para
    /// reintentarlo. La versión nombra una
    /// carpeta: una guardada con «../../»
    /// borraba fuera del archivo al hacer
    /// removeItem del destino.
    private static func archivarVersionAnterior(
        raiz: URL, paquete: String, viejo: URL) -> Bool {
        // r144 (05-10): un paquete vacío («.old» a secas)
        // archivaba bajo .peanuts-versions/<versión>,
        // contaminando la raíz del archivo; «.»/«..» o una
        // barra salían de él. Sin nombre no hay archivo.
        guard !paquete.isEmpty, paquete != ".",
              paquete != "..", !paquete.contains("/")
        else { return false }
        let fm = FileManager.default
        // r186 (05-4): esEnlace (lstat) se repetía
        // en el guard y en el juicio siguiente con
        // un enlace roto; una vez, mismo veredicto.
        let viejoEsEnlace =
            PartidasJuegoView.esEnlace(viejo)
        // r187 (05-4): viejo.path se reconstruía en el
        // guard, tras retirar el enlace y al final; una
        // vez, mismos juicios sobre disco.
        let rutaViejo = viejo.path
        guard fm.fileExists(atPath: rutaViejo)
                || viejoEsEnlace
        else { return true }
        if viejoEsEnlace {
            try? fm.removeItem(at: viejo)
            return !fm.fileExists(atPath: rutaViejo)
                && !PartidasJuegoView.esEnlace(viejo)
        }
        let cruda = versionInstalada(en: viejo)
            ?? "anterior"
        let versionVieja =
            ModKits.esVersionCompanion(cruda)
            && !cruda.contains("..") ? cruda : "anterior"
        let versiones = raiz.appendingPathComponent(
            ".peanuts-versions", isDirectory: true)
        let carpetaPaquete = versiones
            .appendingPathComponent(paquete,
                                    isDirectory: true)
        let archivo = carpetaPaquete
            .appendingPathComponent(versionVieja,
                                    isDirectory: true)
        guard !PartidasJuegoView.esEnlace(versiones),
              !PartidasJuegoView.esEnlace(carpetaPaquete)
        else { return false }
        do {
            try fm.createDirectory(
                at: carpetaPaquete,
                withIntermediateDirectories: true)
        } catch { return false }
        guard !PartidasJuegoView.esEnlace(versiones),
              !PartidasJuegoView.esEnlace(carpetaPaquete),
              (try? carpetaPaquete.resourceValues(
                    forKeys: [.isDirectoryKey]))?
                .isDirectory == true
        else { return false }
        // Sin borrar la archivada de la misma versión
        // (r109, 05-4): se borraba entera antes de
        // mover y, si el movimiento fallaba, se
        // perdía la archivada; y si salía bien, la
        // anterior de esa versión desaparecía sin
        // decirlo. La nueva entra con sufijo libre.
        var destinoArchivo = archivo
        var sufijoArchivo = 2
        // r187 (05-5): destinoArchivo.path se reconstruía
        // por vuelta del sufijo (hasta 1.000) y otra vez
        // al final sobre el mismo destino; se lleva con
        // él, mismos juicios sobre disco.
        var rutaDestinoArchivo = destinoArchivo.path
        while fm.fileExists(atPath: rutaDestinoArchivo)
                || PartidasJuegoView.esEnlace(
                    destinoArchivo) {
            destinoArchivo = carpetaPaquete
                .appendingPathComponent(
                    "\(versionVieja) (\(sufijoArchivo))",
                    isDirectory: true)
            rutaDestinoArchivo = destinoArchivo.path
            sufijoArchivo += 1
            guard sufijoArchivo <= 1000 else { return false }
        }
        try? fm.moveItem(at: viejo, to: destinoArchivo)
        return !fm.fileExists(atPath: rutaViejo)
            && !PartidasJuegoView.esEnlace(viejo)
            && fm.fileExists(atPath: rutaDestinoArchivo)
    }

    static func instaladoEnDisco(titleID: String)
        -> InstaladoEnDisco? {
        // La reparación mueve carpetas: solo bajo el mismo
        // cerrojo que instalar/quitar. Instalar va en una
        // tarea separada y refrescar la página a mitad del
        // intercambio veía «sin activo», devolvía el .old a
        // su sitio y el renombrado del .new fallaba contra
        // él, dejando la instalación a medias. Si hay una
        // operación en curso se lee sin reparar.
        if adquirirOperacion() {
            defer { liberarOperacion() }
            return instaladoEnDiscoInterno(
                titleID: titleID, reparar: true)
        }
        return instaladoEnDiscoInterno(
            titleID: titleID, reparar: false)
    }

    /// ¿Queda companion de este juego en disco, activo
    /// o archivado? nil = no se puede saber (sin raíz o
    /// raíz enlace: instaladoEnDisco da nil igual que
    /// sin companion, r244). r260 (05-4): quitar el
    /// juego solo declaraba el activo (r258 05-1); con
    /// solo archivadas en .peanuts-versions, o la raíz
    /// enlace, quedaba en el iPhone sin decirlo.
    static func quedaEnDisco(titleID: String) -> Bool? {
        guard let raiz = raizInstalacion, !raizEsEnlace
        else { return nil }
        if instaladoEnDisco(titleID: titleID) != nil {
            return true
        }
        let versiones = raiz.appendingPathComponent(
            ".peanuts-versions", isDirectory: true)
        guard !PartidasJuegoView.esEnlace(versiones)
        else { return nil }
        // <paquete>/<versión>/dualscreen/manifest.json,
        // acotado como el escaneo de la raíz.
        var miradas = 0
        for paquete in hijosRaiz(versiones)
        where !PartidasJuegoView.esEnlace(paquete) {
            for version in hijosRaiz(paquete)
            where !PartidasJuegoView.esEnlace(version) {
                miradas += 1
                if miradas > 4096 { return nil }
                if dualscreenReal(version),
                   textoPrefijo(
                       version.appendingPathComponent(
                           "dualscreen/manifest.json"),
                       maximo: 4095).map({
                           tituloManifiestoEs(
                               $0, titleID: titleID)
                       }) == true {
                    return true
                }
            }
        }
        return false
    }

    /// Con `reparar`, el llamante ya tiene el cerrojo de
    /// operación (instalar/descargar o el envoltorio de
    /// arriba): nadie más mueve carpetas a la vez.
    private static func instaladoEnDiscoInterno(
        titleID: String, reparar: Bool) -> InstaladoEnDisco? {
        guard let raiz = raizInstalacion, !raizEsEnlace
        else { return nil }
        // Intercambio interrumpido entre los dos renombrados:
        // sin activo de este juego, su .old vuelve antes de
        // decir «sin companion» (la reparación solo corría
        // al instalar otro).
        let fm = FileManager.default
        // Hijos examinados con tope y orden determinista:
        // packs/peanuts es visible y miles de carpetas
        // colgaban la página al aparecer (cada una lee su
        // manifiesto). Un companion real entre miles de
        // carpetas ajenas puede quedar fuera: se prefiere
        // eso a colgar cada visita.
        // Una enumeración y un manifiesto por carpeta
        // (r92): con reparar se enumeraba y ordenaba
        // la raíz dos veces y se releía el manifiesto
        // de cada candidata —miles de aperturas por
        // visita sin companion—. La lista es la misma
        // y esDeEste se recuerda por ruta; si la
        // reparación mueve un .old, su entrada pasa a
        // ser el activo (era el único posible: no
        // había activo) y su veredicto ya se sabe.
        var hijos = hijosRaiz(raiz)
        var esDeEsteCache: [String: Bool] = [:]
        // r139 (05-9): un veredicto por hijo de la raíz.
        // r183 (05-10): reservaba por los hasta 4.096 hijos
        // aunque el juicio pare en el primer activo.
        esDeEsteCache.reserveCapacity(min(hijos.count, 1024))
        func esDeEste(_ carpeta: URL) -> Bool {
            // r186 (05-3): carpeta.path se reconstruía
            // para leer y para guardar la caché por
            // hijo sin veredicto (hasta 4.096); una vez.
            let rutaCarpeta = carpeta.path
            if let sabido = esDeEsteCache[rutaCarpeta] {
                return sabido
            }
            // Un activo/.old enlace no es el paquete:
            // seguirlo enseñaba (y la reparación
            // activaba) la carpeta apuntada.
            let veredicto = !PartidasJuegoView
                    .esEnlace(carpeta)
                && dualscreenReal(carpeta)
                && textoPrefijo(
                    carpeta.appendingPathComponent(
                        "dualscreen/manifest.json"),
                    maximo: 4095).map {
                        tituloManifiestoEs(
                            $0, titleID: titleID)
                    } == true
            esDeEsteCache[rutaCarpeta] = veredicto
            return veredicto
        }
        if reparar {
            // r206 (05-2/05-3): la extracción cortada (.new
            // de este juego, hasta 512 MiB) y el .old sin
            // archivar junto al activo solo se limpiaban al
            // instalar o quitar otra vez; al relanzar se
            // quedaban en packs/peanuts para siempre si el
            // jugador no repetía ninguna de las dos. Bajo el
            // cerrojo de operación, el .new de este juego se
            // retira (su fuente sigue en el zip/catálogo) y
            // el .old con activo presente se archiva, como
            // al instalar; sin activo, el .old es la
            // recuperación de abajo y no se toca aquí.
            let hayActivoPrevio = hijos.contains { hijo in
                let nombre = hijo.lastPathComponent
                return !nombre.hasPrefix(".")
                    && !nombre.hasSuffix(".new")
                    && !nombre.hasSuffix(".old")
                    && esDeEste(hijo)
            }
            for hijo in hijos {
                let nombre = hijo.lastPathComponent
                guard nombre.hasSuffix(".new")
                        || nombre.hasSuffix(".old"),
                      nombre.prefix(5).count > 4,
                      !nombre.hasPrefix("."),
                      esDeEste(hijo)
                        || (nombre.hasSuffix(".new")
                            && extraccionCortadaDe(
                                hijo, titleID: titleID))
                else { continue }
                if nombre.hasSuffix(".new") {
                    try? fm.removeItem(at: hijo)
                } else if hayActivoPrevio {
                    _ = archivarVersionAnterior(
                        raiz: raiz,
                        paquete: String(nombre.dropLast(4)),
                        viejo: hijo)
                }
            }
            // r153 (05-7): lastPathComponent se pedía tres
            // veces por hijo en cada juicio (hasta 4.096
            // hijos de la raíz, en instalado y en quitar);
            // el nombre, una vez por hijo, con el mismo
            // orden de juicios y de esDeEste.
            // r173 (05-9): el bucle final re-recorría
            // los hasta 4.096 hijos (nombre y sufijos
            // otra vez) hasta el activo que este juicio
            // ya encontró; su índice basta, mismo
            // activo (nadie mueve nada entre ambos).
            var indiceActivo: Int?
            for (i, hijo) in hijos.enumerated() {
                let nombre = hijo.lastPathComponent
                if !nombre.hasPrefix("."),
                   !nombre.hasSuffix(".new"),
                   !nombre.hasSuffix(".old"),
                   esDeEste(hijo) {
                    indiceActivo = i
                    break
                }
            }
            if let indiceActivo {
                hijos = [hijos[indiceActivo]]
            } else {
                for (i, hijo) in hijos.enumerated() {
                    // r144 (05-10): «.old» a secas (o «..old»)
                    // con manifiesto de este juego entraba
                    // primero —ordena antes que cualquier
                    // paquete— y su «activo» era la raíz, así
                    // que el break dejaba sin reparar el .old
                    // de verdad. La base ha de ser un paquete:
                    // no vacía ni con punto delante, como el
                    // activo que se busca arriba.
                    // r154 (05-9): el where pedía
                    // lastPathComponent y el cuerpo otra vez
                    // por hijo (hasta 4.096); nombre una vez,
                    // mismo orden y mismo break.
                    let nombre = hijo.lastPathComponent
                    guard nombre.hasSuffix(".old") else {
                        continue
                    }
                    guard nombre.prefix(5).count > 4, // r165 (05-9): count contaba grafemas del nombre entero por hijo
                          !nombre.hasPrefix("."),
                          esDeEste(hijo) else { continue }
                    let activo = raiz.appendingPathComponent(
                        String(nombre.dropLast(4)),
                        isDirectory: true)
                    // r188 (05-7): activo.path tres veces en
                    // la reparacion; una, mismos juicios.
                    let rutaActivo = activo.path
                    if !fm.fileExists(atPath: rutaActivo) {
                        try? fm.moveItem(at: hijo, to: activo)
                        if fm.fileExists(atPath: rutaActivo),
                           !PartidasJuegoView.esEnlace(activo) {
                            hijos[i] = activo
                            esDeEsteCache[rutaActivo] = true
                            break
                        }
                    }
                    // r228 (05-2): el break era incondicional:
                    // con el nombre del activo ocupado por un
                    // enlace roto (fileExists falso, el traslado
                    // falla) o por otra carpeta, este .old no
                    // subia y ningun otro .old reparable se
                    // probaba, diciendo «sin companion» con uno
                    // usable al lado. Solo se para al reparar;
                    // el enlace ajeno no se borra sin mas.
                }
            }
        }
        for hijo in hijos {
            let nombreHijo = hijo.lastPathComponent
            guard !nombreHijo.hasPrefix("."),
                  !nombreHijo.hasSuffix(".new"),
                  !nombreHijo.hasSuffix(".old"),
                  esDeEste(hijo) else { continue }
            var nombre = ModsYTrucosAplicados
                .nombreVisibleSeguro(textoAcotado(
                    nombreHijo, maximo: 128))
            // r262 (05-1): carpeta de solo invisibles
            // (puesta en Archivos) y package.json sin
            // nombre visible: la fila salía en blanco,
            // como el name de arriba. Mismo defecto.
            if enBlancoVisible(nombre) {
                nombre = "DualScreen-\(titleID)"
            }
            if let paquete = textoPrefijo(
                hijo.appendingPathComponent("package.json")),
               let delPaquete = campo(paquete, "name") {
                // r256 (05-1): idem el nombre: uno de
                // solo invisibles pisaba el de la
                // carpeta con un blanco.
                let seguro = ModsYTrucosAplicados
                    .nombreVisibleSeguro(textoAcotado(
                        delPaquete, maximo: 128))
                if !enBlancoVisible(seguro) {
                    nombre = seguro
                }
            }
            return InstaladoEnDisco(
                nombre: nombre,
                version: versionInstalada(en: hijo),
                carpeta: hijo)
        }
        return nil
    }

    /// Quita el companion activo de este juego (solo carpetas cuyo
    /// manifiesto nombra este title ID; las archivadas se quedan).
    /// Devuelve cuántas carpetas se quitaron de verdad
    /// (comprobado en disco; -1 si alguna sigue ahí) y
    /// cuántos enlaces se retiraron: un activo enlace
    /// no se enseña como instalado (esDeEste los
    /// excluye) y contarlo como carpeta quitada decía
    /// «quitado de disco» de lo que solo era el enlace
    /// (r107, 05-4; el motor ya no lo carga).
    @discardableResult
    static func quitar(titleID: String)
        -> (quitadas: Int, enlaces: Int) {
        guard adquirirOperacion() else {
            return (quitadas: -1, enlaces: 0)
        }
        defer { liberarOperacion() }
        // r244 (05-3): sin raíz usable (enlace o sin
        // dónde) no es «no había nada»: instaladoEnDisco
        // también devuelve nil ahí y la página limpiaba
        // el registro diciendo que no había companion,
        // con su carpeta quizá tras el enlace. Fallo
        // (-1), como instalar rechaza esa misma raíz.
        guard let raiz = raizInstalacion, !raizEsEnlace
        else { return (quitadas: -1, enlaces: 0) }
        let hijos = hijosRaiz(raiz)
        var quitadas = 0
        var enlaces = 0
        var fallo = false
        // r263 (05-2): marcador de borrado en curso,
        // junto a la carpeta y no dentro: morir a
        // mitad de retirar el activo/.new podía
        // llevarse antes su manifiesto (o el
        // marcador de extracción) y la carpeta
        // parcial ya no se reconocía como de este
        // juego al reintentar quitar: quedaba para
        // siempre, «sin companion» y con su sitio
        // ocupado al reinstalar. El nombre lleva
        // una huella corta del de la carpeta (un
        // paquete de 251 bytes no admite prefijo) y
        // el contenido nombra juego y carpeta; un
        // manifiesto legible de otro juego manda
        // sobre el marcador y no se toca nada.
        func marcadorQuitar(_ nombre: String) -> URL {
            raiz.appendingPathComponent(
                ".quitando-"
                    + ModKits.sha256Hex(
                        Data(nombre.utf8)).prefix(16))
        }
        func marcadorQuitarVale(_ nombre: String) -> Bool {
            let marcador = marcadorQuitar(nombre)
            return !PartidasJuegoView.esEnlace(marcador)
                && textoPrefijo(marcador, maximo: 1024)
                    == titleID.lowercased()
                        + "\n" + nombre + "\n"
        }
        // Marcador sin su carpeta: el borrado
        // entró y el corte fue antes de retirarlo.
        // r268 (05-3): la carpeta se mira en disco,
        // no en la lista de hijos: hijosRaiz corta
        // en 4.096 y una carpeta tras el corte
        // contaba ausente, asi que su marcador se
        // borraba y el borrado cortado de esa
        // carpeta ya no se reconocia al reintentar.
        for hijo in hijos
        where hijo.lastPathComponent
            .hasPrefix(".quitando-") {
            guard let texto = textoPrefijo(
                    hijo, maximo: 1024),
                  texto.hasPrefix(
                      titleID.lowercased() + "\n")
            else { continue }
            guard texto.hasSuffix("\n") else { continue }
            let nombre = String(
                texto.dropFirst(
                    titleID.count + 1).dropLast())
            let carpetaSigue =
                PartidasJuegoView.componenteSeguro(nombre)
                && (FileManager.default.fileExists(
                        atPath: raiz
                            .appendingPathComponent(nombre)
                            .path)
                    || PartidasJuegoView.esEnlace(
                        raiz.appendingPathComponent(
                            nombre)))
            if !nombre.isEmpty, !nombre.contains("\n"),
               !carpetaSigue {
                _ = borrarSoloArchivo(hijo)
            }
        }
        // También .new/.old de este juego: un .old que queda
        // resucita en la reparación de la próxima instalación
        // (Installer.remove los borra). Las archivadas en
        // .peanuts-versions se quedan, como se declara.
        // r206 (05-1): en orden de bytes el activo va antes
        // que su .new/.old; morir tras borrarlo y antes de
        // archivar el .old dejaba la reparación de al
        // relanzar resucitando la versión anterior como
        // activo, deshaciendo el «quitar». Primero se
        // archivan/retiran .old y .new y el activo va el
        // último: un corte deja, como mucho, el activo
        // todavía puesto para quitarlo otra vez.
        let ordenQuitar = hijos.filter {
            $0.lastPathComponent.hasSuffix(".old")
                || $0.lastPathComponent.hasSuffix(".new")
        } + hijos.filter {
            !$0.lastPathComponent.hasSuffix(".old")
                && !$0.lastPathComponent.hasSuffix(".new")
        }
        for hijo in ordenQuitar {
            // r144 (05-10): «.old»/«.new» a secas no son la
            // extracción ni la versión anterior de ningún
            // paquete: quitarlos contaba una carpeta quitada
            // y el .old se archivaba sin paquete (ver
            // archivarVersionAnterior).
            let nombreHijo = hijo.lastPathComponent
            // r219 (05-4): si archivar el .old o retirar
            // el .new fallaba, el activo se borraba igual
            // y la reparación resucitaba el .old como
            // activo al consultar (o el aviso decía que
            // su carpeta seguía cuando solo quedaba la
            // extracción). Con un fallo previo el activo
            // no se toca: sigue puesto, el registro no
            // se limpia y quitar se reintenta entero.
            if fallo,
               !nombreHijo.hasSuffix(".old"),
               !nombreHijo.hasSuffix(".new") {
                continue
            }
            // r188 (05-9): hasSuffix(".old") en el guard (con
            // punto) y otra vez tras el manifiesto; perezoso
            // cacheado, mismo veredicto y mismo orden.
            var nombreEsOld: Bool?
            func esOld() -> Bool {
                if let nombreEsOld { return nombreEsOld }
                let valor = nombreHijo.hasSuffix(".old")
                nombreEsOld = valor
                return valor
            }
            guard !nombreHijo.hasPrefix(".")
                || ((nombreHijo.hasSuffix(".new")
                        || esOld())
                    && nombreHijo.prefix(5).count > 4 // r165 (05-9)
                    && !nombreHijo.dropLast(4)
                        .hasPrefix(".")) else { continue }
            let manifiesto = hijo.appendingPathComponent(
                "dualscreen/manifest.json")
            // dualscreen real (r108, 05-2): con
            // enlace intermedio el manifiesto de
            // fuera no nombra esta carpeta.
            // r246 (05-1): o la extracción cortada
            // con su marcador, aún sin manifiesto.
            let textoManifiesto = dualscreenReal(hijo)
                ? textoPrefijo(manifiesto, maximo: 4095)
                : nil
            let manifiestoEs = textoManifiesto.map {
                    tituloManifiestoEs(
                        $0, titleID: titleID)
                } == true
            // r263 (05-2): con manifiesto legible
            // que no nombra este juego el marcador
            // no manda; sin manifiesto (se lo llevó
            // el borrado cortado) sí nombra la
            // carpeta parcial que hay que terminar.
            guard manifiestoEs
                    || (nombreHijo.hasSuffix(".new")
                        && extraccionCortadaDe(
                            hijo, titleID: titleID))
                    || (textoManifiesto == nil
                        && marcadorQuitarVale(nombreHijo))
            else { continue }
            let esEnlace = PartidasJuegoView.esEnlace(hijo)
            if esOld(),
               !esEnlace {
                // El .old sin archivar es la
                // versión anterior (r108, 05-6):
                // entra en .peanuts-versions (que
                // «quitar» conserva) o se queda y
                // se dice que no se pudo quitar.
                let paquete = String(
                    nombreHijo.dropLast(4))
                if archivarVersionAnterior(
                       raiz: raiz, paquete: paquete,
                       viejo: hijo) {
                    quitadas += 1
                } else {
                    fallo = true
                }
                continue
            }
            // r263 (05-2): el marcador entra antes
            // de retirar una carpeta de verdad (un
            // enlace se retira de una pieza); sin
            // marcador no se borra a ciegas.
            if !esEnlace,
               (try? Data(
                    (titleID.lowercased() + "\n"
                        + nombreHijo + "\n").utf8)
                    .write(
                        to: marcadorQuitar(nombreHijo),
                        options: .atomic)) == nil {
                fallo = true
                continue
            }
            try? FileManager.default.removeItem(at: hijo)
            if FileManager.default.fileExists(atPath: hijo.path)
                || PartidasJuegoView.esEnlace(hijo) {
                fallo = true
            } else if esEnlace {
                enlaces += 1
            } else {
                // Si no se deja retirar, el barrido
                // de arriba lo limpia al reintentar:
                // su carpeta ya no está.
                _ = borrarSoloArchivo(
                    marcadorQuitar(nombreHijo))
                quitadas += 1
            }
        }
        return (quitadas: fallo ? -1 : quitadas,
                enlaces: enlaces)
    }

    /// «Mostrar el companion» apagado emite PN_COMPANION=off en
    /// el entorno extra (peanuts.c: sin paquete que buscar, ni
    /// página ni error de carga); encendido retira esa línea.
    /// Un PN_COMPANION manual con otro valor no se pisa: manda
    /// él y se dice. Devuelve el estado para la pantalla.
    @MainActor // r205 (05-6): toca Tienda (@MainActor)
    static func sincronizarLineaArranque(tienda: Tienda,
                                         juegoID: String) -> String {
        guard let ajustes = tienda.ajustesDeJuego(id: juegoID) else {
            return "Este juego no está en la biblioteca: no hay "
                + "entorno extra donde emitir PN_COMPANION."
        }
        let mostrar = ajustes.wrappedValue.panelCompanion
        var lineas = ModKits.trozosEnv(
            ajustes.wrappedValue.entornoExtra)
        var manual: String?
        let lineasAntes = lineas.count
        // r174 (05-3): filter copiaba el array de
        // líneas del entorno extra en cada
        // sincronización aunque ninguna se retirara;
        // las conservadas solo se materializan desde
        // la primera retirada, mismo manual y orden.
        var conservadas: [Substring]?
        // r267 (05-1): la linea propia exacta ya en su
        // sitio se repone en el, no al final: retirar y
        // reanadir la movia tras las de mods/trucos en
        // cada sincronizacion y las tres se perseguian
        // reescribiendo el entorno (y volcando el
        // estado) en cada arranque, sin cambio real.
        var offTotal = 0
        var indiceOffExacta: Int?
        for (indiceLinea, linea) in lineas.enumerated() {
            // trim() de Java, como lineasManuales (r69):
            // un PN_COMPANION con NBSP delante no manda
            // al arrancar y aquí contaba como manual; con
            // U+0001 manda y aquí no se veía.
            let limpia = ModKits.recortarJavaTrozo(linea)
            // «PN_COMPANION =off» también manda al
            // arrancar (lineasManuales recorta la clave
            // y lo reescribe): con hasPrefix pegado no
            // se veía aquí, «Mostrar» encendido decía
            // «permitido» con el companion apagado por
            // el manual, y apagado nuestra línea lo
            // pisaba sin decirlo (gemelo r44 de
            // clavesManualesEnArchivos). Con NUL la
            // línea se tira al fusionar: no cuenta
            // como manual, como en la página del juego.
            // El valor va tal cual tras el «=»: «= off»
            // no es el «off» exacto de peanuts.c.
            // El mismo juicio que valorEnv (r90): a
            // mano se escaneaba la línea entera (NUL y
            // primer «=») y se copiaba la clave por
            // línea, con un entorno extra de megas en
            // una línea en cada sincronización.
            guard let valor = ModsYTrucosAplicados
                    .valorEnv(limpia, clave: "PN_COMPANION")
            else {
                conservadas?.append(linea)
                continue
            }
            if valor == "off" {
                offTotal += 1
                if linea == "PN_COMPANION=off" {
                    indiceOffExacta = indiceLinea
                }
                if conservadas == nil {
                    conservadas = Array(
                        lineas[..<indiceLinea])
                }
                continue
            }
            manual = valor
            conservadas?.append(linea)
        }
        if let conservadas { lineas = conservadas }
        // Manual fuera del entorno extra también manda:
        // env-<title ID>.txt va después y un PN_COMPANION
        // ahí cargaba el companion con «Mostrar» apagado
        // diciendo que no se cargaba ninguno (y al revés
        // con interruptores/env.txt, que nuestra línea
        // pisaba).
        // env-<title ID>.txt va DESPUÉS del entorno
        // extra al fusionar: su manual gana también
        // a uno del entorno extra, y el estado decía
        // el del extra como si mandara él (r44).
        // Interruptores/env.txt van antes: esos solo
        // cuentan si el extra no fija la clave. Un
        // valor con NUL se tira al fusionar y no
        // manda, venga de donde venga.
        if let fuera = ModsYTrucosAplicados
               .manualFueraDelEntornoExtra(
                   clave: "PN_COMPANION", tienda: tienda,
                   juegoID: juegoID),
           !fuera.valor.utf8.contains(0),
           manual == nil || fuera.fuente.hasPrefix("env-") {
            manual = fuera.valor
        }
        var estado: String
        var cambio = lineas.count != lineasAntes
        if let manual {
            // Acotado (r92): un valor manual de megas
            // quedaba retenido e interpolado entero
            // en el estado de la pantalla.
            estado = "Tu PN_COMPANION="
                + "\(textoAcotado(manual, maximo: 128)) manual (entorno "
                + "extra, interruptores o archivo env) manda "
                + "al arrancar y no se ha pisado."
        } else if mostrar {
            estado = "Companion permitido al arrancar: el panel lo "
                + "muestra si hay paquete instalado para este juego."
        } else {
            if offTotal == 1, let indiceOffExacta {
                // Unica y exacta: vuelve a su indice
                // (todo lo anterior se conservo) y el
                // entorno queda como estaba.
                lineas.insert("PN_COMPANION=off",
                              at: indiceOffExacta)
                cambio = lineas.count != lineasAntes
            } else {
                lineas.append("PN_COMPANION=off")
                cambio = true
            }
            estado = "PN_COMPANION=off emitido: al arrancar no se "
                + "busca ni se carga ningún companion, aunque haya "
                + "uno instalado."
        }
        // Vacía de verdad (trim() de Java): una línea
        // de solo NBSP es texto del jugador y no se
        // borra del entorno extra al sincronizar (r69).
        if let nuevo = ModKits.reescribirEnv(
            lineas, cambio: cambio,
            original: ajustes.wrappedValue.entornoExtra) {
            ajustes.wrappedValue.entornoExtra = nuevo
            // r206 (05-4): la línea PN_COMPANION solo vivía
            // en el guardado con pausa de 400 ms; morir en
            // esa ventana perdía el cambio (y el interruptor
            // con él, mismo estado). Si la línea cambió, el
            // estado se vuelca ya, como al aplicar una
            // operación de partidas.
            tienda.guardarEstadoAhora()
        }
        return estado
    }

    /// Descarga un companion del catálogo a petición del jugador,
    /// lo valida entero (huella publicada y paquete), guarda el
    /// zip en Caches/companion/<title ID>/ (la caché del
    /// original; en Application Support cada versión dejaba
    /// hasta 256 MiB para siempre y nada lo volvía a leer) y
    /// lo instala activo donde el runtime lo busca.
    static func descargar(_ entrada: EntradaCatalogo) async throws -> Info {
        guard adquirirOperacion() else {
            throw Rechazo.danado(
                "ya hay una instalación o descarga de "
                + "companion en curso; espera a que termine")
        }
        defer { liberarOperacion() }
        // r203 (05-10): entrada.tamano se leia en
        // los dos juicios de tamano publicado de la
        // guarda; una vez, mismo veredicto.
        let tamanoEntrada = entrada.tamano
        // La entrada nombra carpetas y el archivo: sin
        // validar, un title/paquete/versión con «../» salía
        // de companion/<title ID>/ al guardar el zip.
        guard ModKits.esHexASCII(entrada.titleID,
                                 minimo: 16, maximo: 16),
              // r165 (05-1): utf8.count recorría
              // paquete/url enteros (de megas en una
              // entrada construida fuera del catálogo)
              // para juzgar el tope; prefix, mismo juicio.
              !entrada.paquete.isEmpty,
              entrada.paquete.utf8.prefix(65).count <= 64,
              entrada.paquete.utf8.allSatisfy({ b in
                  (48...57).contains(b)
                      || (65...90).contains(b)
                      || (97...122).contains(b) || b == 45
              }),
              // Sin versión en el nombre del activo
              // (<title ID>.dsmod.zip) el catálogo lo lista
              // igual: la versión sale del package.json al
              // leerlo, no se rechaza aquí por vacía.
              entrada.version.isEmpty
                  || ModKits.esVersionCompanion(
                      entrada.version),
              !entrada.version.contains(".."),
              // Un tamaño publicado imposible se rechaza sin
              // bajar: con el corte a 256 MiB se descargaban
              // enteros para fallar después por no coincidir.
              // Negativo también (r122, 05-8): pasaba el
              // «<=» y el «tamano <= 0» de después lo leía
              // como «sin tamaño publicado», bajando hasta
              // 256 MiB sin el corte que el catálogo declara.
              // Cero sigue siendo «no publicado».
              tamanoEntrada >= 0, // r203 (05-10)
              tamanoEntrada <= 256 << 20,
              // URL de longitud real (r87): la entrada
              // puede construirse fuera del catálogo
              // acotado y una de megas se parseaba y
              // viajaba en la petición tal cual.
              entrada.url.utf8.prefix(8193).count <= 8192, // r165 (05-1)
              let url = URL(string: entrada.url),
              url.scheme == "https",
              url.host == "github.com" else {
            throw Rechazo.danado("dirección no válida")
        }
        // r260 (05-3): la bajada de versión y el
        // instalado sin versión legible se rechazaban
        // en instalarInterno, tras bajar el zip entero
        // (hasta 256 MiB) y su .sha256: repetir la
        // entrada vieja lo bajaba todo para morir con
        // el mismo motivo, gemelo de r257 (05-1) con
        // el kit ya aquí. Con la versión de la entrada
        // conocida se juzga antes de bajar; sin ella
        // (sale del package.json) solo el instalado
        // ilegible, que instalar rechaza igual sea
        // cual sea la nueva. instalarInterno re-juzga
        // tras bajar, por si el disco cambió fuera.
        if let instaladaPrevia = instaladoEnDiscoInterno(
               titleID: entrada.titleID, reparar: true) {
            guard let versionPrevia = instaladaPrevia.version
            else {
                throw Rechazo.danado(
                    "ya hay un companion instalado para "
                    + "este juego pero no se lee su "
                    + "versión: no se instala encima sin "
                    + "poder comprobar que no es una "
                    + "bajada de versión")
            }
            if !entrada.version.isEmpty,
               ModKits.compararVersiones(
                   entrada.version, versionPrevia) < 0 {
                throw Rechazo.danado(
                    "es la versión \(entrada.version) y ya tienes la "
                    + "\(versionPrevia) instalada: no se baja de "
                    + "versión sin decirlo")
            }
        }
        // Sin huella publicada no se instala, como
        // Installer.verify, y se sabe antes de bajar el
        // zip: primero el digest, si no el activo
        // hermano .sha256 (parseSha256: el primer
        // 64-hex del texto); sin ninguno, rechazo.
        var sha = entrada.sha256.flatMap {
            (texto: String) -> String? in
            // r165 (05-2): utf8.count recorría una
            // huella guardada de megas entera para
            // juzgar == 64, allSatisfy iba por
            // grafemas y lowercased() copiaba; con 64
            // bytes, hex ASCII por bytes y plegado
            // A-F dan la misma huella o el mismo nil.
            guard texto.utf8.prefix(65).count == 64,
                  texto.utf8.allSatisfy({ b in
                      (48...57).contains(b)
                          || (65...70).contains(b)
                          || (97...102).contains(b)
                  }) else { return nil }
            return String(decoding: texto.utf8.lazy.map {
                $0 >= 65 && $0 <= 70 ? $0 + 32 : $0
            }, as: UTF8.self)
        }
        if sha == nil, let shaURLTexto = entrada.sha256URL,
           shaURLTexto.utf8.prefix(8193).count <= 8192, // r165 (05-2)
           let shaURL = URL(string: shaURLTexto),
           shaURL.scheme == "https",
           shaURL.host == "github.com" {
            var peticionSha = URLRequest(url: shaURL)
            peticionSha.timeoutInterval = 30
            peticionSha.setValue(
                "PeanutsNative-iOS",
                forHTTPHeaderField: "User-Agent")
            if let (datosSha, respuestaSha) = try? await ModKits
                .descargarAcotado(
                    peticionSha, maximo: 65536,
                    anfitriones: ["github.com",
                                  "objects.githubusercontent.com",
                                  "release-assets.githubusercontent.com"]),
               (respuestaSha as? HTTPURLResponse)?
                   .statusCode == 200 {
                let textoSha = ModKits.textoJavaUTF8(datosSha)
                sha = shaEnTexto(textoSha, conPrefijo: false)
            }
        }
        guard let sha else {
            throw Rechazo.danado(
                "el catálogo no publica su huella SHA-256: "
                + "no se instala sin verificar")
        }
        // r200 (05-10): titleID/version/paquete se
        // releian en el nombre, la instalacion y la
        // carpeta de cache de la descarga.
        let tituloEntrada = entrada.titleID
        let versionEntrada = entrada.version
        let nombre = versionEntrada.isEmpty
            ? "\(tituloEntrada).dsmod.zip"
            : "\(tituloEntrada)-\(entrada.paquete)"
                + "-\(versionEntrada).dsmod.zip"
        // r267 (05-2): el zip de la cache se escribia
        // tras instalar y nadie lo volvia a leer:
        // repetir la misma entrada bajaba hasta
        // 256 MiB otra vez aunque el zip guardado ya
        // casara tamano y huella publicados, como el
        // acierto de cache del kit del feed y el kit
        // de mods ya aqui (r257). Sin enlace en la
        // ruta y con la huella casada es el mismo
        // paquete; instalarInterno lo re-juzga entero
        // igual que el bajado.
        let datosEnCache: Data? = {
            guard let base = FileManager.default.urls(
                    for: .cachesDirectory,
                    in: .userDomainMask).first
            else { return nil }
            let carpeta = base.appendingPathComponent(
                "companion/\(tituloEntrada)",
                isDirectory: true)
            let archivo = carpeta
                .appendingPathComponent(nombre)
            guard !PartidasJuegoView.esEnlace(carpeta),
                  !PartidasJuegoView.esEnlace(
                      carpeta.deletingLastPathComponent()),
                  !PartidasJuegoView.esEnlace(archivo),
                  let guardados = archivo
                      .datosSiNoPasaDe(256 << 20),
                  tamanoEntrada <= 0
                      || guardados.count == tamanoEntrada,
                  ModKits.sha256Hex(guardados) == sha
            else { return nil }
            return guardados
        }()
        let datos: Data
        if let datosEnCache {
            datos = datosEnCache
        } else {
            var peticion = URLRequest(url: url)
            peticion.timeoutInterval = 60
            // Corte a los 256 MiB durante la transferencia y
            // redirecciones solo a GitHub: antes se bajaba a
            // disco sin tope y el tamaño se miraba después.
            // El tamaño publicado manda como tope si es válido:
            // bajar 256 MiB para un paquete de KiB era red y
            // memoria regaladas a un catálogo que miente.
            // r199 (05-9): tamano publicado tres veces
            // (tope, maximo y juicio tras bajar).
            // r205 (05-1): r203 ya lo ligaba arriba en el
            // mismo ambito; la segunda declaracion no
            // compilaba (invalid redeclaration).
            let maximoDescarga = (1...(256 << 20))
                .contains(tamanoEntrada)
                ? tamanoEntrada : 256 << 20
            let (bajados, respuesta) =
                try await ModKits.descargarAcotado(
                    peticion, maximo: maximoDescarga,
                    anfitriones: ["github.com",
                                  "objects.githubusercontent.com",
                                  "release-assets.githubusercontent.com"])
            guard (respuesta as? HTTPURLResponse)?
                      .statusCode == 200,
                  tamanoEntrada <= 0
                      || bajados.count == tamanoEntrada
            else {
                throw Rechazo.danado(
                    "la descarga no llegó entera")
            }
            guard ModKits.sha256Hex(bajados) == sha else { // r163 (05-8): sha ya baja (entrada y shaEnTexto)
                throw Rechazo.danado(
                    "no coincide con la huella publicada; se ha descartado")
            }
            datos = bajados
        }
        // Sin pre-leer: instalarInterno lee, decide e
        // instala con las mismas entradas infladas.
        let instalada = try instalarInterno(
            datos: datos, nombreArchivo: nombre,
            para: tituloEntrada, verificado: true,
            origen: entrada.url)
        // La caché del zip, después de instalar y sin que
        // su fallo deshaga lo instalado: escribirla antes
        // ocupaba hasta 256 MiB que la extracción también
        // necesitaba, y un fallo de caché se contaba como
        // instalación fallida sin haberla intentado.
        // r267 (05-2): de cache no se reescribe ni se
        // poda: ya estaba en su sitio verificado.
        if datosEnCache == nil,
           let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first {
            let carpeta = base.appendingPathComponent(
                "companion/\(tituloEntrada)", isDirectory: true)
            // Enlace: no se escribe el zip (hasta 256 MiB)
            // en la carpeta apuntada. También el ancestro
            // companion/: con él enlazado, la carpeta del
            // title ID es real pero vive fuera y la poda
            // borraba zips ajenos (r55, como carpetaPropia
            // de amiibo). Y solo se conserva la última
            // versión cacheada: cada versión nueva dejaba
            // su zip en Caches para siempre.
            // r143 (05-7): el enlace se juzgaba después de
            // crear, así que con companion/ enlazado la
            // carpeta del title ID ya había nacido dentro
            // del destino antes de negarse a escribir. Se
            // juzga antes de crear y otra vez después.
            // r186 (05-5): el padre se reconstruía
            // antes y después de crear; una vez, y
            // el juicio de enlace se repite igual.
            let padreCache =
                carpeta.deletingLastPathComponent()
            if !PartidasJuegoView.esEnlace(carpeta),
               !PartidasJuegoView.esEnlace(padreCache) {
                try? FileManager.default.createDirectory(
                    at: carpeta, withIntermediateDirectories: true)
            }
            if !PartidasJuegoView.esEnlace(carpeta),
               !PartidasJuegoView.esEnlace(padreCache) {
                // Escribir antes de podar (r110, 05-5): si la
                // escritura fallaba, la caché anterior ya se
                // había borrado y no quedaba ninguna.
                // r237 (05-2): sin preflight, con el disco casi
                // lleno la escritura atómica del zip (hasta
                // 256 MiB) consumía lo que quedara hasta
                // fallar. Si el libre conocido no cubre el zip
                // entero (el temporal atómico convive con la
                // caché anterior), no se escribe ni se poda y
                // lo instalado no se toca; sin dato del sistema
                // se sigue como hasta ahora.
                let libreCache = (try? base.resourceValues(
                        forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage
                let cabeCache = libreCache.map {
                    $0 >= Int64(datos.count) + 4096
                } ?? true
                let escrito = cabeCache && (try? datos.write(
                    to: carpeta.appendingPathComponent(nombre),
                    options: .atomic)) != nil
                if escrito,
                   let hijos = hijosSuperficiales(
                    carpeta, maximo: 256)?.hijos {
                    for hijo in hijos {
                        // r154 (05-10): lastPathComponent dos
                        // veces y pathExtension.lowercased()
                        // por hijo de la caché (hasta 256);
                        // nombre una vez y sufijo «.zip» sin
                        // caja ASCII (lo único que baja a
                        // «zip» como extensión, con base no
                        // vacía como pathExtension exige).
                        let nombreHijo = hijo.lastPathComponent
                        // r173 (05-8): Array(utf8) copiaba
                        // el nombre por hijo de la caché
                        // (hasta 256) para mirar sus 4
                        // bytes finales; sufijo de la
                        // vista, mismo veredicto.
                        let cola = Array(
                            nombreHijo.utf8.suffix(4))
                        guard nombreHijo != nombre,
                              nombreHijo.utf8.prefix(5).count > 4,
                              cola.count == 4,
                              cola[0] == 0x2E,
                              cola[1] == 0x7A || cola[1] == 0x5A,
                              cola[2] == 0x69 || cola[2] == 0x49,
                              cola[3] == 0x70 || cola[3] == 0x50
                        else { continue }
                        // Solo archivo: una carpeta «viejo.zip»
                        // se borraba recursiva al podar (r55).
                        borrarSoloArchivo(hijo)
                    }
                }
            }
        }
        return instalada
    }

    // MARK: Panel del runtime (dlsym)

    private typealias FnEstado = @convention(c) () -> Int32
    private typealias FnTamano = @convention(c)
        (UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Void
    private typealias FnFrame = @convention(c)
        (UnsafeMutableRawPointer?, Int32, Int32) -> Int32
    private typealias FnToque = @convention(c)
        (Int32, Float, Float, Int32) -> Void
    private typealias FnPanel = @convention(c) (Int32, Int32) -> Void
    private typealias FnPresente = @convention(c) (Int32) -> Void
    private typealias FnHaptico = @convention(c)
        (UnsafeMutablePointer<Float>?, UnsafeMutablePointer<Int32>?,
         UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
    // r124 (05-4): el host declara size_t en ambos
    // lados (nxhost_peanuts_snapshot); Int coincidía en
    // registro en 64 bits, pero no es la firma exacta.
    private typealias FnTexto = @convention(c)
        (UnsafeMutablePointer<CChar>?, UInt) -> UInt

    /// Handle del proceso, abierto una vez, como en
    /// AmiiboBase/LocalRed/PartidasMods: dlopen sin
    /// dlclose en cada símbolo sumaba una referencia
    /// por llamada, y frame() se pide cada 33 ms
    /// con el panel abierto (r96, el gemelo que
    /// quedaba de r36).
    nonisolated(unsafe) private static let procesoDlopen:
        UnsafeMutableRawPointer? = Darwin.dlopen(nil, RTLD_NOW) // r128 (05-10): qualified, as in PartidasMods

    private static func simbolo<T>(_ nombre: String, como tipo: T.Type) -> T? {
        guard let proceso = procesoDlopen,
              let direccion = Darwin.dlsym(proceso, nombre) else { return nil }
        return unsafeBitCast(direccion, to: T.self)
    }

    // r153 (05-9): frame() se pide cada 33 ms con el
    // panel abierto y hacía tres dlsym por sondeo; los
    // símbolos del proceso no cambian. Resueltos una vez.
    private static let fnFrameSize: FnTamano? =
        simbolo("nxhost_peanuts_frame_size", como: FnTamano.self)
    private static let fnFrame: FnFrame? =
        simbolo("nxhost_peanuts_frame", como: FnFrame.self)
    // r155 (05-9): el resto seguía con dlsym por llamada
    // —toque por evento táctil, háptico y snapshot por
    // sondeo del panel, estado/título por refresco—.
    // Como frame: símbolos del proceso, una vez.
    private typealias FnTitulo = @convention(c) () -> UInt64
    private static let fnEstado: FnEstado? =
        simbolo("nxhost_peanuts_rt_state", como: FnEstado.self)
    private static let fnTitulo: FnTitulo? =
        simbolo("nxhost_peanuts_rt_title", como: FnTitulo.self)
    private static let fnPanel: FnPanel? =
        simbolo("nxhost_peanuts_panel", como: FnPanel.self)
    private static let fnPresente: FnPresente? =
        simbolo("nxhost_peanuts_present", como: FnPresente.self)
    private static let fnToque: FnToque? =
        simbolo("nxhost_peanuts_touch", como: FnToque.self)
    private static let fnFrameAgain: FnSinArgs? =
        simbolo("nxhost_peanuts_frame_again", como: FnSinArgs.self)
    private static let fnHaptico: FnHaptico? =
        simbolo("nxhost_peanuts_haptic", como: FnHaptico.self)
    private static let fnSnapshot: FnTexto? =
        simbolo("nxhost_peanuts_snapshot", como: FnTexto.self)

    /// 0 aún decidiendo, 1 paquete cargado, 2 sin paquete para este
    /// juego, 3 paquete rechazado; -1 sin runtime en esta
    /// compilación.
    static func estadoRuntime() -> Int32 {
        fnEstado?() ?? -1 // r155 (05-9)
    }

    /// El título al que pertenece el companion cargado
    /// (r103), o nil si esta compilación no lo dice. El
    /// frame del host es un global del proceso sin dueño:
    /// la vista previa de otro juego pintaba y tocaba el
    /// companion del anterior mientras el proceso vivía,
    /// y sin caducidad desde r102.
    static func tituloRuntime() -> UInt64? {
        guard let titulo = fnTitulo // r155 (05-9)
        else { return nil }
        let valor = titulo()
        return valor == 0 ? nil : valor
    }

    /// Si el host aún guarda un frame del companion
    /// (r103). Cuando el runtime limpia su UI (página
    /// espejo del juego, o al destruirse) el host vacía
    /// el frame y su tamaño lee 0×0: el panel debe
    /// retirar la página anterior en vez de dejarla
    /// pintada y tocable, que con estado 1 ya no
    /// caducaba (r102). Sin símbolo, se supone que sí,
    /// como antes.
    static func hayFrameEnHost() -> Bool {
        guard let tamano = fnFrameSize // r155 (05-9)
        else { return true }
        var ancho: Int32 = 0
        var alto: Int32 = 0
        tamano(&ancho, &alto)
        return ancho > 0 && alto > 0
    }

    static func textoEstadoRuntime() -> String {
        switch estadoRuntime() {
        case 0: return "El companion está cargando."
        case 1: return "Companion en el panel."
        case 2: return "Sin companion para este juego: estadísticas "
            + "en vivo, como el original."
        case 3: return "El companion no cargó (su módulo nativo es de "
            + "Android y en iOS no se puede cargar, o el paquete no "
            + "vale para esta versión del juego)."
        default: return "El runtime companion no está en esta compilación."
        }
    }

    static func panel(ancho: Int, alto: Int) {
        // Int32(ancho) con un tamaño absurdo crasheaba; el
        // panel real nunca pasa de la pantalla. Sin
        // tamaño (antes del primer layout, frame a cero)
        // no se anuncia un panel de 0 o negativo al
        // motor (r98): el siguiente toque lo anuncia ya
        // con su tamaño de verdad.
        guard ancho > 0, alto > 0 else { return }
        fnPanel?(
            Int32(clamping: ancho), Int32(clamping: alto))
    }

    /// Anuncia la tarjeta del panel por su tamaño en
    /// puntos (r104): el host pide los píxeles reales
    /// de la vista de la página para que el runtime
    /// elija canvas/canvas_alt por su forma; anunciar
    /// el frame lo comparaba consigo mismo y la
    /// variante alternativa nunca entraba.
    static func panel(tamanoPuntos: CGSize) {
        // r197 (05-7): la escala (recorrido de escenas)
        // se buscaba antes de juzgar el tamaño; con un
        // tamaño inválido se pagaba para nada.
        guard tamanoPuntos.width > 0, tamanoPuntos.height > 0,
              tamanoPuntos.width.isFinite,
              tamanoPuntos.height.isFinite else { return }
        // r174 (05-4): compactMap materializaba el
        // array de escenas por llamada al panel; la
        // primera que casa, en el mismo orden de
        // iteración del conjunto, sin array.
        // r198 (05-9): el lazy+compactMap+first aun
        // armaba la cadena de iteradores por llamada
        // (cada layout/toque); recorrido directo,
        // misma primera escena y misma escala.
        var escala: CGFloat = 1
        for escena in UIApplication.shared.connectedScenes {
            if let escena = escena as? UIWindowScene,
               escena.session.role == .windowApplication {
                // r131 (01-1): con TV la primera puede
                // ser la externa; la del telefono es
                // windowApplication. r130 (01-9): la
                // escena, no UIScreen.main.
                escala = escena.screen.scale
                break
            }
        }
        // Finitos y acotados (r109, 05-6): un tamaño
        // infinito o enorme pasaba el > 0 y el Int()
        // de abajo atrapaba el proceso.
        guard escala > 0, escala.isFinite else { return }
        panel(ancho: Int(min(16384,
                             (tamanoPuntos.width * escala)
                                 .rounded())),
              alto: Int(min(16384,
                            (tamanoPuntos.height * escala)
                                .rounded())))
    }

    static func presente(_ mostrado: Bool) {
        fnPresente?(
            mostrado ? 1 : 0)
    }

    /// Toque de un dedo del panel (id por dedo, r102):
    /// el runtime es multitáctil (pn_rt_touch con
    /// finger_id; pinch y pan de dos dedos salen de
    /// los puntos crudos en UpdateGestures) y el panel
    /// solo mandaba el id 0, así que los gestos de dos
    /// dedos del original no existían en iOS.
    static func toque(id: Int32 = 0, x: Float, y: Float,
                      abajo: Bool) {
        // Coordenada no finita no va al motor (r98):
        // con el dibujado a cero antes del layout, el
        // llamador divide por su ancho y sale NaN/inf,
        // y ese Float entraba tal cual en el C del
        // companion. Un toque sin sitio no es un toque.
        guard x.isFinite, y.isFinite, id >= 0 else { return }
        fnToque?(
            id, x, y, abajo ? 1 : 0)
    }

    private typealias FnSinArgs = @convention(c) () -> Void
    private typealias FnEntero = @convention(c) () -> Int32
    private static let fnFrameNew: FnEntero? =
        simbolo("nxhost_peanuts_frame_new", como: FnEntero.self)

    /// Reentrega del último frame al (re)abrir el
    /// panel o volver a activa (r102): el runtime
    /// solo publica cuando la página cambia y el host
    /// consume el frame una vez, así que sin esto una
    /// página estática no volvía a pintarse nunca tras
    /// cerrar/abrir. nxhost_peanuts_frame_again existe
    /// para eso y nadie lo llamaba.
    static func reentregarFrame() {
        fnFrameAgain?() // r155 (05-9)
    }

    // r172 (05-9): el espacio de color se creaba por
    // frame (cada 33 ms con el panel abierto); una vez,
    // mismos píxeles.
    private static let espacioColorFrame =
        CGColorSpaceCreateDeviceRGB()
    // r189 (05-10): el CGBitmapInfo se construia por frame
    // (cada 33 ms); una vez, misma imagen.
    private static let bitmapInfoFrame = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.last.rawValue)

    /// El frame nuevo del companion como imagen, o nil si no hay
    /// página o no cambió.
    static func frame() -> UIImage? {
        guard let tamano = fnFrameSize,
              let frame = fnFrame
        else { return nil }
        var ancho: Int32 = 0
        var alto: Int32 = 0
        tamano(&ancho, &alto)
        // Tope de píxeles, no solo por lado: 4096×4096 son
        // 64 MiB por frame y se pide cada 33 ms con el
        // panel abierto (OOM en LiveContainer). El panel
        // real es una fracción de la pantalla del iPhone.
        // r188 (05-8): Int(ancho)/Int(alto) se repetian en
        // el tope, los bytes y la imagen por frame; una vez.
        let anchoInt = Int(ancho)
        let altoInt = Int(alto)
        guard ancho > 0, alto > 0, ancho <= 4096, alto <= 4096,
              anchoInt * altoInt <= 4_194_304
        else { return nil }
        // Sin frame nuevo no se reserva ni se pone a
        // cero el buffer entero en cada sondeo (r102:
        // a 33 ms eran varios MiB por sondeo con una
        // página estática). Si el símbolo no está en
        // esta compilación se sigue como antes.
        if let hayNuevo = fnFrameNew,
           hayNuevo() == 0 {
            return nil
        }
        // r134 (05-8): sin poner a cero hasta 16 MiB por frame;
        // frame() sobrescribe el lienzo entero si devuelve 1 y
        // si no se descarta. malloc+bytesNoCopy, sin copia extra.
        // r189 (05-10): anchoInt * 4 se repetia en bytes y
        // en bytesPerRow por frame; una vez.
        let bytesFila = anchoInt * 4
        let bytes = bytesFila * altoInt
        guard let memoria = Darwin.malloc(bytes) else { return nil }
        let nuevo = frame(memoria, ancho, alto)
        guard nuevo == 1 else {
            Darwin.free(memoria)
            return nil
        }
        let pixeles = Data(bytesNoCopy: memoria, count: bytes,
                           deallocator: .free)
        guard
              let proveedor = CGDataProvider(data: pixeles as CFData),
              let imagen = CGImage(
                  width: anchoInt, height: altoInt,
                  bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: bytesFila,
                  space: espacioColorFrame,
                  bitmapInfo: bitmapInfoFrame,
                  provider: proveedor, decode: nil,
                  shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: imagen)
    }

    /// Un pulso háptico pendiente del runtime, si lo
    /// hay, con todo su contrato: antes se tiraban
    /// respeto y clase y los llamadores vibraban
    /// ligero siempre, también con amplitud 0 o con
    /// la vibración de la app apagada (r65).
    static func hapticoPendiente()
        -> (amplitud: Float, ms: Int, respeto: Bool,
            clase: Int)? {
        guard let funcion = fnHaptico // r155 (05-9)
        else { return nil }
        var amplitud: Float = 0
        var ms: Int32 = 0
        var respeto: Int32 = 0
        var clase: Int32 = 0
        guard funcion(&amplitud, &ms, &respeto, &clase) == 1
        else { return nil }
        return (amplitud, Int(ms), respeto != 0, Int(clase))
    }

    /// Toca el pulso pendiente si toca: amplitud 0 no
    /// vibra; si el paquete pide respetar el
    /// interruptor del dispositivo, en iOS manda el
    /// de vibración de la app (sin API del sistema
    /// equivalente); Refused suena a error y Hold o
    /// un pulso largo/fuerte, pesado.
    static func tocarHaptico(vibracionApp: Bool) {
        // Duración negativa (r122, 05-9): el contrato del
        // host es ms >= 0 y un pulso con ms < 0 vibraba
        // igual (ligero, por no llegar a 80). Sin duración
        // válida no hay pulso que tocar.
        guard let pulso = hapticoPendiente() else { return }
        // r199 (05-10): amplitud cuatro veces por
        // pulso (finita, positiva, estilo, intensidad).
        let amplitudPulso = pulso.amplitud
        // r204 (05-6): ms/clase del pulso se releian
        // en la guarda y en el estilo por pulso.
        let msPulso = pulso.ms
        let clasePulso = pulso.clase
        guard amplitudPulso.isFinite, amplitudPulso > 0,
              msPulso >= 0,
              !pulso.respeto || vibracionApp else { return }
        if clasePulso == 6 {
            UINotificationFeedbackGenerator()
                .notificationOccurred(.error)
            return
        }
        let estilo: UIImpactFeedbackGenerator.FeedbackStyle =
            clasePulso == 7 || msPulso >= 80 // r204 (05-6)
                || amplitudPulso >= 0.75 ? .heavy
            : amplitudPulso >= 0.4 ? .medium : .light
        UIImpactFeedbackGenerator(style: estilo)
            .impactOccurred(intensity: CGFloat(
                min(1, amplitudPulso)))
    }

    /// Valores en vivo del juego (snapshot del host), clave=valor.
    static func valoresEnVivo() -> [String: String] {
        guard let funcion = fnSnapshot // r155 (05-9)
        else { return [:] }
        // r134 (05-9): sin inicializar; solo se lee el prefijo
        // que el motor dice haber escrito (largoCrudo).
        var largoCrudo: UInt = 0
        let buffer = [CChar](unsafeUninitializedCapacity: 8192) {
            puntero, inicializados in
            largoCrudo = funcion(puntero.baseAddress,
                                 UInt(puntero.count))
            inicializados = largoCrudo > 0
                ? Int(min(largoCrudo, UInt(puntero.count))) : 0
        }
        // El largo manda, como en salaDelMotor (r98):
        // con error del motor (<= 0) no hay valores, no
        // los de un buffer a medias.
        guard largoCrudo > 0 else { return [:] }
        // r124 (05-4): acotado antes de Int, como el
        // prefix de abajo ya acotaba al buffer.
        // r204 (05-7): buffer.count se releia en el
        // largo y en los dos juicios de ultima linea
        // por sondeo del panel; una vez.
        let cuentaBuffer = buffer.count
        let largo = Int(min(largoCrudo, UInt(cuentaBuffer)))
        var salida: [String: String] = [:]
        // r155 (05-10): prefix+prefix+map copiaba el
        // snapshot entero a un [UInt8] intermedio en cada
        // sondeo. El fin útil (primer NUL o largo) una
        // vez y decodificar del propio buffer; mismos
        // bytes (CChar y UInt8 comparten bits).
        let finUtil = buffer.prefix(largo)
            .firstIndex(of: 0) ?? largo
        // r205 (05-5, sospecha): baseAddress es
        // opcional y se pasaba como puntero a secas;
        // ligado antes, mismo texto (con finUtil > 0
        // el buffer no esta vacio).
        // r207 (05-2): ese puntero salía del cierre de
        // withUnsafeBufferPointer y se leía después,
        // cuando buffer ya no tenía otro uso y el
        // optimizador podía soltar su almacenamiento
        // antes de decodificar (uso tras liberación en
        // cada sondeo del panel). Decodificar dentro
        // del cierre, mismos bytes y sin copia previa;
        // finUtil == 0 (primer byte NUL) es texto vacío.
        let texto = finUtil == 0 ? "" : buffer
            .withUnsafeBufferPointer { puntero -> String in
                guard let base = puntero.baseAddress
                else { return "" }
                return String(decoding: UnsafeBufferPointer(
                    start: UnsafeRawPointer(base)
                        .assumingMemoryBound(to: UInt8.self),
                    count: finUtil), as: UTF8.self)
            }
        // r113 (05-10): a snapshot longer than the buffer was cut
        // mid-line and the partial last line parsed as a whole
        // value. If it filled the buffer and does not end in a
        // newline, the last line is incomplete: drop it.
        // r123 (05-1): the host truncates to n - 1 for its NUL,
        // so largo never reaches buffer.count and the guard
        // above never fired; a full buffer is count - 1.
        // r173 (05-4): utf8.count recorría el
        // snapshot entero por sondeo para juzgar el
        // tope; el prefijo acotado basta.
        // r197 (05-8): el prefijo utf8 se recontaba
        // entero por sondeo y, con bytes inválidos, la
        // expansión a U+FFFD lo hacía pasar del tope
        // aunque el NUL hubiera cerrado el snapshot
        // antes: la última línea completa se tiraba.
        // El fin útil en bytes es el juicio de verdad.
        // r198 (05-10): hasSuffix juzgaba el final
        // como grafema sobre el texto decodificado;
        // el ultimo byte util dice lo mismo (el
        // salto es ASCII y finUtil ya pasa de 8190).
        let descartarUltima = largo >= cuentaBuffer - 1 // r204 (05-7)
            && finUtil >= cuentaBuffer - 1
            && buffer[finUtil - 1] != 10
        // r173 (05-3): split materializaba el array
        // de todas las líneas por sondeo del panel;
        // corte a corte reteniendo la anterior (la
        // última puede descartarse), mismas líneas
        // con vacías y mismo orden de claves.
        // r181 (05-9): reserva segun el largo util
        // acotado; 64 fijas rehasheaban por sondeo con
        // snapshots densos de miles de lineas.
        salida.reserveCapacity(min(1024, finUtil / 16))
        var pendiente: Substring?
        func procesar(_ lineaCruda: Substring) {
            // CRLF (r98): el \r quedaba pegado al valor.
            let linea = lineaCruda.hasSuffix("\r")
                ? lineaCruda.dropLast() : lineaCruda
            // Sin omitir vacíos (r107, 05-8):
            // «clave=» daba una sola parte y la
            // estadística vacía desaparecía del panel
            // en vez de enseñarse vacía; «=valor» no
            // nombra clave y se sigue descartando.
            // r153 (05-8): split+map materializaba el
            // array y las dos cadenas por línea del
            // snapshot; el primer «=» parte igual.
            if let igual = linea.firstIndex(of: "="),
               igual != linea.startIndex {
                salida[String(linea[..<igual])] =
                    String(linea[linea.index(after: igual)...])
            }
        }
        var restoSnapshot = texto[...]
        while true {
            let corte = restoSnapshot.firstIndex(of: "\n")
            let lineaCruda = corte.map {
                restoSnapshot[..<$0]
            } ?? restoSnapshot[...]
            if let pendiente {
                procesar(pendiente)
            }
            pendiente = lineaCruda
            guard let corte else { break }
            restoSnapshot = restoSnapshot[
                restoSnapshot.index(after: corte)...]
        }
        if let pendiente, !descartarUltima {
            procesar(pendiente)
        }
        return salida
    }
}

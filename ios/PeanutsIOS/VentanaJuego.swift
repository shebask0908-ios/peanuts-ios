import Combine // r216 (01-5): receive(on:) de los onReceive de abajo
import Darwin
import Foundation // r134 (06-10): FileManager/Date/JSONDecoder/Data abajo, no via SwiftUI/UIKit
import Metal
import SwiftUI
import UIKit

/// Ventana de juego desde SwiftUI (frente 1/5: arranque real del host).
///
/// No es un MTKView nuevo: el backend Metal presenta en la CAMetalLayer
/// que front_ios.m guarda en `g_layer` al crear su DmGameView dentro
/// de DmRootVC (layout 16:9/forma del juego, mando táctil, teclado
/// software, foco, thermal, Hz de pantalla: todo el front del
/// original). Una capa propia de SwiftUI nunca recibiría frames
/// (`front_metal_layer()` seguiría siendo NULL) y duplicaría ese
/// layout peor. Aquí se presenta ese controlador tal cual con
/// UIViewControllerRepresentable, tras preparar el arranque en
/// engine/puente/ArranqueHost.c (env, log, precarga e hilo host).
///
/// 120 Hz: CADisableMinimumFrameDurationOnPhone ya está en el
/// Info.plist; front_ios lee maximumFramesPerSecond de la pantalla
/// del juego (60 en Low Power Mode) y nvn_mtl.m pone el
/// preferredFrameRateRange del CAMetalDisplayLink (60–120 solo en
/// modo 120). Swift no crea su propio display link: dos ritmos
/// peleando por la misma capa es justo lo que el original evita.
///
/// Un juego por proceso, como Android (`:game` aparte) y nxnative
/// (una app por juego): al terminar o parar, el proceso termina con
/// la salida limpia del host. No hay «volver a la biblioteca» en el
/// mismo proceso y no se finge.

// MARK: - Rutas canónicas del juego construido en iOS

/// Dónde vive cada pieza en el contenedor. El constructor (frente 2)
/// deja el pack en `packs/<titleID>/` con main.patched.bin, pack.tsv,
/// profile.bin y shader_map.tsv; el RomFS no va en el pack (como en
/// Android): sale del .nup construido o de `romfs.txt` del pack si el
/// constructor escribió ahí la especificación DM_ROMFS exacta.
enum RutasJuego {
    /// Datos internos (trabajo, temp, logs, home): Application
    /// Support, no visibles en Archivos.
    static var base: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("peanuts", isDirectory: true)
    }

    /// Lo del jugador, visible en Archivos (decisión tanda 36):
    /// `Documents/Peanuts/` con `packs/` y `saves/`, una subcarpeta
    /// por title ID. `UIFileSharingEnabled` +
    /// `LSSupportsOpeningDocumentsInPlace` ya van en Info.plist; en
    /// LiveContainer es la carpeta de documentos de la app invitada.
    static var visible: URL? {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("Peanuts", isDirectory: true)
    }

    /// Marca un archivo o carpeta regenerable fuera de la
    /// copia de seguridad: lo que se puede rehacer desde
    /// el estado guardado o volviendo a bajar (trucos
    /// fusionados, caché de hashes, caché del feed) no
    /// tiene que inflar la copia de iCloud ni volver de
    /// una restauración como si fuera dato. Solo la hoja
    /// regenerable, nunca una carpeta padre: bajo
    /// Application Support también vive lo que puede ser
    /// la única copia (el staging de mods si el marcador
    /// de su origen deja de resolver, los kits .pnk
    /// traídos a mano, la confianza del feed), y excluir
    /// el padre lo perdería en la restauración. En una
    /// carpeta la marca cubre su contenido; en un archivo
    /// escrito atómicamente hay que repetirla tras cada
    /// escritura, porque el archivo nuevo no la hereda.
    /// Sin seguir enlaces: marcar a través de uno
    /// excluiría de la copia la carpeta apuntada.
    /// Devuelve si la ruta existia (r192, 06-8): quien
    /// crea la carpeta despues solo repite la exclusion
    /// si no existia en esta primera pasada.
    @discardableResult
    static func excluirDeCopia(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path)
        else { return false }
        guard !PartidasJuegoView.esEnlace(url),
              (try? url.resourceValues(
                  forKeys: [.isExcludedFromBackupKey]))?
                  .isExcludedFromBackup != true
        else { return true }
        var valores = URLResourceValues()
        valores.isExcludedFromBackup = true
        var mutable = url
        // r273 (07-1): devolvia true aunque marcar
        // fallara, y quien crea la carpeta despues
        // (trucos) saltaba la segunda exclusion por
        // «ya existia»: la carpeta quedaba en la copia
        // dada por excluida hasta la proxima
        // sincronizacion. Falso = no quedo marcada,
        // la segunda pasada lo reintenta.
        return (try? mutable.setResourceValues(
            valores)) != nil
    }

    static func pack(titleID: String) -> URL? {
        // Un title ID guardado con «../» salía de packs/ en
        // lecturas, copias y borrados: solo componente seguro
        // (los internos SINID-… siguen valiendo).
        guard PartidasJuegoView.componenteSeguro(titleID)
        else { return nil }
        return visible?.appendingPathComponent(
            "packs", isDirectory: true)
            .appendingPathComponent(titleID, isDirectory: true)
    }

    static func saves(titleID: String) -> URL? {
        guard PartidasJuegoView.componenteSeguro(titleID)
        else { return nil }
        return visible?.appendingPathComponent(
            "saves", isDirectory: true)
            .appendingPathComponent(titleID, isDirectory: true)
    }

    /// Partida viva de un usuario, con el esquema del motor
    /// (hle_account.c dm_account_save_dir): DM_SAVE es la base
    /// `saves/<titleID>` y cada usuario de DM_USERS guarda en el
    /// hermano `saves/<titleID>_user_<uid32hex>`. Sin usuario o con el
    /// UID fijo de hle_account.c se usa la partida de siempre.
    static func saves(titleID: String, usuarioID: String?) -> URL? {
        guard let raiz = saves(titleID: titleID) else { return nil }
        guard let usuarioID else { return raiz }
        let uid = usuarioID.replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard uid.count == 32, uid.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        // r198 (01-7): el uid todo ceros es el invalido de
        // nn::account (coop_ldn.c parse_uid lo rechaza) y
        // uidHex ya no lo emite en DM_USERS; devolver nil
        // aqui bloqueaba el arranque entero con el motivo
        // de la carpeta de partidas. Sin usuario valido se
        // juega con la partida base, como sin usuario.
        if uid == String(repeating: "0", count: 32) { return raiz }
        if uid == LocalRed.primerUID { return raiz }
        return URL(fileURLWithPath: raiz.path + "_user_" + uid,
                   isDirectory: true)
    }

    // Restauración cortada entre apartar la viva y
    // meter la nueva: la apartada lleva su destino
    // en el nombre y vuelve a su sitio antes de
    // crear una carpeta vacía encima. Solo se
    // recuperaba al restaurar o copiar otra vez;
    // jugar (lo natural tras reabrir) creaba una
    // partida nueva y la apartada quedaba huérfana
    // para siempre. Igual la de dispositivo, común.
    static func recuperarApartada(_ objetivo: URL) -> Bool {
        let fm = FileManager.default
        let nombreDestino = objetivo.lastPathComponent
        let padre = objetivo.deletingLastPathComponent()
        guard !PartidasJuegoView.esEnlace(objetivo),
              !PartidasJuegoView.esEnlace(padre),
              !PartidasJuegoView.esEnlace(padre.deletingLastPathComponent())
        else { return false }
        if !fm.fileExists(atPath: padre.path) { return true }
        var esCarpeta: ObjCBool = false
        if fm.fileExists(atPath: objetivo.path, isDirectory: &esCarpeta) {
            return esCarpeta.boolValue
        }
        // Una búsqueda incompleta o un traslado fallido no son
        // «sin partida»: no crear una carpeta vacía que la oculte.
        guard let listado = hijosSuperficiales(padre, maximo: 100_000),
              !listado.truncado else { return false }
        let prefijo = ".antes-\(nombreDestino)-"
        var candidatas: [(url: URL, fecha: Date)] = []
        for hijo in listado.hijos
        where hijo.lastPathComponent.hasPrefix(prefijo) {
            let nombre = hijo.lastPathComponent
            var esCarpeta: ObjCBool = false
            guard UUID(uuidString: String(
                      nombre.dropFirst(prefijo.count)))
                    != nil,
                  !PartidasJuegoView.esEnlace(hijo),
                  fm.fileExists(atPath: hijo.path,
                                isDirectory: &esCarpeta),
                  esCarpeta.boolValue else { continue }
            let fecha = (try? hijo.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            candidatas.append((hijo, fecha))
        }
        guard let apartada = candidatas.max(by: {
            ($0.fecha, $0.url.lastPathComponent)
                < ($1.fecha, $1.url.lastPathComponent)
        })?.url else { return true }
        return (try? fm.moveItem(at: apartada, to: objetivo)) != nil
    }

    // Diario de restauración (r102, 06-2): el intercambio
    // main/+device/ son renombrados secuenciales y si la
    // app moría entre uno y otro quedaba la partida
    // mezclada (main nuevo, device viejo) sin que
    // recuperarApartada lo viera, porque el destino ya
    // existía. Antes de mover nada se escribe un diario
    // interno junto a las vivas con los nombres ya
    // decididos de cada parte (escenificada, destino y
    // apartada); la recuperación (antes de jugar y antes
    // de copiar/restaurar) completa el intercambio o lo
    // revierte según lo que haya en disco, y solo
    // entonces se juega. Sin textos ni menús nuevos: el
    // diario vive lo que dura el intercambio.
    private struct ParteDiarioRestauracion: Codable {
        var destino: String
        var nueva: String
        var vieja: String
        var habiaDestino: Bool
    }

    private struct DiarioRestauracion: Codable {
        var destinoPrincipal: String
        var marca: String
        var fase: String
        var partes: [ParteDiarioRestauracion]
    }

    static func escribirDiarioRestauracion(
        destinoPrincipal: URL, marca: URL,
        partes: [(nueva: URL, destino: URL, vieja: URL,
                  habiaDestino: Bool)]) throws -> URL {
        let padre = destinoPrincipal.deletingLastPathComponent()
        guard partes.allSatisfy({
            $0.nueva.deletingLastPathComponent().path == padre.path
                && $0.destino.deletingLastPathComponent().path
                    == padre.path
                && $0.vieja.deletingLastPathComponent().path
                    == padre.path
        }) else {
            throw NSError(domain: "Partidas", code: 13, userInfo: [
                NSLocalizedDescriptionKey:
                    "las partes de la restauración no comparten "
                    + "carpeta: no se ha restaurado nada"])
        }
        let diario = DiarioRestauracion(
            destinoPrincipal: destinoPrincipal.lastPathComponent,
            marca: marca.lastPathComponent,
            fase: "completando",
            partes: partes.map {
                ParteDiarioRestauracion(
                    destino: $0.destino.lastPathComponent,
                    nueva: $0.nueva.lastPathComponent,
                    vieja: $0.vieja.lastPathComponent,
                    habiaDestino: $0.habiaDestino)
            })
        let url = padre.appendingPathComponent(
            ".restaurar-diario-\(UUID().uuidString)")
        try JSONEncoder().encode(diario).write(to: url,
                                               options: .atomic)
        return url
    }

    /// Pasa el diario a «revirtiendo» antes de la vuelta
    /// atrás en proceso: sin esto, morir a mitad de la
    /// vuelta dejaba un diario «completando» que la
    /// recuperación acababa de completar hacia delante,
    /// resucitando la restauración que había fallado.
    static func marcarDiarioRevirtiendo(_ url: URL) -> Bool {
        marcarFaseDiario(url, fase: "revirtiendo")
    }

    private static func marcarFaseDiario(_ url: URL,
                                         fase: String) -> Bool {
        guard var diario = leerDiarioRestauracion(url)
        else { return false }
        diario.fase = fase
        guard let datos = try? JSONEncoder().encode(diario)
        else { return false }
        return (try? datos.write(to: url, options: .atomic)) != nil
    }

    private static func esNombreDiario(_ nombre: String) -> Bool {
        let prefijo = ".restaurar-diario-"
        return nombre.hasPrefix(prefijo)
            && UUID(uuidString: String(
                nombre.dropFirst(prefijo.count))) != nil
    }

    /// Diario leído y validado: un diario plantado en
    /// Archivos no puede mandar mover ni borrar carpetas
    /// que no sean la viva principal, su device/, las
    /// escenificadas «.restaurar-<uuid>» y las apartadas
    /// «.antes-<destino>-<uuid>» de esa restauración.
    private static func leerDiarioRestauracion(
        _ url: URL) -> DiarioRestauracion? {
        guard esNombreDiario(url.lastPathComponent),
              !PartidasJuegoView.esEnlace(url),
              (try? url.resourceValues(
                  forKeys: [.isRegularFileKey]))?
                  .isRegularFile == true,
              let datos = url.datosSiNoPasaDe(16 << 10),
              let diario = try? JSONDecoder().decode(
                  DiarioRestauracion.self, from: datos),
              ["completando", "revirtiendo", "completado",
               "revertido"].contains(diario.fase),
              PartidasJuegoView.componenteSeguro(
                  diario.destinoPrincipal),
              diario.marca
                  == diario.destinoPrincipal + ".migracion-ok",
              (1...2).contains(diario.partes.count),
              Set(diario.partes.map(\.destino)).count
                  == diario.partes.count,
              // Ni la escenificada ni la apartada se
              // comparten entre partes (r103, 06-3): con
              // la misma .restaurar-<uuid> para main/ y
              // device/, completar movía una, la otra
              // fallaba y el siguiente intento podía dar
              // por buena una partida mezclada. El
              // escritor real genera UUID distintos.
              Set(diario.partes.map(\.nueva)).count
                  == diario.partes.count,
              Set(diario.partes.map(\.vieja)).count
                  == diario.partes.count
        else { return nil }
        let principal = diario.destinoPrincipal
        let titulo: String
        if let rango = principal.range(of: "_user_") {
            let sufijo = principal[rango.upperBound...]
            guard sufijo.count == 32,
                  sufijo.allSatisfy({
                      $0.isASCII && $0.isHexDigit
                  }) else { return nil }
            titulo = String(principal[..<rango.lowerBound])
        } else {
            titulo = principal
        }
        guard PartidasJuegoView.componenteSeguro(titulo)
        else { return nil }
        for parte in diario.partes {
            let prefijoNueva = ".restaurar-"
            let prefijoVieja = ".antes-\(parte.destino)-"
            guard parte.destino == principal
                    || parte.destino == titulo + "_device",
                  parte.nueva.hasPrefix(prefijoNueva),
                  UUID(uuidString: String(
                      parte.nueva.dropFirst(
                          prefijoNueva.count))) != nil,
                  parte.vieja.hasPrefix(prefijoVieja),
                  UUID(uuidString: String(
                      parte.vieja.dropFirst(
                          prefijoVieja.count))) != nil
            else { return nil }
        }
        return diario
    }

    /// 1 carpeta de verdad, 0 ausente, -1 otra cosa
    /// (archivo, enlace —también roto— o especial).
    private static func estadoCarpetaDiario(_ url: URL) -> Int {
        if PartidasJuegoView.esEnlace(url) { return -1 }
        var esCarpeta: ObjCBool = false
        guard FileManager.default.fileExists(
                  atPath: url.path, isDirectory: &esCarpeta)
        else { return 0 }
        return esCarpeta.boolValue ? 1 : -1
    }

    /// Completa o revierte cada restauración cortada que
    /// haya en `padre` (saves/). Falso si alguna no se
    /// pudo dejar entera: quien llama no juega ni copia
    /// encima de una partida mezclada, y el diario se
    /// queda para reintentarlo.
    /// `destinoPrincipal`: la viva de este título y
    /// usuario. Solo un diario suyo bloquea (r103,
    /// 06-3): antes un diario inválido de otro juego
    /// impedía jugar, copiar y restaurar en todos
    /// hasta quitarlo en Archivos. Los demás se
    /// intentan completar/revertir igual si son
    /// válidos, pero su fallo no bloquea a este juego;
    /// un diario que ni se puede leer no dice de quién
    /// es y tampoco bloquea a quien no es su dueño
    /// conocido. Sin destinoPrincipal, todo diario
    /// bloquea, como antes.
    static func recuperarDiariosRestauracion(
        en padre: URL,
        destinoPrincipal: String? = nil) -> Bool {
        let fm = FileManager.default
        guard !PartidasJuegoView.esEnlace(padre) else {
            return false
        }
        if !fm.fileExists(atPath: padre.path) { return true }
        guard let listado = hijosSuperficiales(
                  padre, maximo: 100_000),
              !listado.truncado else { return false }
        var bien = true
        for hijo in listado.hijos
        where esNombreDiario(hijo.lastPathComponent) {
            // Por claveAPFS, como el resto del frente
            // (r104, 06-4): la viva renombrada en
            // Archivos solo en caja o forma Unicode
            // («<title>_USER_<uid>», uid en mayúsculas)
            // es la misma carpeta en APFS, pero su
            // diario cortado ya no casaba por cadena
            // exacta y, si recuperarlo fallaba, se
            // jugaba/copiaba encima de la mezcla que
            // el diario existía para impedir.
            let esSuyo = destinoPrincipal == nil
                || leerDiarioRestauracion(hijo).map {
                    ModKits.claveAPFS($0.destinoPrincipal)
                        == ModKits.claveAPFS(
                            destinoPrincipal ?? "")
                } ?? false
            if !recuperarDiarioRestauracion(hijo, en: padre),
               esSuyo {
                bien = false
            }
        }
        return bien
    }

    private static func recuperarDiarioRestauracion(
        _ url: URL, en padre: URL) -> Bool {
        let fm = FileManager.default
        guard let diario = leerDiarioRestauracion(url)
        else { return false }
        if diario.fase == "completado"
            || diario.fase == "revertido" {
            return (try? fm.removeItem(at: url)) != nil
        }
        // Estado de cada parte según el disco: el diario
        // se escribió antes de mover nada, así que cada
        // combinación dice en qué punto murió la app.
        enum Estado {
            case inicial, apartada, entrada, limpia, rota,
                 ambigua
        }
        var estados: [Estado] = []
        for parte in diario.partes {
            let d = estadoCarpetaDiario(
                padre.appendingPathComponent(parte.destino))
            let n = estadoCarpetaDiario(
                padre.appendingPathComponent(parte.nueva))
            let v = estadoCarpetaDiario(
                padre.appendingPathComponent(parte.vieja))
            let habia = parte.habiaDestino
            let estado: Estado
            if d < 0 || v < 0 {
                estado = .ambigua
            } else if n == 1, v == 0, d == (habia ? 1 : 0) {
                estado = .inicial
            } else if n == 1, v == 1, d == 0, habia {
                estado = .apartada
            } else if n == 0, d == 1, v == (habia ? 1 : 0) {
                estado = .entrada
            } else if n == 0, d == 1, v == 0, habia {
                estado = .limpia
            } else if n != 1, d == 0 {
                // La escenificada se perdió o no es carpeta
                // y lo nuevo no entró: se revierte.
                estado = .rota
            } else if n < 0, d == 1, v == 0, habia {
                estado = .rota
            } else {
                estado = .ambigua
            }
            estados.append(estado)
        }
        guard !estados.contains(.ambigua) else { return false }
        let revertir = diario.fase == "revirtiendo"
            || estados.contains(.rota)
        do {
            if revertir {
                // Con la apartada ya borrada no hay vuelta
                // atrás posible: no se finge revertido.
                // r195 (01-1): en fase «revirtiendo» una parte
                // .limpia es la ya revertida (la app murió tras
                // completar la vuelta atrás, antes de borrar el
                // diario): bloquearla dejaba el juego sin abrir
                // para siempre. Solo bloquea si se revierte por
                // una parte .rota en plena compleción, donde
                // .limpia sí es mezcla sin vuelta atrás.
                guard diario.fase == "revirtiendo"
                    || !estados.contains(.limpia) else {
                    return false
                }
                for (parte, estado) in zip(diario.partes,
                                           estados) {
                    let destino = padre.appendingPathComponent(
                        parte.destino)
                    let nueva = padre.appendingPathComponent(
                        parte.nueva)
                    let vieja = padre.appendingPathComponent(
                        parte.vieja)
                    switch estado {
                    case .entrada:
                        try fm.removeItem(at: destino)
                        if parte.habiaDestino {
                            try fm.moveItem(at: vieja,
                                            to: destino)
                        }
                    case .apartada:
                        try fm.moveItem(at: vieja, to: destino)
                        // r217 (01-2): con try? el diario se
                        // marcaba revertido y se borraba aunque
                        // la escenificada .restaurar-<uuid>
                        // quedara huerfana para siempre (una
                        // copia entera de la partida). Como en
                        // .inicial/.rota, si no se borra la
                        // recuperacion devuelve falso y el
                        // diario queda para reintentar.
                        try fm.removeItem(at: nueva)
                    case .inicial, .rota:
                        if estadoCarpetaDiario(destino) == 0,
                           estadoCarpetaDiario(vieja) == 1 {
                            try fm.moveItem(at: vieja,
                                            to: destino)
                        }
                        if fm.fileExists(atPath: nueva.path)
                            || PartidasJuegoView.esEnlace(nueva) {
                            try fm.removeItem(at: nueva)
                        }
                    case .limpia:
                        break  // r195 (01-1): ya revertida
                    case .ambigua:
                        return false
                    }
                }
                _ = marcarFaseDiario(url, fase: "revertido")
            } else {
                for (parte, estado) in zip(diario.partes,
                                           estados) {
                    let destino = padre.appendingPathComponent(
                        parte.destino)
                    let nueva = padre.appendingPathComponent(
                        parte.nueva)
                    let vieja = padre.appendingPathComponent(
                        parte.vieja)
                    if estado == .inicial
                        || estado == .apartada {
                        if estadoCarpetaDiario(destino) == 1 {
                            try fm.moveItem(at: destino,
                                            to: vieja)
                        }
                        try fm.moveItem(at: nueva, to: destino)
                    }
                }
                // La marca, como en la restauración: sin
                // ella prepararSaves mezclaría la raíz
                // antigua con lo restaurado.
                let marca = padre.appendingPathComponent(
                    diario.marca)
                if fm.fileExists(atPath: marca.path)
                    || PartidasJuegoView.esEnlace(marca) {
                    guard !PartidasJuegoView.esEnlace(marca),
                          (try? marca.resourceValues(
                              forKeys: [.isRegularFileKey]))?
                              .isRegularFile == true
                    else { return false }
                } else {
                    try Data().write(to: marca, options: .atomic)
                }
                // r242 (06-1): completar una restauración
                // cortada también supersede el pull de nube
                // pendiente (r241, 06-10, solo en la vía en
                // proceso): morir entre el intercambio y
                // retirar <DM_SAVE>.sync-pull dejaba el
                // marcador, la recuperación completaba lo
                // restaurado y el próximo mount bajaba la
                // nube entera encima. Solo la raíz que
                // sincroniza (principal sin sufijo de
                // usuario); una carpeta con ese nombre no
                // se borra recursiva, como allí. Si el
                // marcador archivo/enlace no se deja
                // retirar, el diario se queda y la
                // recuperación reintenta antes de jugar.
                if diario.destinoPrincipal
                    .range(of: "_user_") == nil {
                    let marcadorPull = padre
                        .appendingPathComponent(
                            diario.destinoPrincipal
                                + ".sync-pull")
                    let valoresMarcador = try?
                        marcadorPull.resourceValues(
                            forKeys: [.isRegularFileKey,
                                      .isSymbolicLinkKey])
                    if valoresMarcador?.isRegularFile == true
                        || valoresMarcador?
                            .isSymbolicLink == true {
                        try fm.removeItem(at: marcadorPull)
                    }
                }
                for parte in diario.partes {
                    let vieja = padre.appendingPathComponent(
                        parte.vieja)
                    if fm.fileExists(atPath: vieja.path) {
                        try fm.removeItem(at: vieja)
                    }
                }
                _ = marcarFaseDiario(url, fase: "completado")
            }
            try fm.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    /// Crea la carpeta de partidas del usuario y, solo para el
    /// primer usuario, migra por COPIA lo
    /// que hubiera en la carpeta antigua `saves/<titleID>/` (antes de
    /// separar por usuario), sin pisar nada que ya exista en destino
    /// y sin tocar el origen: si algo sale mal, la partida vieja
    /// sigue donde estaba. Las subcarpetas de los usuarios y
    /// `importadas/` no se copian. La de dispositivo común
    /// (`<DM_SAVE>_device`, hle_fs) se queda donde el motor
    /// la lee, sin copia por usuario.
    static func prepararSaves(titleID: String, usuarioID: String?,
                              otrosUsuarios: [String]) -> URL? {
        guard let destino = saves(titleID: titleID, usuarioID: usuarioID),
              let antigua = saves(titleID: titleID)
        else { return nil }
        // Ni la carpeta ni sus ancestros visibles enlazados:
        // solo se miraba la final, y con saves/ o Peanuts/
        // como enlace la migración copiaba dentro del
        // destino apuntado y el motor guardaba ahí la
        // partida viva (Partidas ya lo guardaba así).
        guard !PartidasJuegoView.esEnlace(destino),
              !PartidasJuegoView.esEnlace(
                  destino.deletingLastPathComponent()),
              visible.map({ !PartidasJuegoView.esEnlace($0) })
                  ?? false
        else { return nil }
        let fm = FileManager.default
        // Migración una sola vez, con marca hermana al
        // completarla: si la carpeta del usuario ya existía
        // pero la copia quedó a medias (corte, disco lleno),
        // sin marca se reintenta lo que falte; con marca, una
        // partida borrada a propósito no resucita. Antes la
        // carpeta creada marcaba la migración como hecha
        // aunque cada copia hubiera fallado en silencio.
        let marca = URL(fileURLWithPath: destino.path + ".migracion-ok")
        let padre = destino.deletingLastPathComponent()
        guard !PartidasJuegoView.esEnlace(marca),
              !PartidasJuegoView.esEnlace(antigua) else { return nil }
        do {
            try fm.createDirectory(at: padre, withIntermediateDirectories: true)
        } catch { return nil }
        let dispositivo = URL(fileURLWithPath: antigua.path + "_device",
                               isDirectory: true)
        // Primero el diario de una restauración cortada
        // (r102, 06-2): completar o revertir el
        // intercambio main/+device/ antes de crear la
        // carpeta o migrar encima de una partida mezclada.
        guard recuperarDiariosRestauracion(
                  en: padre,
                  destinoPrincipal: destino.lastPathComponent),
              recuperarApartada(destino),
              recuperarApartada(dispositivo)
        else { return nil }
        try? fm.createDirectory(at: destino, withIntermediateDirectories: true)
        // La carpeta tiene que existir de verdad y ser
        // carpeta (no un archivo ni un enlace puesto en
        // Documents/Peanuts/saves): sin esto se arrancaba
        // igual y el motor no podía guardar la partida,
        // sin decirlo hasta perder lo jugado.
        var esDirectorio: ObjCBool = false
        guard fm.fileExists(atPath: destino.path,
                            isDirectory: &esDirectorio),
              esDirectorio.boolValue,
              (try? destino.resourceValues(
                  forKeys: [.isSymbolicLinkKey]))?
                  .isSymbolicLink != true
        else { return nil }
        // r246 (06-1): morir copiando un hijo de la
        // migración dejaba su «.parcial-<uuid>» dentro
        // de la viva (el catch que lo retira no corre
        // si el proceso muere): el reintento completaba
        // y sellaba la marca con el parcial dentro, y
        // el motor lo clonaba/comprometía y la nube lo
        // empaquetaba como parte de la partida para
        // siempre. Se barre el patrón exacto antes de
        // jugar, protegiendo un hijo con ese nombre
        // que venga de la carpeta antigua (ese sí se
        // migró de verdad); con un listado truncado no
        // se sabe qué proteger y no se barre.
        if antigua.path != destino.path,
           let listadoDestino = hijosSuperficiales(
               destino, maximo: 100_000),
           !listadoDestino.truncado {
            let listadoAntigua = hijosSuperficiales(
                antigua, maximo: 100_000)
            if listadoAntigua?.truncado != true {
                let protegidos = Set(
                    (listadoAntigua?.hijos ?? []).map(
                        \.lastPathComponent))
                for hijo in listadoDestino.hijos {
                    let nombre = hijo.lastPathComponent
                    guard nombre.hasPrefix(".parcial-"),
                          UUID(uuidString: String(
                              nombre.dropFirst(9))) != nil,
                          !protegidos.contains(nombre)
                    else { continue }
                    guard (try? fm.removeItem(
                        at: hijo)) != nil
                    else { return nil }
                }
            }
        }
        // Igual que carpetaVivaExistente en Partidas: la partida
        // anterior a las cuentas solo pertenece al primer usuario.
        guard let usuarioID, antigua.path != destino.path
        else { return destino }
        if fm.fileExists(atPath: marca.path) {
            return (try? marca.resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile == true ? destino : nil
        }
        // La partida de antes de separar por usuario es
        // del primer usuario (en el original su carpeta
        // es la base misma y los demás nacen con la
        // suya vacía): copiarla a cada usuario nuevo que
        // jugara por primera vez le daba la partida del
        // primero, y la antigua se queda en su sitio, así
        // que heredaba también el tercero. Al que no es
        // el primero se le sella la marca sin copiar: si
        // el primero se borra y este pasa a serlo, la
        // base no se le mezcla entonces en su partida.
        // La guarda anterior devolvía destino antes de
        // llegar a este sellado, que era inalcanzable:
        // al borrar el primer usuario, su partida se
        // mezclaba en la carpeta ya existente del segundo
        // (r29). Sin marca no se juega: sellar es lo que
        // protege la partida de cada uno.
        guard otrosUsuarios.first == usuarioID else {
            do {
                try Data().write(to: marca, options: .atomic)
            } catch { return nil }
            return destino
        }
        guard fm.fileExists(atPath: antigua.path) else {
            // Sin carpeta antigua no hay nada que migrar:
            // se sella igual que al no primero. Antes se
            // jugaba sin marca y una base copiada o
            // restaurada después en Archivos se mezclaba
            // en la partida ya viva del primer usuario,
            // resucitando archivos borrados (r30).
            do {
                try Data().write(to: marca, options: .atomic)
            } catch { return nil }
            return destino
        }
        // Las subcarpetas de los usuarios y las importadas no
        // son la partida antigua: copiarlas metía partidas
        // ajenas dentro de la de este usuario. También la
        // de un usuario ya borrado (UUID o su hex de 32,
        // ya no en la lista, como en Partidas): solo se
        // saltaban los de la lista y la partida del
        // borrado entraba en la migración del que jugara
        // primero. Sin distinguir mayúsculas: en APFS
        // «Importadas» y el UUID en minúsculas son la
        // misma carpeta.
        // Plegado APFS, no lowercased(): «importadaſ» es
        // la misma carpeta que «importadas» y se copiaba
        // dentro de la partida del primer usuario (r56).
        let noCopiar = Set(
            otrosUsuarios.map(plegadoAPFS)
                + ["importadas"])
        guard let listado = hijosSuperficiales(antigua, maximo: 100_000),
              !listado.truncado else { return nil }
        var saltar = Set<String>()
        for hijo in listado.hijos {
            let nombre = hijo.lastPathComponent
            let plegado = plegadoAPFS(nombre)
            if noCopiar.contains(plegado)
                || plegado.hasPrefix(".antes-")
                || plegado.hasPrefix(".restaurar-")
                || (PartidasJuegoView.esNombreUsuario(nombre)
                    && (try? hijo.resourceValues(forKeys: [.isDirectoryKey]))?
                        .isDirectory == true) {
                saltar.insert(nombre)
            }
        }
        do {
            // Revisar también los descendientes antes de copiar:
            // ni enlaces ni archivos especiales en la partida viva.
            _ = try PartidasJuegoView.revisarArbolPartida(antigua, saltar: saltar)
            for hijo in listado.hijos where !saltar.contains(hijo.lastPathComponent) {
                let copia = destino.appendingPathComponent(hijo.lastPathComponent)
                if fm.fileExists(atPath: copia.path) { continue }
                // Escenificado y renombrado: un corte no deja
                // un archivo a medias con nombre bueno.
                let parcial = destino.appendingPathComponent(
                    ".parcial-\(UUID().uuidString)")
                do {
                    try fm.copyItem(at: hijo, to: parcial)
                    try fm.moveItem(at: parcial, to: copia)
                } catch {
                    try? fm.removeItem(at: parcial)
                    throw error
                }
            }
            try Data().write(to: marca, options: .atomic)
            return destino
        } catch {
            // Sin marca, el reintento completará lo que falta.
            return nil
        }
    }

    /// Archivo del pack si existe y no está vacío (profile.bin,
    /// seed.bin, programs.bin, shader_map.tsv…); nil si falta, para
    /// no pasarle al host rutas que no existen.
    /// Ni el pack ni sus ancestros visibles son enlace:
    /// r26 cerró los enlaces dentro del pack (overlays) y
    /// el archivo final, pero packs/<id> o packs/ como
    /// enlace servía un pack de otra carpeta como si
    /// fuera el construido (Documents es visible).
    static func packSinEnlaces(_ pack: URL) -> Bool {
        !PartidasJuegoView.esEnlace(pack)
            && !PartidasJuegoView.esEnlace(
                pack.deletingLastPathComponent())
            && (visible.map {
                !PartidasJuegoView.esEnlace($0)
            } ?? false)
    }

    static func archivoEnPack(titleID: String, nombre: String) -> URL? {
        guard let pack = pack(titleID: titleID),
              packSinEnlaces(pack) else { return nil }
        let url = pack.appendingPathComponent(nombre)
        guard let valores = try? url.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              valores.isRegularFile == true, valores.isSymbolicLink != true,
              let tamano = valores.fileSize, tamano > 0 else { return nil }
        return url
    }

    /// ¿Está construido de verdad? El pack en Documents con su
    /// pack.tsv y su main.patched.bin. profile.bin no se exige aquí
    /// (llega con el kit; si falta, ArranqueHost lo dirá al arrancar),
    /// y un .nup suelto en la carpeta de juegos ya no es la única
    /// señal de «listo»: el constructor deja el pack, no un .nup.
    static func packListo(titleID: String) -> Bool {
        archivoEnPack(titleID: titleID, nombre: "pack.tsv") != nil
            && archivoEnPack(titleID: titleID, nombre: "main.patched.bin") != nil
    }

    /// Pack que se puede compartir entero sin que lo
    /// compartido siga un enlace a otra carpeta (una
    /// partida o las claves): carpeta de verdad, sin
    /// enlaces dentro y con un número de entradas que
    /// se pudo revisar entero. El constructor no crea
    /// enlaces dentro del pack; uno ahí vino de fuera.
    static func packExportable(_ pack: URL) -> Bool {
        guard packSinEnlaces(pack) else { return false }
        var esCarpeta: ObjCBool = false
        guard FileManager.default.fileExists(
                  atPath: pack.path, isDirectory: &esCarpeta),
              esCarpeta.boolValue else { return false }
        var lecturaIncompleta = false
        guard let enumerador = FileManager.default.enumerator(
            at: pack,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            }) else { return false }
        var entradas = 0
        // Detached y hasta 200.000 entradas con
        // resourceValues por vuelta: sin pool por
        // vuelta los temporales ObjC se acumulaban
        // hasta el final de la revisión.
        while true {
            let veredicto = autoreleasepool { () -> Int in
                guard let hijo = enumerador.nextObject()
                    as? URL else { return 0 }
                entradas += 1
                if entradas > 200_000 { return -1 }
                if PartidasJuegoView.esEnlace(hijo) {
                    return -1
                }
                // r199 (01-10): un FIFO/socket/dispositivo
                // dentro del pack pasaba por exportable y
                // compartirlo entero se colgaba leyendolo;
                // el constructor solo deja archivos y
                // carpetas de verdad.
                let valoresHijo = try? hijo.resourceValues(
                    forKeys: [.isRegularFileKey,
                              .isDirectoryKey])
                if valoresHijo?.isRegularFile != true
                    && valoresHijo?.isDirectory != true {
                    return -1
                }
                return 1
            }
            if veredicto == 0 { break }
            if veredicto < 0 { return false }
        }
        return !lecturaIncompleta
    }

    /// Crea `Documents/Peanuts/{packs,saves}` y migra lo que tandas
    /// anteriores dejaron en Application Support (`peanuts/packs`,
    /// `peanuts/saves`): se mueve cada title ID solo si el destino
    /// no existe; si ya existe, lo viejo se queda donde está y se
    /// devuelve el aviso, sin pisar nada del jugador.
    @discardableResult
    static func prepararCarpetasVisibles() -> [String] {
        var avisos: [String] = []
        guard let visible else {
            return ["iOS no dio la carpeta de documentos de la app."]
        }
        // La raíz visible o una de sus carpetas como enlace:
        // migrar movía packs/partidas dentro de la carpeta
        // apuntada (p. ej. la partida viva) y el LEEME se
        // escribía allí. Se dice y no se mueve nada por esa
        // vía; lo interno se queda donde estaba.
        if PartidasJuegoView.esEnlace(visible) {
            return ["Documents/Peanuts es un enlace simbólico: "
                + "no se ha migrado nada a Archivos. Quita el "
                + "enlace y deja una carpeta de verdad."]
        }
        let fm = FileManager.default
        for nombre in ["packs", "saves", "importadas"] {
            let destino = visible.appendingPathComponent(nombre, isDirectory: true)
            if PartidasJuegoView.esEnlace(destino) {
                avisos.append(
                    "En Archivos, \(nombre)/ es un enlace "
                    + "simbólico: no se ha movido nada ahí. "
                    + "Quita el enlace y deja una carpeta "
                    + "de verdad.")
                continue
            }
            // r194 (01-9): createDirectory con try? en silencio:
            // sin hijos que mover no habia aviso y la carpeta no
            // aparecia en Archivos. Avisar si no queda carpeta.
            do {
                try fm.createDirectory(at: destino,
                                       withIntermediateDirectories: true)
            } catch {
                var esCarpeta: ObjCBool = false
                if !(fm.fileExists(atPath: destino.path,
                                   isDirectory: &esCarpeta)
                     && esCarpeta.boolValue), avisos.count < 50 {
                    avisos.append(
                        "No se pudo crear \(nombre)/ en Archivos: "
                        + motivoErrorArchivo(error))
                }
            }
            guard let base else { continue }
            let origen = base.appendingPathComponent(nombre, isDirectory: true)
            // El origen interno enlazado (o su padre): el
            // listado seguía el enlace y moveItem movía los
            // hijos de la carpeta apuntada a Archivos (r29).
            if PartidasJuegoView.esEnlace(base)
                || PartidasJuegoView.esEnlace(origen) {
                if avisos.count < 50 {
                    avisos.append(
                        "En los datos internos, \(nombre)/ es un "
                        + "enlace simbólico: no se ha movido nada "
                        + "desde ahí a Archivos.")
                }
                continue
            }
            guard let listado = hijosSuperficiales(
                origen, maximo: 100_000) else { continue }
            if listado.truncado, avisos.count < 50 {
                avisos.append(
                    "En \(nombre)/ había demasiadas carpetas "
                    + "para moverlas todas a Archivos de una vez.")
            }
            for hijo in listado.hijos {
                let destinoHijo = destino.appendingPathComponent(
                    hijo.lastPathComponent, isDirectory: true)
                if fm.fileExists(atPath: destinoHijo.path) {
                    if avisos.count < 50 { avisos.append(
                        "En Archivos ya había \(nombre)/\(textoSeguroAcotado(hijo.lastPathComponent, maximo: 128)); "
                        + "la copia anterior se quedó en los datos internos sin tocar.") }
                } else {
                    do { try fm.moveItem(at: hijo, to: destinoHijo) }
                    catch {
                        if avisos.count < 50 {
                            avisos.append(
                                "No se pudo mover \(nombre)/\(textoSeguroAcotado(hijo.lastPathComponent, maximo: 128)) "
                                + "a Archivos: \(motivoErrorArchivo(error))")
                        }
                    }
                }
            }
        }
        let leeme = visible.appendingPathComponent("LEEME.txt")
        // r195 (01-2): un LEEME.txt que es carpeta o enlace se
        // saltaba en silencio y en Archivos no había LEEME que
        // leer ni aviso de por qué.
        if fm.fileExists(atPath: leeme.path),
           PartidasJuegoView.esEnlace(leeme)
            || (try? leeme.resourceValues(
                forKeys: [.isRegularFileKey]))?
                .isRegularFile != true {
            if avisos.count < 50 {
                avisos.append(
                    "LEEME.txt en Archivos no es un archivo: "
                    + "no se ha escrito el LEEME. Quita la "
                    + "carpeta o el enlace con ese nombre.")
            }
        } else if !fm.fileExists(atPath: leeme.path) {
            let texto = """
            Peanuts Native — tus archivos

            packs/<title ID>/   el juego construido (pack). Puedes copiarlo
                                fuera o traer uno de otro sitio; no borres
                                archivos de dentro si quieres seguir jugando.
            saves/<title ID>/   tus partidas de ese juego (cada usuario
                                en saves/<title ID>_user_<uid>/).
            importadas/         copias e importadas desde la app.

            Todo esto es tuyo y vive en la carpeta de documentos de la app,
            visible en Archivos. Nada sale del iPhone.
            """
            // r194 (01-9): el LEEME tampoco se escribia en
            // silencio si la escritura fallaba.
            do {
                try Data(texto.utf8).write(to: leeme, options: .atomic)
            } catch {
                if avisos.count < 50 {
                    avisos.append(
                        "No se pudo escribir LEEME.txt en Archivos: "
                        + motivoErrorArchivo(error))
                }
            }
        }
        return avisos
    }

    /// Especificación DM_ROMFS, en orden: la fila `romfs` de
    /// `pack.tsv` (lo que el constructor dejó escrito, resuelta
    /// contra el pack, el trabajo/importado o la ruta guardada);
    /// `romfs.txt` del pack; el .nup construido de la carpeta de
    /// juegos como `<ruta>.nup:base/romfs` (Nup.spec del original);
    /// la carpeta volcada del juego (`romfs/` dentro); y la carpeta
    /// `romfs/` del pack o del trabajo importado. nil = no hay
    /// RomFS que montar.
    static func romfs(juego: JuegoBiblioteca, carpetaJuegos: URL?) -> String? {
        let titleID = juego.catalogo.titleID
        guard let pack = pack(titleID: titleID) else { return nil }
        // Pack o ancestro enlazado (r28): archivoEnPack y
        // overlaysPack ya lo rechazaban, pero romfs leía
        // pack.tsv/romfs.txt a través del enlace y servía
        // el RomFS de otra carpeta como el construido.
        // Las vías que no salen del pack (.nup, carpeta
        // volcada, manifiesto del trabajo) siguen valiendo.
        let packReal = packSinEnlaces(pack)
        if packReal,
           let fila = filaPackTSV(pack: pack, clave: "romfs"),
           let spec = resolverSpec(fila, pack: pack, titleID: titleID,
                                   carpetaJuegos: carpetaJuegos,
                                   juego: juego) {
            return spec
        }
        // Textos del pack con tope (1 MiB, como pack.tsv en
        // LocalRed): el pack vive en Documents visible y un
        // archivo enorme o un FIFO colgaba/tumbaba el
        // arranque al leerlo entero.
        if packReal,
           !PartidasJuegoView.esEnlace(
               pack.appendingPathComponent("romfs.txt")),
           let datos = pack.appendingPathComponent("romfs.txt")
               .datosSiNoPasaDe(1 << 20),
           let texto = String(data: datos, encoding: .utf8),
           let spec = resolverSpec(texto, pack: pack, titleID: titleID,
                                   carpetaJuegos: carpetaJuegos,
                                   juego: juego) {
            return spec
        }
        // Directo NSP/XCI ya importado: su nsp-direct.tsv dice qué
        // archivo es el base y cuál la actualización; el host lee
        // «nsp:<base>|<actualización>» (Pack.romfsPath del original).
        if let manifiesto = manifiestoDirecto(titleID: titleID),
           let spec = specDesdeManifiesto(manifiesto, juego: juego,
                                          carpetaJuegos: carpetaJuegos) {
            return spec
        }
        if let carpetaJuegos,
           let construido = juego.archivos.first(where: { $0.tipo == .construido }) {
            let ruta = carpetaJuegos
                .appendingPathComponent(construido.rutaRelativa).path
            // r197 (01-6): bastaba que existiera: una carpeta
            // «juego.nup» o un .nup vacio se servia como RomFS
            // construido y el host fallaba al montar en vez de
            // caer a la carpeta volcada/candidatas.
            let valoresConstruido = try? URL(fileURLWithPath: ruta)
                .resourceValues(forKeys: [.isRegularFileKey,
                                          .fileSizeKey])
            if valoresConstruido?.isRegularFile == true,
               (valoresConstruido?.fileSize ?? 0) > 0 {
                if ruta.lowercased().hasSuffix(".nup") {
                    // La versión del pack manda: construido con la
                    // actualización, su RomFS es update/<versión>,
                    // no el del base (Pack.romfsSelector).
                    // r193 (01-5): Int() de una versión de dígitos
                    // enormes daba nil -> 0 y se montaba el base en
                    // silencio; la forma update/<versión> lleva el
                    // número tal cual (sin ceros a la izquierda,
                    // como el %u que crea la carpeta).
                    let versionCruda = packReal
                        ? filaPackTSV(pack: pack, clave: "version")
                        : nil
                    let version = versionCruda.flatMap { texto -> String? in
                        guard !texto.isEmpty,
                              texto.allSatisfy({ $0.isASCII && $0.isNumber })
                        else { return nil }
                        let sinCeros = texto.drop(while: { $0 == "0" })
                        // r199 (01-4): una version pasada de
                        // u32 se emitia tal cual en
                        // update/<version>/romfs y el host la
                        // rechazaba al montar (nup_image.h,
                        // como el selector de r198 (01-2) ya
                        // acota); sin version valida, base.
                        guard !sinCeros.isEmpty,
                              sinCeros.count <= 10,
                              (UInt64(sinCeros) ?? .max)
                                  <= 4294967295
                        else { return nil }
                        return String(sinCeros)
                    }
                    return ruta + (version.map {
                        ":update/\($0)/romfs"
                    } ?? ":base/romfs")
                }
                return ruta
            }
        }
        if let carpetaJuegos,
           let volcada = juego.archivos.first(where: { $0.tipo == .carpeta }) {
            let carpeta = carpetaJuegos
                .appendingPathComponent(volcada.rutaRelativa)
                .appendingPathComponent("romfs", isDirectory: true)
            // r197 (01-6): un archivo llamado «romfs» en el
            // volcado se servia como carpeta RomFS (gemelo de
            // las candidatas de r196 (01-4), que si exigen
            // carpeta); la carpeta de juegos es del usuario y
            // un enlace suyo sigue valiendo.
            var esCarpetaVolcada: ObjCBool = false
            if FileManager.default.fileExists(
                    atPath: carpeta.path,
                    isDirectory: &esCarpetaVolcada),
               esCarpetaVolcada.boolValue {
                return carpeta.path
            }
        }
        var candidatas = packReal
            ? [pack.appendingPathComponent("romfs", isDirectory: true)]
            : []
        // r198 (01-8): solo se miraba el enlace de la carpeta
        // romfs final; con trabajo/ o trabajo/<title ID> como
        // enlace, una romfs/ real a traves de el servia el
        // RomFS de otra carpeta (gemelo de r197 (01-10) en
        // las fuentes de firmware).
        // r199 (01-7): la propia base (peanuts/) enlazada
        // escapaba a la guarda de ancestros de r198 (01-8):
        // trabajo/ real a traves de ella servia el RomFS de
        // otra carpeta. Gemelos en manifiestoDirecto,
        // montarAOC y fuenteFirmware.
        if let base,
           !PartidasJuegoView.esEnlace(base),
           !PartidasJuegoView.esEnlace(
               base.appendingPathComponent("trabajo")),
           !PartidasJuegoView.esEnlace(
               base.appendingPathComponent("trabajo/\(titleID)")) {
            let trabajo = base.appendingPathComponent(
                "trabajo/\(titleID)", isDirectory: true)
            if !PartidasJuegoView.esEnlace(
                trabajo.appendingPathComponent("importado")) {
                candidatas.append(trabajo.appendingPathComponent(
                    "importado/romfs", isDirectory: true))
            }
            candidatas.append(trabajo.appendingPathComponent(
                "romfs", isDirectory: true))
        }
        for carpeta in candidatas {
            // r196 (01-4): la carpeta romfs/ del pack o del
            // trabajo como enlace (o archivo) se servia tal
            // cual: el RomFS salia de otra carpeta, contra la
            // guarda de enlaces del resto del pack.
            var esCarpeta: ObjCBool = false
            if !PartidasJuegoView.esEnlace(carpeta),
               FileManager.default.fileExists(
                   atPath: carpeta.path, isDirectory: &esCarpeta),
               esCarpeta.boolValue {
                return carpeta.path
            }
        }
        return nil
    }

    /// Fila `clave<TAB>valor` de pack.tsv (también `clave=valor` por
    /// si un pack traído de fuera lo escribe así).
    private static func filaPackTSV(pack: URL, clave: String) -> String? {
        filasPackTSV(pack: pack, clave: clave).first
    }

    /// Todas las filas de una clave (las `aoc` son una por DLC:
    /// `aoc<TAB><índice><TAB><ruta>`, el valor lleva su tabulador).
    private static func filasPackTSV(pack: URL, clave: String) -> [String] {
        // pack.tsv enlazado dentro de un pack real: sus
        // filas (romfs, aoc, overlays) salían de otra
        // carpeta como si fueran del pack construido.
        guard !PartidasJuegoView.esEnlace(
                  pack.appendingPathComponent("pack.tsv")),
              let datos = pack.appendingPathComponent("pack.tsv")
                .datosSiNoPasaDe(1 << 20),
              // r203 (01-10): un NUL en pack.tsv lo rechaza
              // entero el host (leer_pack_tsv, memchr) y el
              // arranque dice pack danado; aqui las filas
              // se leian igual y la pagina/overlays daban
              // por bueno un pack que no arranca.
              !datos.contains(0),
              let texto = String(data: datos, encoding: .utf8)
        else { return [] }
        var valores: [String] = []
        // Líneas físicas: isNewline parte también por
        // U+2028/U+2029/NEL/VT/FF y una ruta con uno de
        // esos caracteres se cortaba y su cola salía
        // como otra fila (aoc/romfs) del pack (r54).
        for linea in ModKits.lineasFisicas(texto) {
            let limpia = linea
            let campos = limpia.split(
                separator: "\t", maxSplits: 1,
                omittingEmptySubsequences: false)
            // trim() de Java, como Pack.read: con
            // .whitespaces un NBSP alrededor de clave o
            // valor se quitaba y aplicaba un overlay/
            // RomFS que allí no casa, y un U+0001 que
            // allí se recorta aquí rompía la fila. El
            // valor vacío también cuenta: la primera
            // fila ui_shape vacía manda allí y aquí se
            // saltaba a la segunda con carpeta.
            if campos.count == 2,
               ModKits.recortarJava(String(campos[0]))
                   .lowercased() == clave {
                valores.append(
                    ModKits.recortarJava(String(campos[1])))
            } else if let igual = limpia.firstIndex(of: "="),
                      // r201 (01-1): el host (leer_pack_tsv)
                      // recorta clave y valor tambien en la
                      // rama clave=valor: «romfs = /ruta» o
                      // « romfs=/ruta» casaba alli y aqui no,
                      // y la fila se perdia en silencio.
                      ModKits.recortarJava(
                          String(limpia[..<igual]))
                          .lowercased() == clave {
                valores.append(ModKits.recortarJava(
                    String(limpia[limpia.index(after: igual)...])))
            }
        }
        return valores
    }

    /// Overlays que el pack trae en sus filas `scene_res`,
    /// `variant` y `ui_shape` (pack_android.py
    /// scene_overlays/variant_overlays/ui_overlay), ya
    /// validados contra el pack: nombre con el alfabeto del
    /// original, carpeta relativa sin salir del pack, sin
    /// enlaces y existente. El packer los escribía y nadie
    /// los consumía al arrancar (r21-packer, pasada 39):
    /// la escena elegida, la UI a otra forma y el RomFS de
    /// la variante nunca llegaban al motor.
    struct OverlaysPack {
        var escenas: [(nombre: String, carpeta: String)] = []
        var variantes: [(nombre: String, overlay: String?,
                         lista: Bool)] = []
        var uiForma: String?
    }

    private static let cerrojoOverlays = NSLock()
    private static var cacheOverlays:
        [String: (sello: String, valor: OverlaysPack)] = [:]

    /// Presión de memoria (r287 (09-1)): overlays
    /// es puro (sale de pack.tsv) y era de las
    /// cachés que el aviso de iOS no soltaba.
    static func soltarCachesPresion() {
        cerrojoOverlays.lock()
        cacheOverlays.removeAll()
        cerrojoOverlays.unlock()
    }

    static func overlaysPack(titleID: String, usarCache: Bool = true) -> OverlaysPack {
        guard let pack = pack(titleID: titleID),
              packSinEnlaces(pack) else {
            return OverlaysPack()
        }
        // Cacheado por sello de pack.tsv: la página del juego
        // lo pide en cada render y releer hasta 1 MiB por
        // tecla era el coste que LocalRed ya evitó igual.
        let valores = try? pack.appendingPathComponent("pack.tsv")
            .resourceValues(forKeys: [.fileSizeKey,
                                      .contentModificationDateKey])
        let sello = "\(valores?.fileSize ?? -1)\u{1}"
            + "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        cerrojoOverlays.lock()
        let guardado = usarCache ? cacheOverlays[titleID] : nil
        cerrojoOverlays.unlock()
        if let guardado, guardado.sello == sello {
            // El sello es solo pack.tsv: borrar o restaurar
            // el main.patched.bin de una variante (o una
            // carpeta de overlay) sin tocar pack.tsv
            // dejaba la caché diciendo «lista» de una
            // variante que ya no está, y el arranque
            // emitía DM_PATCH_VARIANT a un main ausente.
            // Se revalida lo que la caché afirma que
            // existe; si algo cambió, se relee entero.
            func carpetaExiste(_ ruta: String?) -> Bool {
                guard let ruta else { return true }
                // Sin enlaces, como la lectura fresca
                // (carpetaValida): sustituir la carpeta de
                // escena/UI/variante —o un ancestro suyo
                // dentro del pack— por un enlace a otra
                // carpeta pasaba la revalidación y el
                // arranque emitía el overlay enlazado.
                var url = URL(fileURLWithPath: ruta)
                while url.path != pack.path,
                      url.path.hasPrefix(pack.path + "/") {
                    if PartidasJuegoView.esEnlace(url) {
                        return false
                    }
                    url = url.deletingLastPathComponent()
                }
                var esCarpeta: ObjCBool = false
                return FileManager.default.fileExists(
                    atPath: ruta, isDirectory: &esCarpeta)
                    && esCarpeta.boolValue
            }
            let valor = guardado.valor
            let vigente = valor.escenas.allSatisfy {
                    carpetaExiste($0.carpeta)
                }
                && carpetaExiste(valor.uiForma)
                && valor.variantes.allSatisfy { variante in
                    guard carpetaExiste(variante.overlay)
                    else { return false }
                    let main = pack
                        .appendingPathComponent(
                            variante.nombre, isDirectory: true)
                        .appendingPathComponent(
                            "main.patched.bin")
                    let lista = !PartidasJuegoView.esEnlace(
                            main.deletingLastPathComponent())
                        && !PartidasJuegoView.esEnlace(main)
                        && ((try? main.resourceValues(
                            forKeys: [.fileSizeKey,
                                      .isRegularFileKey]))
                            .map { ($0.fileSize ?? 0) > 0
                                && $0.isRegularFile == true }
                            ?? false)
                    return lista == variante.lista
                }
            if vigente { return valor }
        }
        var resultado = OverlaysPack()
        // r200 (01-5): la revalidacion de la cache solo
        // comprueba lo que la cache afirma que existe; una
        // escena/UI declarada cuya carpeta aun no estaba
        // (construccion a medias, carpeta restaurada en
        // Archivos) quedaba fuera para siempre sin tocar
        // pack.tsv, aunque la carpeta apareciera despues.
        // Si algo declarado no resolvio, no se cachea: la
        // pagina relee y la carpeta nueva entra sola. La
        // variante ya se revalida por su lista/main.
        var incompleto = false
        func nombreValido(_ nombre: String) -> Bool {
            // r197 (01-7): isLetter/isNumber aceptan Unicode
            // («variante-ñ», digitos arabes) y count cuenta
            // grafemas, contra el alfabeto ASCII de 64 bytes
            // que el catalogo exige a las variantes
            // (Modelos.swift): una fila asi nunca casa con la
            // eleccion y su carpeta se servia igual.
            !nombre.isEmpty && nombre.utf8.count <= 64
                && nombre.utf8.allSatisfy {
                    (65...90).contains($0)
                        || (97...122).contains($0)
                        || (48...57).contains($0)
                        || $0 == 95 || $0 == 45
                }
        }
        // Carpeta del overlay dentro del pack, como
        // SceneRes.overlay/Pack.variantRomfs del original
        // (nunca fuera del pack) y sin seguir enlaces: el
        // pack vive en Documents visible y un enlace en
        // scene_res/<preset> servía archivos de otra carpeta
        // como si fueran del pack.
        func carpetaValida(_ relativa: String) -> String? {
            // trim() de Java: un NBSP pegado a la carpeta
            // no se quita allí y la carpeta no casa.
            let limpia = ModKits.recortarJava(relativa)
            guard !limpia.isEmpty, limpia != "-",
                  !limpia.hasPrefix("/"), !limpia.contains(":")
            else { return nil }
            let componentes = limpia.split(separator: "/")
                .map(String.init)
            guard !componentes.isEmpty,
                  componentes.allSatisfy({
                      !$0.isEmpty && $0 != "." && $0 != ".."
                  })
            else { return nil }
            var url = pack
            for componente in componentes {
                url = url.appendingPathComponent(
                    componente, isDirectory: true)
                if PartidasJuegoView.esEnlace(url) { return nil }
            }
            var esCarpeta: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &esCarpeta),
                  esCarpeta.boolValue
            else { return nil }
            return url.path
        }
        for fila in filasPackTSV(pack: pack, clave: "scene_res") {
            let campos = fila.split(separator: "\t", maxSplits: 1,
                      omittingEmptySubsequences: false)
                .map(String.init)
            guard campos.count == 2, nombreValido(campos[0])
            else { continue }
            // Fila repetida: la última gana, como el mapa
            // Pack.scenes del original, también si su
            // carpeta no está: conservar la anterior
            // aplicaba un overlay que allí no se aplica.
            // r197 (01-7): «Foo»/«foo» son la misma carpeta
            // en APFS y el catalogo las trata como gemelas;
            // aqui quedaban las dos y la eleccion cogia la
            // primera, no la ultima fila.
            resultado.escenas.removeAll {
                minusculasASCII($0.nombre)
                    == minusculasASCII(campos[0])
            }
            if let carpeta = carpetaValida(campos[1]) {
                resultado.escenas.append((campos[0], carpeta))
            } else if !ModKits.recortarJava(campos[1]).isEmpty,
                      ModKits.recortarJava(campos[1]) != "-" {
                incompleto = true   // r200 (01-5)
            }
        }
        for fila in filasPackTSV(pack: pack, clave: "variant") {
            let campos = fila.split(separator: "\t", maxSplits: 1,
                      omittingEmptySubsequences: false)
                .map(String.init)
            guard campos.count == 2, nombreValido(campos[0])
            else { continue }
            // Completa como Pack.variantReady: su fila y su
            // main.patched.bin en <pack>/<variante>/.
            let carpetaVariante = pack.appendingPathComponent(
                campos[0], isDirectory: true)
            let mainVariante = carpetaVariante
                .appendingPathComponent("main.patched.bin")
            // «-» significa que la variante solo cambia el código.
            // Si el pack declara datos, el código los necesita.
            // r200 (01-9): carpetaValida recorta como Java
            // (« -» es «-» y no declara datos) pero la lista
            // comparaba crudo: una variante de solo codigo
            // con espacios alrededor del guion nunca estaba
            // lista y no arrancaba.
            let overlay = carpetaValida(campos[1])
            let lista = (ModKits.recortarJava(campos[1]) == "-"
                         || overlay != nil)
                && !PartidasJuegoView.esEnlace(carpetaVariante)
                && !PartidasJuegoView.esEnlace(mainVariante)
                && ((try? mainVariante.resourceValues(
                    forKeys: [.fileSizeKey, .isRegularFileKey]))
                    .map { ($0.fileSize ?? 0) > 0
                        && $0.isRegularFile == true } ?? false)
            resultado.variantes.removeAll {
                minusculasASCII($0.nombre)
                    == minusculasASCII(campos[0])
            }   // r197 (01-7): gemelas por caja, como escenas
            resultado.variantes.append(
                (campos[0], overlay, lista))
        }
        if let fila = filaPackTSV(pack: pack, clave: "ui_shape") {
            resultado.uiForma = carpetaValida(fila)
            if resultado.uiForma == nil,
               !ModKits.recortarJava(fila).isEmpty,
               ModKits.recortarJava(fila) != "-" {
                incompleto = true   // r200 (01-5)
            }
        }
        // r287 (07-1): el tope era de packs (65),
        // no de filas por pack: pack.tsv de 1 MiB
        // con decenas de miles de scene_res a la
        // misma carpeta retenía esa lista por pack
        // todo el proceso. Pasado un total
        // generoso se devuelve igual sin cachear,
        // como buildsPack (r130); un pack real
        // trae un puñado de escenas/variantes.
        if !incompleto,
           resultado.escenas.count
               + resultado.variantes.count <= 8192 {
            cerrojoOverlays.lock()
            if cacheOverlays.count > 64 { cacheOverlays.removeAll() }
            cacheOverlays[titleID] = (sello, resultado)
            cerrojoOverlays.unlock()
        }
        return resultado
    }

    /// Variante que el arranque dispara sin línea manual,
    /// como GameActivity del original: la de fps cuando el
    /// límite efectivo (elección, defecto del perfil o
    /// global) es el ritmo de su etiqueta («60fps» de
    /// Animal Crossing, que por defecto ya arranca a 60) y
    /// la de aspecto cuando la relación elegida es su
    /// etiqueta («4:3»). La etiqueta sale del catálogo
    /// (fila variant del perfil); sin catálogo se cae al
    /// nombre de la fila del pack («60», «43»), como antes.
    /// La de fps gana a la de aspecto (un main por
    /// arranque). nil = ninguna.
    static func varianteDisparada(
        overlays: OverlaysPack, limiteFps: Int?,
        relacionAspecto: String?,
        catalogo: JuegoCatalogo? = nil
    ) -> (nombre: String, esFps: Bool, lista: Bool,
          overlay: String?)? {
        func fila(_ nombre: String)
            -> (nombre: String, overlay: String?, lista: Bool)? {
            // r198 (01-5): tras r197 (01-7) las gemelas por
            // caja son una fila; la eleccion/manual con otra
            // caja que la fila («Foo» contra «foo», misma
            // carpeta en APFS) no casaba y se decia ausente.
            overlays.variantes.first(where: {
                minusculasASCII($0.nombre) == minusculasASCII(nombre)
            })
        }
        if let limiteFps, limiteFps > 0 {
            if let v = catalogo?.variantes.first(where: {
                $0.etiqueta == "\(limiteFps)fps"
            }), let fps = fila(v.nombre) {
                return (fps.nombre, true, fps.lista, fps.overlay)
            }
            if catalogo == nil || catalogo?.variantes.isEmpty == true,
               let fps = fila("\(limiteFps)") {
                return (fps.nombre, true, fps.lista, fps.overlay)
            }
        }
        if let relacionAspecto, relacionAspecto != "16:9" {
            if let v = catalogo?.variantes.first(where: {
                $0.etiqueta == relacionAspecto
            }), let aspecto = fila(v.nombre) {
                return (aspecto.nombre, false, aspecto.lista,
                        aspecto.overlay)
            }
            if catalogo == nil || catalogo?.variantes.isEmpty == true {
                let digitos = relacionAspecto
                    .replacingOccurrences(of: ":", with: "")
                if let aspecto = fila(digitos) {
                    return (aspecto.nombre, false, aspecto.lista,
                            aspecto.overlay)
                }
            }
        }
        return nil
    }

    /// Resuelve una especificación guardada (fila romfs o romfs.txt)
    /// a algo que el host monte hoy: `nsp:<base>[|<actualización>]`
    /// con cada archivo rebasado si el contenedor cambió;
    /// `<directo>/nsp-direct.tsv:romfs` (la forma que pack_ios
    /// guarda de un build directo) traducida a esa `nsp:` leyendo el
    /// manifiesto, como Pack.romfsPath del original;
    /// `<ruta>.nup:base/romfs` y hermanas con la ruta rebasada;
    /// ruta absoluta si existe; ruta relativa contra el pack, el
    /// trabajo, trabajo/importado, la carpeta de juegos y la
    /// carpeta de volcado del juego. nil si nada de eso existe,
    /// para que el siguiente candidato de `romfs` pueda ganar.
    private static func resolverSpec(_ valor: String, pack: URL,
                                     titleID: String,
                                     carpetaJuegos: URL?,
                                     juego: JuegoBiblioteca?) -> String? {
        var spec = ModKits.recortarJava(valor)
        guard !spec.isEmpty, !spec.utf8.contains(0) else { return nil }
        // r195 (01-3): pelar «nup:»/«xci:» en bucle, no por
        // recursión: una fila de pack.tsv con el prefijo
        // repetido decenas de miles de veces desbordaba la
        // pila al arrancar.
        while true {
            let cabeza = minusculasASCII(
                String(spec.prefix(4)))
            guard cabeza == "nup:" || cabeza == "xci:"
            else { break }
            spec = ModKits.recortarJava(
                String(spec.dropFirst(4)))
            guard !spec.isEmpty else { return nil }
        }
        let minusculas = minusculasASCII(spec)
        if minusculas.hasPrefix("nsp:") {
            // Cada archivo se rebasa por su nombre contra lo
            // escaneado; el que no aparezca queda tal cual y la
            // validación de preparar lo nombra en español.
            let partes = spec.dropFirst(4)
                .split(separator: "|", omittingEmptySubsequences: false)
                .map(String.init)
            guard (1...2).contains(partes.count),
                  partes.allSatisfy({ !$0.isEmpty }) else { return nil }
            let resueltas = partes.map {
                rebasarVolcado($0, juego: juego,
                               carpetaJuegos: carpetaJuegos) ?? $0
            }
            return "nsp:" + resueltas.joined(separator: "|")
        }
        // «nup:»/«xci:» ya pelados arriba (r195 (01-3)): no
        // es una forma que el host monte; se resuelve el
        // archivo que nombra, como una ruta guardada.
        // r196 (01-2): la marca en medio («...:romfsXYZ» o
        // basura delante rebasada por nombre) montaba el
        // manifiesto igual; la forma emitida es sufijo exacto.
        if minusculas.hasSuffix("nsp-direct.tsv:romfs") {
            let rutaManifiesto = String(
                spec.dropLast(":romfs".count))
            let manifiesto = leerManifiestoDirecto(
                    ruta: resolverRuta(rutaManifiesto, pack: pack,
                                       titleID: titleID,
                                       carpetaJuegos: carpetaJuegos,
                                       juego: juego) ?? rutaManifiesto,
                    titleID: titleID)
                ?? manifiestoDirecto(titleID: titleID)
            guard let manifiesto else { return nil }
            return specDesdeManifiesto(manifiesto, juego: juego,
                                       carpetaJuegos: carpetaJuegos)
        }
        // «<ruta>.nup:base/romfs» y hermanas: se resuelve la
        // ruta y se conserva el sufijo de montaje.
        // r198 (01-2): bastaba que la marca apareciera en
        // cualquier sitio y con cualquier cola («:base/basura»,
        // «:update/abc/romfs», una carpeta «x:base/romfs»): la
        // spec se devolvia tal cual y el host la rechazaba al
        // montar en vez de caer al siguiente candidato. La
        // forma que nup_image.h monta es archivo .nup/.nsp y
        // selector exacto (base, update/<version>,
        // addon/<title ID>, aoc/<indice> o
        // program/<n>/base|update/<version>, con /romfs
        // opcional); el selector de programa ni se reconocia.
        if let rango = minusculas.range(
            of: ":(base|update/[0-9]{1,10}|addon/[0-9a-f]{16}"
                + "|aoc/[0-9]{1,4}"
                + "|program/([1-9]|1[0-5])/(base|update/[0-9]{1,10}))"
                + "(/romfs)?/?\\z",
            options: .regularExpression) {
            let ruta = String(spec[..<rango.lowerBound])
            let sufijo = String(spec[rango.lowerBound...])
            let selector = minusculas[rango]
                .dropFirst().split(separator: "/")
                .map(String.init)
            let numeroOK = selector.enumerated()
                .allSatisfy { indice, parte in
                // Solo la version de update y el indice de
                // aoc tienen cota: el title ID de addon (16
                // hex, puede ser todo digitos) y el numero de
                // programa (ya 1...15 por la forma) no.
                let esVersion = parte.count > 4
                    && (selector.first == "update"
                        || (selector.first == "program"
                            && indice == 3))
                let esIndice = selector.first == "aoc"
                    && indice == 1
                guard parte.allSatisfy({
                    $0.isASCII && $0.isNumber
                }), esVersion || esIndice
                else { return true }
                // update/<version> cabe en u32 y aoc/<indice>
                // en 12 bits, como exige nup_image.h.
                return (UInt64(parte) ?? .max)
                    <= (selector.first == "aoc" ? 4095 : 4294967295)
            }
            // r199 (01-5): la extension se miraba en la
            // ruta cruda y «JUEGO.NUP:base/romfs» se
            // rechazaba, aunque sin selector la misma ruta
            // si se acepta (minuscula.hasSuffix abajo).
            guard numeroOK,
                  minusculasASCII(ruta).hasSuffix(".nup")
                      || minusculasASCII(ruta).hasSuffix(".nsp"),
                  let resuelta = resolverRuta(
                      ruta, pack: pack, titleID: titleID,
                      carpetaJuegos: carpetaJuegos, juego: juego)
            else { return nil }
            return resuelta + sufijo
        }
        if [":base/", ":update/", ":addon/", ":aoc/", ":program/"]
            .contains(where: { minusculas.contains($0) }) {
            return nil
        }
        guard let ruta = resolverRuta(spec, pack: pack, titleID: titleID,
                                      carpetaJuegos: carpetaJuegos,
                                      juego: juego)
        else { return nil }
        let minuscula = minusculasASCII(ruta)
        if minuscula.hasSuffix(".nup") { return ruta + ":base/romfs" }
        // Un NSP/XCI suelto se monta por el lector de
        // volcados (nsp:), no como carpeta RomFS.
        if minuscula.hasSuffix(".nsp")
            || minuscula.hasSuffix(".xci") {
            return "nsp:" + ruta
        }
        return ruta
    }

    /// Ruta hoy de un archivo de volcado guardado (base,
    /// actualización o DLC de un manifiesto directo): tal cual si
    /// existe; si el contenedor cambió, por su nombre contra los
    /// archivos escaneados del juego y la carpeta de juegos.
    private static func rebasarVolcado(_ ruta: String,
                                       juego: JuegoBiblioteca?,
                                       carpetaJuegos: URL?) -> String? {
        // r198 (01-3): bastaba que existiera: una carpeta
        // «juego.nsp» o un archivo vacio se servia como base/
        // actualizacion/DLC y el host fallaba al montar en
        // vez de rebasar al archivo de verdad o decirlo.
        func archivoDeVerdad(_ ruta: String) -> Bool {
            let valores = try? URL(fileURLWithPath: ruta)
                .resourceValues(forKeys: [.isRegularFileKey,
                                          .fileSizeKey])
            return valores?.isRegularFile == true
                && (valores?.fileSize ?? 0) > 0
        }
        if archivoDeVerdad(ruta) { return ruta }
        let nombre = URL(fileURLWithPath: ruta).lastPathComponent
        if let carpetaJuegos, let juego {
            for archivo in juego.archivos where archivo.nombre == nombre {
                let candidata = carpetaJuegos
                    .appendingPathComponent(archivo.rutaRelativa)
                if archivoDeVerdad(candidata.path) {
                    return candidata.path
                }
            }
            let suelta = carpetaJuegos.appendingPathComponent(nombre)
            if archivoDeVerdad(suelta.path) { return suelta.path }
        }
        return nil
    }

    private static func resolverRuta(_ ruta: String, pack: URL,
                                     titleID: String,
                                     carpetaJuegos: URL?,
                                     juego: JuegoBiblioteca? = nil) -> String? {
        let fm = FileManager.default
        // Una ruta relativa pertenece al volcado o al pack, nunca
        // al directorio de trabajo incidental del proceso.
        guard !ruta.isEmpty, !ruta.utf8.contains(0),
              !ruta.split(separator: "/").contains("..") else { return nil }
        // r198 (01-10): «.» (o «./», «romfs/.») resolvia al
        // propio pack/trabajo y se montaba entero como RomFS.
        // Los componentes «.» no nombran nada: fuera, y si no
        // queda ruta no hay spec que resolver.
        let componentesRuta = ruta.split(separator: "/")
            .map(String.init).filter { $0 != "." }
        guard !componentesRuta.isEmpty else { return nil }
        let rutaLimpia = (ruta.hasPrefix("/") ? "/" : "")
            + componentesRuta.joined(separator: "/")
        // r199 (01-6): bastaba que existiera: un FIFO, un
        // socket o un archivo vacio nombrado por la spec
        // se servia como RomFS/manifiesto/DLC y el host
        // fallaba (o se colgaba abriendo el FIFO) en vez
        // de caer al siguiente candidato. Carpeta de
        // verdad o archivo regular no vacio, como ya
        // exigen rebasarVolcado y archivoEnPack.
        func esServible(_ ruta: String) -> Bool {
            let valores = try? URL(fileURLWithPath: ruta)
                .resourceValues(forKeys: [.isDirectoryKey,
                                          .isRegularFileKey,
                                          .fileSizeKey])
            return valores?.isDirectory == true
                || (valores?.isRegularFile == true
                    && (valores?.fileSize ?? 0) > 0)
        }
        if rutaLimpia.hasPrefix("/"), esServible(rutaLimpia) { return rutaLimpia }
        var candidatas: [URL] = []
        if rutaLimpia.hasPrefix("/") {
            // Ruta guardada de otro contenedor (LiveContainer cambia
            // el UUID): se rebasa por el tramo conocido que traiga.
            for marca in ["/packs/\(titleID)/", "/trabajo/\(titleID)/"] {
                if let rango = rutaLimpia.range(of: marca) {
                    let resto = String(rutaLimpia[rango.upperBound...])
                    candidatas.append(pack.appendingPathComponent(resto))
                    if let base {
                        candidatas.append(base.appendingPathComponent(
                            "trabajo/\(titleID)/\(resto)"))
                        candidatas.append(base.appendingPathComponent(
                            "trabajo/\(titleID)/importado/\(resto)"))
                    }
                }
            }
            let nombre = URL(fileURLWithPath: rutaLimpia).lastPathComponent
            candidatas.append(pack.appendingPathComponent(nombre))
            if let base {
                candidatas.append(base.appendingPathComponent(
                    "trabajo/\(titleID)/importado/\(nombre)"))
                candidatas.append(base.appendingPathComponent(
                    "trabajo/\(titleID)/\(nombre)"))
            }
            if let carpetaJuegos {
                candidatas.append(carpetaJuegos.appendingPathComponent(nombre))
                if let juego {
                    for archivo in juego.archivos
                    where archivo.nombre == nombre {
                        candidatas.append(carpetaJuegos
                            .appendingPathComponent(archivo.rutaRelativa))
                    }
                }
            }
        } else {
            candidatas.append(pack.appendingPathComponent(rutaLimpia))
            if let base {
                candidatas.append(base.appendingPathComponent(
                    "trabajo/\(titleID)/\(rutaLimpia)"))
                candidatas.append(base.appendingPathComponent(
                    "trabajo/\(titleID)/importado/\(rutaLimpia)"))
                candidatas.append(base.appendingPathComponent(rutaLimpia))
            }
            if let carpetaJuegos {
                candidatas.append(carpetaJuegos.appendingPathComponent(rutaLimpia))
                // Las filas de un volcado en carpeta son relativas
                // a ESA carpeta (updates/<v>/romfs, dlc/<id>/0/romfs),
                // no a la raíz de la carpeta de juegos.
                if let juego {
                    for archivo in juego.archivos {
                        candidatas.append(carpetaJuegos
                            .appendingPathComponent(archivo.rutaRelativa)
                            .appendingPathComponent(rutaLimpia))
                    }
                }
            }
            // Relativa guardada con su prefijo de carpeta incluido.
            for prefijo in ["packs/\(titleID)/", "trabajo/\(titleID)/",
                            "importado/"] where rutaLimpia.hasPrefix(prefijo) {
                let resto = String(rutaLimpia.dropFirst(prefijo.count))
                candidatas.append(pack.appendingPathComponent(resto))
                if let base {
                    candidatas.append(base.appendingPathComponent(
                        "trabajo/\(titleID)/importado/\(resto)"))
                    candidatas.append(base.appendingPathComponent(
                        "trabajo/\(titleID)/\(resto)"))
                }
            }
        }
        for candidata in candidatas where esServible(candidata.path) {
            return candidata.path
        }
        return nil
    }

    // MARK: - Directo NSP/XCI y DLC (AOC)

    /// Manifiesto de una importación directa (`nsp-direct.tsv` de
    /// nximport_extract_exefs): qué archivo es el base, cuál la
    /// actualización y qué archivo trae cada DLC por su índice.
    struct ManifiestoDirecto {
        var base: String?
        var actualizacion: String?
        var aoc: [Int: String] = [:]
    }

    private static func leerManifiestoDirecto(ruta: String,
                                              titleID: String)
        -> ManifiestoDirecto? {
        guard !PartidasJuegoView.esEnlace(
                  URL(fileURLWithPath: ruta)),
              let datos = URL(fileURLWithPath: ruta)
                .datosSiNoPasaDe(1 << 20),
              let texto = String(data: datos, encoding: .utf8)
        else { return nil }
        var manifiesto = ManifiestoDirecto()
        var formatoOK = false
        var formatoVisto = false
        var actualizacionVista = false
        // r197 (01-3): la fila title_id que nx_direct.c escribe
        // se ignoraba: un manifiesto de otro juego dejado en
        // trabajo/<title ID> (o nombrado por una spec) montaba
        // su base/actualizacion como las de este juego. Si la
        // fila viene y no es este title ID, no es su manifiesto.
        var tituloAjeno = false
        var tituloVisto = false
        let baseNumerica = UInt64(titleID, radix: 16)
        for linea in ModKits.lineasFisicas(texto) {
            let campos = linea.split(separator: "\t",
                                     omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(
                    in: CharacterSet(charactersIn: "\r")) }
            guard campos.count >= 2 else { continue }
            // r193 (01-10): duplicados de format/base/update
            // ganaba el último, al revés que las filas aoc
            // (r192: primera válida gana); un base vacío tumbaba
            // el manifiesto entero aunque otra fila lo trajera.
            // r194 (01-4): la ruta puede llevar tabuladores; partir
            // sin maxSplits la truncaba a campos[1] (base/update) o
            // campos[3] (aoc). Se reconstruye uniendo el resto.
            switch campos[0] {
            case "format":
                if !formatoVisto {
                    formatoVisto = true
                    formatoOK = campos[1] == "1"
                }
            case "title_id":
                if !tituloVisto {
                    tituloVisto = true
                    tituloAjeno = minusculasASCII(campos[1])
                        != minusculasASCII(titleID)
                }
            case "base":
                let ruta = campos[1...].joined(separator: "\t")
                if manifiesto.base == nil, !ruta.isEmpty {
                    manifiesto.base = ruta
                }
            case "update":
                if !actualizacionVista {
                    actualizacionVista = true
                    let ruta = campos[1...].joined(separator: "\t")
                    manifiesto.actualizacion = ruta.isEmpty
                        ? nil : ruta
                }
            case "aoc":
                // r192 (01-1): archivo vacío montaba el propio
                // pack como «<índice>.nsp» (rebasarVolcado("")
                // cae en la carpeta del pack, que existe).
                // r192 (01-2): duplicados ganaba el último y se
                // guardaban índices fuera de 1...2000 que el
                // montaje nunca busca; primera fila válida gana,
                // como en aoc.txt/pack.tsv.
                let rutaAOC = campos.count >= 4
                    ? campos[3...].joined(separator: "\t") : ""
                // r197 (01-4): el title ID del DLC (campos[2],
                // nx_direct.c) se ignoraba: una fila con el DLC
                // de otro juego (o de otro indice) se montaba en
                // este indice. El de este DLC es base + 0x1000 +
                // indice (hle_misc.c); si no casa, la fila no es
                // de este DLC.
                if campos.count >= 4, let indice = Int(campos[1]),
                   (1...2000).contains(indice),
                   baseNumerica.map({
                       UInt64(campos[2], radix: 16)
                           == $0 &+ 0x1000 &+ UInt64(indice)
                   }) ?? true,
                   !rutaAOC.isEmpty,
                   manifiesto.aoc[indice] == nil {
                    manifiesto.aoc[indice] = rutaAOC
                }
            default: break
            }
        }
        return formatoOK && !tituloAjeno
            && manifiesto.base != nil ? manifiesto : nil
    }

    /// El manifiesto directo de este juego en el trabajo de
    /// construcción: el más reciente de la importación completa
    /// (con actualización/DLC) y la solo-base del backend, para
    /// que una importación vieja no resucite partes ya quitadas.
    private static func manifiestoDirecto(titleID: String)
        -> ManifiestoDirecto? {
        guard let base else { return nil }
        let trabajo = base.appendingPathComponent(
            "trabajo/\(titleID)", isDirectory: true)
        let candidatas = [
            trabajo.appendingPathComponent(
                "importado/\(titleID)-completo/nsp-direct.tsv"),
            trabajo.appendingPathComponent(
                "importado/\(titleID)/nsp-direct.tsv"),
            trabajo.appendingPathComponent("nsp-direct.tsv"),
        ].sorted {
            let fecha = { (url: URL) in
                (try? url.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
            }
            return fecha($0) > fecha($1)
        }
        // r196 (01-1): si el manifiesto mas reciente existe
        // pero no se puede leer, caer al anterior resucitaba
        // la actualizacion/DLC que la importacion nueva quito.
        // El mas reciente que existe manda, tambien roto.
        for candidata in candidatas
        where FileManager.default.fileExists(atPath: candidata.path)
            || PartidasJuegoView.esEnlace(candidata) {
            // r198 (01-8): solo se miraba el enlace del propio
            // manifiesto; con trabajo/, trabajo/<title ID> o
            // importado/ como enlace, el manifiesto real de
            // otra carpeta montaba su base/DLC como de este
            // juego. El mas reciente manda tambien asi: no se
            // cae al anterior.
            let ancestros = [
                base,   // r199 (01-7): la base enlazada, idem
                base.appendingPathComponent("trabajo"),
                trabajo,
                trabajo.appendingPathComponent("importado"),
                candidata.deletingLastPathComponent(),
            ]
            guard ancestros.allSatisfy({
                !PartidasJuegoView.esEnlace($0)
            }) else { return nil }
            return leerManifiestoDirecto(ruta: candidata.path,
                                         titleID: titleID)
        }
        return nil
    }

    /// `nsp:<base>[|<actualización>]` de un manifiesto, con las
    /// rutas rebasadas a hoy (la que no aparezca queda tal cual
    /// para que la validación la nombre).
    private static func specDesdeManifiesto(
        _ manifiesto: ManifiestoDirecto, juego: JuegoBiblioteca?,
        carpetaJuegos: URL?) -> String? {
        guard let baseRuta = manifiesto.base else { return nil }
        var spec = "nsp:" + (rebasarVolcado(baseRuta, juego: juego,
                                            carpetaJuegos: carpetaJuegos)
                             ?? baseRuta)
        if let actualizacion = manifiesto.actualizacion,
           actualizacion != baseRuta {
            spec += "|" + (rebasarVolcado(actualizacion, juego: juego,
                                          carpetaJuegos: carpetaJuegos)
                           ?? actualizacion)
        }
        return spec
    }

    struct ResultadoAOC {
        var directorio: URL?
        var montados: [Int] = []
        var saltados: [String] = []
        /// Algún DLC se lee de su NSP/XCI cifrado: el host necesita
        /// prod.keys (DM_NX_KEYS) para montarlo.
        var necesitaClaves = false
    }

    /// Monta los DLC del pack en DM_AOC_DIR como Pack.aocLinks +
    /// GameActivity.aocLinks del original: enlaces simbólicos
    /// `<índice>` → carpeta RomFS del volcado, `<índice>.nup` →
    /// el .nup que trae el addon, `<índice>.nsp` → el NSP del DLC
    /// (directo), que es lo que hle_fs.c aoc_dir busca y de donde
    /// el motor saca la lista de DLC que tienes. Las filas salen
    /// de aoc.txt del pack (lo que este build importó) o, en packs
    /// anteriores, de las filas aoc de pack.tsv. Un DLC que ya no
    /// está se salta y se dice; el juego arranca sin él, como en
    /// el original. Los enlaces de arranques anteriores se quitan
    /// antes, para que un DLC retirado no siga montado.
    static func montarAOC(juego: JuegoBiblioteca,
                          carpetaJuegos: URL?) -> ResultadoAOC {
        var resultado = ResultadoAOC()
        let titleID = juego.catalogo.titleID
        guard let base, let pack = pack(titleID: titleID) else {
            return resultado
        }
        let fm = FileManager.default
        // La limpieza de abajo borra hijos que no sean
        // carpetas reales: si `aoc/` o `aoc/<title ID>` es un
        // enlace simbólico, enumeraba y borraba archivos del
        // destino (p. ej. la partida viva) y creaba allí los
        // enlaces DLC. Se monta en la primera carpeta real
        // disponible; si ninguna lo es, no se monta nada y
        // el motor recibe una carpeta vacía, no el enlace.
        var directorio: URL?
        for candidato in [
            base.appendingPathComponent(
                "aoc/\(titleID)", isDirectory: true),
            base.appendingPathComponent(
                "aoc-real/\(titleID)", isDirectory: true),
        ] where !PartidasJuegoView.esEnlace(base)
                && !PartidasJuegoView.esEnlace(
                    candidato.deletingLastPathComponent())
                && !PartidasJuegoView.esEnlace(candidato) {
            try? fm.createDirectory(
                at: candidato, withIntermediateDirectories: true)
            var esCarpeta: ObjCBool = false
            if fm.fileExists(atPath: candidato.path,
                             isDirectory: &esCarpeta),
               esCarpeta.boolValue,
               !PartidasJuegoView.esEnlace(candidato) {
                directorio = candidato
                break
            }
        }
        guard let directorio else {
            resultado.saltados.append(
                "DLC: la carpeta de montaje no es una carpeta "
                + "real (enlace o archivo); no se montó ningún DLC")
            return resultado
        }
        resultado.directorio = directorio
        // Enlaces/archivos de arranques anteriores fuera; una
        // carpeta real `<índice>` se respeta (es una forma válida
        // de montar y puede ser del jugador).
        var carpetasReales: Set<String> = []
        if let listado = hijosSuperficiales(
            directorio, maximo: 4096) {
            if listado.truncado {
                // Enlaces viejos más allá del tope pueden
                // quedar montados: se dice, no se finge
                // una limpieza completa.
                resultado.saltados.append(
                    "DLC: la carpeta de montaje trae más de "
                    + "4.096 entradas; algún enlace viejo puede " // r265-08.2
                    + "seguir montado")
            }
            for hijo in listado.hijos {
                let nombre = hijo.lastPathComponent
                let esEnlace = (try? fm.destinationOfSymbolicLink(
                    atPath: hijo.path)) != nil
                var esCarpeta: ObjCBool = false
                _ = fm.fileExists(atPath: hijo.path,
                                  isDirectory: &esCarpeta)
                if !esEnlace && esCarpeta.boolValue {
                    carpetasReales.insert(nombre)
                } else if (try? fm.removeItem(at: hijo)) == nil {
                    // r230 (01-1): el borrado fallido se tragaba:
                    // un enlace viejo de un indice que el pack ya
                    // no nombra seguia montado sin decirlo (si el
                    // indice seguia, el createSymbolicLink lo
                    // decia). Se dice como la limpieza truncada.
                    resultado.saltados.append(
                        "DLC: no se pudo quitar \(nombre) de la "
                        + "carpeta de montaje; puede seguir montado")
                }
            }
        } else {
            // Sin listado no se sabe qué enlaces viejos
            // quedan montados: seguir creaba enlaces
            // encima (o fallaba «sin DLC») con un DLC
            // retirado aún montado por el host. No se
            // monta nada y el motor recibe la carpeta
            // vacía (r30).
            resultado.directorio = nil
            resultado.saltados.append(
                "DLC: no se pudo leer la carpeta de montaje; "
                + "no se montó ningún DLC")
            return resultado
        }
        // Filas «índice \t especificación» de este build.
        // De un pack enlazado no se leen (r28, como romfs):
        // sus filas montarían DLC de otra carpeta; el
        // manifiesto del trabajo sigue valiendo abajo.
        var filas: [(indice: Int, spec: String)] = []
        let packReal = packSinEnlaces(pack)
        if !packReal {
            resultado.saltados.append(
                "DLC: el pack es un enlace simbólico (o lo es "
                + "packs/ o Peanuts/); no se montó ningún DLC "
                + "de sus filas")
        }
        let aocTxt = pack.appendingPathComponent("aoc.txt")
        // aoc.txt enlazado, enorme o no UTF-8: antes
        // quedaba en cero filas sin decirlo y sin caer a
        // las filas aoc de pack.tsv (r29).
        let textoAoc = packReal
            && !PartidasJuegoView.esEnlace(aocTxt)
            ? aocTxt.datosSiNoPasaDe(1 << 20)
                .flatMap { String(data: $0, encoding: .utf8) }
            : nil
        if packReal, fm.fileExists(atPath: aocTxt.path),
           textoAoc == nil {
            resultado.saltados.append(
                "DLC: aoc.txt del pack no se pudo leer "
                + "(enlace, demasiado grande o no es texto); "
                + "se usan las filas de pack.tsv")
        }
        if let textoAoc {
            for linea in ModKits.lineasFisicas(textoAoc) {
                let campos = linea.split(separator: "\t", maxSplits: 1,
                      omittingEmptySubsequences: false)
                if campos.count == 2, let indice = Int(campos[0]) {
                    filas.append((indice, ModKits.recortarJava(
                        String(campos[1]))))
                }
            }
        } else if packReal {
            for valor in filasPackTSV(pack: pack, clave: "aoc") {
                let campos = valor.split(separator: "\t", maxSplits: 1,
                      omittingEmptySubsequences: false)
                if campos.count == 2, let indice = Int(campos[0]) {
                    filas.append((indice, ModKits.recortarJava(
                        String(campos[1]))))
                }
            }
        }
        // Primera fila por índice y spec acotada: miles de
        // duplicados en 1 MiB reintentaban el mismo enlace
        // y acumulaban mensajes con la spec entera.
        var indicesVistos: Set<Int> = []
        // r193 (01-7): una primera fila con spec vacía ganaba el
        // índice y la válida posterior se descartaba sin decirlo;
        // la primera válida gana, como en el manifiesto (r192).
        filas = filas.filter {
            (1...2000).contains($0.indice)
                && !ModKits.recortarJava($0.spec).isEmpty
                && indicesVistos.insert($0.indice).inserted
        }.map { ($0.indice, textoAcotado($0.spec, maximo: 4096)) }
        let manifiesto = manifiestoDirecto(titleID: titleID)
        for fila in filas.sorted(by: { $0.indice < $1.indice }) {
            let indice = fila.indice
            guard (1...2000).contains(indice) else { continue }
            if carpetasReales.contains(String(indice)) {
                resultado.montados.append(indice)
                continue
            }
            var nombreEnlace: String?
            var destino: String?
            let spec = fila.spec
            let minusculas = minusculasASCII(spec)
            // r194 (01-2): contains sin forma emitida ni indice:
            // una spec con la marca en medio, o :aoc/7 en la fila
            // 3, montaba manifiesto.aoc[indice] igualmente. Sufijo
            // exacto de esta fila, como el overlay de r193 (01-6).
            if minusculas.hasSuffix("nsp-direct.tsv:aoc/\(indice)"),
               let archivo = manifiesto?.aoc[indice] {
                destino = rebasarVolcado(archivo, juego: juego,
                                         carpetaJuegos: carpetaJuegos)
                nombreEnlace = "\(indice).nsp"
            // r194 (01-3): el primer |aoc/ sin mirar el sufijo:
            // nsp:/x.nsp|aoc/7 en la fila 3 montaba x como DLC 3.
            // Sufijo exacto |aoc/<indice> de esta fila.
            } else if minusculas.hasPrefix("nsp:"),
                      minusculas.hasSuffix("|aoc/\(indice)") {
                let archivo = String(spec.dropFirst(4).dropLast(
                    "|aoc/\(indice)".count))
                destino = rebasarVolcado(archivo, juego: juego,
                                         carpetaJuegos: carpetaJuegos)
                nombreEnlace = "\(indice).nsp"
            } else if let archivoAddon = {
                // r196 (01-3): el primer «:addon/» sin mirar el
                // sufijo montaba el archivo como DLC de esta
                // fila aunque la spec nombrara otra cosa tras
                // la marca. Forma emitida: ultimo marcador y
                // sufijo «:addon/<title ID 16 hex>/romfs» exacto.
                guard let rango = minusculas.range(
                        of: ":addon/", options: .backwards)
                else { return nil as String? }
                let resto = minusculas[rango.upperBound...]
                let partes = resto.split(
                    separator: "/", omittingEmptySubsequences: false)
                guard partes.count == 2, partes[1] == "romfs",
                      partes[0].count == 16,
                      partes[0].allSatisfy({
                          $0.isASCII && $0.isHexDigit
                      }),
                      // r197 (01-5): cualquier title ID de 16 hex
                      // valia: la spec de un DLC de otro juego (o
                      // de otro indice) montaba su archivo en
                      // esta fila. El de esta fila es base +
                      // 0x1000 + indice (hle_misc.c).
                      UInt64(titleID, radix: 16).map({
                          UInt64(partes[0], radix: 16)
                              == $0 &+ 0x1000 &+ UInt64(indice)
                      }) ?? true
                else { return nil as String? }
                // minusculasASCII conserva el numero de
                // caracteres: el corte vale en la spec.
                let corte = minusculas.distance(
                    from: minusculas.startIndex,
                    to: rango.lowerBound)
                return String(spec.prefix(corte)) as String?
            }() {
                let archivo = archivoAddon
                destino = resolverRuta(archivo, pack: pack,
                                       titleID: titleID,
                                       carpetaJuegos: carpetaJuegos,
                                       juego: juego)
                nombreEnlace = destino.map(minusculasASCII)?.hasSuffix(".nsp")
                    == true ? "\(indice).nsp" : "\(indice).nup"
            } else if let resuelta = resolverRuta(
                        spec, pack: pack, titleID: titleID,
                        carpetaJuegos: carpetaJuegos, juego: juego) {
                destino = resuelta
                var esCarpeta: ObjCBool = false
                _ = fm.fileExists(atPath: resuelta,
                                  isDirectory: &esCarpeta)
                if esCarpeta.boolValue {
                    nombreEnlace = String(indice)
                } else {
                    let ext = minusculasASCII(
                        URL(fileURLWithPath: resuelta).pathExtension)
                    if ["nup", "nsp", "img"].contains(ext) {
                        nombreEnlace = "\(indice).\(ext)"
                    }
                }
            }
            guard let nombreEnlace, let destino,
                  fm.fileExists(atPath: destino) else {
                resultado.saltados.append(
                    "DLC \(indice): no se encontró \(spec); "
                    + "el juego arrancará sin él.")
                continue
            }
            let enlace = directorio.appendingPathComponent(nombreEnlace)
            do {
                try fm.createSymbolicLink(
                    at: enlace,
                    withDestinationURL: URL(fileURLWithPath: destino))
                resultado.montados.append(indice)
                if nombreEnlace.hasSuffix(".nsp") {
                    resultado.necesitaClaves = true
                }
            } catch {
                resultado.saltados.append(
                    "DLC \(indice): no se pudo enlazar "
                    + "(\(motivoErrorArchivo(error))); "
                    + "el juego arrancará sin él.")
            }
        }
        // Carpetas reales de índices que el pack no nombra: el
        // motor las contará como DLC que tienes; se dicen igual.
        for nombre in carpetasReales.sorted(by: antesUTF16) {
            // r192 (01-3): una carpeta «-5» o «99999» se
            // reportaba como DLC montado aunque las filas
            // AOC sí se limitan a 1...2000.
            // r198 (01-9): Int() acepta «01» y «+1», pero el
            // host solo busca el nombre canonico %d
            // (hle_fs.c aoc_dir): esa carpeta se reportaba
            // como DLC montado que el juego nunca ve.
            if let indice = Int(nombre),
               nombre == String(indice),
               (1...2000).contains(indice),
               !resultado.montados.contains(indice) {
                resultado.montados.append(indice)
            }
        }
        resultado.montados.sort()
        return resultado
    }
}

// MARK: - Preparar el arranque

enum ArranqueJuego {
    struct Resultado {
        let correcto: Bool
        let mensaje: String
    }

    /// Prepara el host para este juego (env, log, precarga). Si
    /// devuelve correcto, hay que presentar VentanaJuegoView enseguida:
    /// la precarga ya carga módulos y el proceso queda comprometido
    /// con este juego. `carpetaJuegos` debe venir con acceso de
    /// seguridad ya abierto y no se cierra: el juego lee su .nup
    /// durante todo el proceso, como el fd que Android mantiene.
    /// Juego de este proceso (un juego por proceso): lo fija
    /// preparar y lo lee la ventana para poner el overlay y los
    /// menús sobre DmRootVC con los ajustes de ese juego.
    private(set) static var juegoEnMarchaID: String?
    /// Solo una orden manual fija la visibilidad durante la partida.
    /// Sin ella, la píldora sigue los cambios del menú en vivo.
    private(set) static var overlayManual: Bool?
    /// Último DM_COOP de las líneas del jugador en
    /// este arranque (nil sin línea manual). Si no
    /// empieza por «auto» —«automatic» cuenta, es
    /// startsWith en el original— cancela el ready:
    /// sin pestaña Jugadores ni anuncio de sala,
    /// aunque el armado/ready emitieran auto/join
    /// antes (la línea manual va después y gana).
    private(set) static var coopManual: String?
    static var coopManualCancelaLocal: Bool {
        coopManual.map { !$0.hasPrefix("auto") } ?? false
    }
    /// PN_AMIIBO/PN_COMPANION efectivos de este
    /// arranque (última línea del env del jugador,
    /// valor crudo: el motor compara «1»/«off»
    /// exactos, un « 1» no enciende amiibo). La
    /// pestaña amiibo y el panel companion del
    /// juego en marcha leen esto, no el
    /// interruptor: un manual manda sobre el
    /// toggle y cambiar la elección en el menú
    /// es para el próximo arranque, no esconde
    /// el soporte de la partida en curso (r80).
    private(set) static var amiiboEnArranque: String?
    private(set) static var companionEnArranque: String?

    /// Líneas Local del arranque (ready incluido,
    /// r79) y su consumo diferido. Asegura el
    /// idJugador antes de pedirlas —un ready sin ID
    /// válido caería al Uid fijo compartido— y pasa
    /// la fila localPlay tal cual (ausente = "").
    /// Consumir solo con líneas emitidas y armado
    /// casado con ESTE juego: el ready de un juego
    /// no consume el armado ajeno ni limpia su
    /// sala preparada/anuncio (consumirArmado
    /// limpia el estado global), y un armado que
    /// no emitió (sin casar) queda para reintentar
    /// dentro de su vigencia.
    static func lineasLocal(tienda: Tienda,
                            juego: JuegoBiblioteca)
        -> (lineas: [String], consumir: () -> Void) {
        if !LocalRed.idJugadorValido(
            tienda.superficie.local.idJugador) {
            tienda.superficie.local.idJugador =
                LocalRed.idJugadorNuevo()
        }
        let local = tienda.superficie.local
        let lineas = LocalRed.lineasEntornoArmado(
            local: local,
            trucos: tienda.superficie.trucos,
            juegoID: juego.id,
            localPlay: juego.catalogo.localPlay,
            consumirAlEmitir: false)
        let consumir = {
            guard !lineas.isEmpty else { return }
            let armado = (local.salaPreparada
                && LocalRed.anfitrionArmado(
                    titleID: juego.id))
                || (local.rol == "unirse"
                    && LocalRed.hayUnionArmada(
                        titleID: juego.id,
                        endpointTexto: local.endpointUnion))
            if armado {
                LocalRed.consumirArmado(titleID: juego.id)
            }
        }
        return (lineas, consumir)
    }

    static func preparar(juego: JuegoBiblioteca,
                         carpetaJuegos: URL?,
                         envTxt: String,
                         ajustesGlobales: AjustesApp? = nil,
                         lineasLocal: [String] = [],
                         consumirLocal: () -> Void = {})
        -> Resultado {
        // Una operación de partidas en segundo plano
        // (r102, 06-1): arrancar encima montaba la viva
        // mientras se copiaba o se intercambiaba al
        // restaurar. Antes la operación era síncrona en
        // el hilo principal y esto no podía pasar.
        if PartidasJuegoView.operacionEnCurso {
            return Resultado(
                correcto: false,
                mensaje: "Hay una operación con las partidas "
                    + "en marcha: espera a que termine y "
                    + "vuelve a tocar Jugar.")
        }
        // Un juego por proceso: preparar un segundo encima
        // del ya preparado corrompía el estado del host y
        // la ventana enseñaba un juego con el motor en otro.
        if let enMarcha = juegoEnMarchaID {
            return Resultado(
                correcto: false,
                mensaje: enMarcha == juego.id
                    ? "«\(juego.catalogo.nombre)» ya está preparado en este proceso."
                    : "Ya hay un juego preparado en este proceso: cierra Peanuts y ábrelo de nuevo para jugar a otro.")
        }
        let titleID = juego.catalogo.titleID
        RutasJuego.prepararCarpetasVisibles()
        guard let base = RutasJuego.base,
              let pack = RutasJuego.pack(titleID: titleID) else {
            return Resultado(correcto: false,
                             mensaje: "No se encontró la carpeta de la app "
                                 + "donde vive el juego construido.")
        }
        // Pack enlazado no arranca (r28): las piezas ya
        // salían nil (archivoEnPack) y el host rechazaba
        // por profile.bin ausente, un motivo que no decía
        // la causa; y montarAOC ya había creado enlaces
        // con filas del pack apuntado. Un pack ausente
        // (juego listo por su .nup) no es un enlace y
        // sigue su vía de siempre.
        guard RutasJuego.packSinEnlaces(pack) else {
            return Resultado(correcto: false,
                             mensaje: "El pack de «\(juego.catalogo.nombre)» "
                                 + "es un enlace simbólico (o lo es "
                                 + "packs/ o Peanuts/ en Archivos), así "
                                 + "que no se ha arrancado: el juego "
                                 + "construido tiene que ser una carpeta "
                                 + "de verdad en Archivos › Peanuts › "
                                 + "packs. Quita el enlace, deja la "
                                 + "carpeta real o construye de nuevo.")
        }
        guard let romfs = RutasJuego.romfs(juego: juego,
                                           carpetaJuegos: carpetaJuegos) else {
            return Resultado(correcto: false,
                             mensaje: "«\(juego.catalogo.nombre)» está marcado "
                                 + "como construido pero no se encuentra su "
                                 + "RomFS (la fila romfs de pack.tsv, romfs.txt, "
                                 + "el .nup construido o la carpeta volcada). "
                                 + "Constrúyelo de nuevo.")
        }
        // Actualización directa: si el RomFS se lee de los NSP/XCI
        // (nsp:<base>|<actualización>), los dos archivos tienen que
        // estar hoy; si falta uno se dice cuál en vez de arrancar
        // con el RomFS del base contra el código de la actualización.
        if romfs.hasPrefix("nsp:") {
            for (posicion, archivo) in romfs.dropFirst(4)
                .split(separator: "|").enumerated() {
                // r198 (01-3): una carpeta «juego.nsp» o un
                // archivo vacio existia y se arrancaba igual;
                // el host fallaba al montar sin decir cual.
                let valoresArchivo = try? URL(
                    fileURLWithPath: String(archivo))
                    .resourceValues(forKeys: [.isRegularFileKey,
                                              .fileSizeKey])
                if valoresArchivo?.isRegularFile != true
                    || (valoresArchivo?.fileSize ?? 0) == 0 {
                    return Resultado(correcto: false,
                        mensaje: "Falta el archivo "
                            + (posicion == 0 ? "del juego base"
                                             : "de la actualización")
                            + " (\(URL(fileURLWithPath: String(archivo)).lastPathComponent)) "
                            + "en tu carpeta de juegos. Vuelve a "
                            + "escanearla o construye el juego de nuevo.")
                }
            }
        }
        // DLC: enlaces en DM_AOC_DIR como el original, antes de
        // preparar el host. Lo que no se pudo montar se dice en el
        // log y el juego arranca sin ese DLC.
        let aoc = RutasJuego.montarAOC(juego: juego,
                                       carpetaJuegos: carpetaJuegos)
        // Claves: leer el RomFS/DLC directo de los NSP/XCI cifrados
        // exige prod.keys en el host (DM_NX_KEYS); antes iba nil
        // siempre y el directo no podía descifrar nada al jugar.
        let clavesURL = resolverClaves()
        if (romfs.hasPrefix("nsp:") || aoc.necesitaClaves),
           clavesURL == nil {
            return Resultado(correcto: false,
                mensaje: "Este juego se lee directamente de tus "
                    + "archivos NSP/XCI (actualización y DLC "
                    + "incluidos) y hacen falta tus claves "
                    + "(prod.keys) para jugar. Añádelas en Importar.")
        }
        // Sonda JIT antes de comprometer el proceso: sin JIT el loader
        // no puede sellar el código guest y moriría sin mensaje.
        let sonda = PuenteMotor.sonda()
        guard sonda.jitEjecutable else {
            return Resultado(correcto: false,
                             mensaje: "El JIT no está activo en LiveContainer, "
                                 + "así que el juego no puede arrancar. "
                                 + sonda.texto)
        }

        // r102 (01-10): la escena activa de la app (no la
        // primera, que con varias escenas puede ser otra) y
        // el mismo tope de bajo consumo que screen_refresh
        // en front_ios.m: con Low Power Mode un ProMotion
        // va a 60 Hz y las líneas de arranque decían 120.
        // Solo la escena del teléfono
        // (r256-07.3): connectedScenes no
        // tiene orden y una escena externa
        // (TV) en primer plano daba sus Hz
        // al arranque, mientras la etiqueta
        // del límite enseña los del iPhone
        // (hzPantallaTelefono, r131): el
        // límite corría capado a otra
        // pantalla que la enseñada.
        let escenasVentana = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter {
                $0.session.role == .windowApplication
            }
        let hzCrudo = (escenasVentana.first {
                $0.activationState == .foregroundActive
            } ?? escenasVentana.first)?
            .screen.maximumFramesPerSecond ?? 0
        let hz = ProcessInfo.processInfo.isLowPowerModeEnabled
            && hzCrudo > 60 ? 60 : hzCrudo

        // Cadena DM_* completa: primero los ajustes amables
        // traducidos (settingsEnv del original, ver
        // CatalogoInterruptores.lineasAjustes) y después el
        // envTxt del llamador (catálogo global+juego, entorno
        // extra, PN_AMIIBO), que gana si repite clave. Sin esto
        // el límite de fps, la escala, el modo consola y demás
        // ajustes de la página del juego nunca llegaban al motor.
        // Los globales vienen del llamador si los pasa; si no, del
        // estado guardado de la app (la Tienda lo escribe en cada
        // cambio, con 400 ms de pausa: un ajuste tocado en el
        // último instante puede no estar aún en el archivo, por
        // eso el parámetro es la vía exacta).
        let global = ajustesGlobales ?? ajustesGuardados() ?? AjustesApp()
        // Antes de las líneas del jugador (envTxt, que gana si
        // repite clave, como OwnEnv/LocalStart del original):
        // la base Mii si existe, el coop armado si lo hay y los
        // ajustes amables traducidos.
        var previas: [String] = []
        // Tarjeta SD del juego (ModRuntime.sdcardEnv del original:
        // DM_SDCARD=<carpeta del juego>/sdcard, las escrituras del
        // juego; los mods leen antes por DM_SDCARD_OVERLAY). Sin esta
        // línea el host caía a run/platform/sdcard relativo al cwd,
        // compartido por todos los juegos. Álbum igual que main.m de
        // nxnative (DM_ALBUM_DIR): sin él, la captura sin permiso de
        // Fotos no tenía dónde caer. Van antes del envTxt del jugador,
        // que gana si repite clave, como en el original.
        previas.append("DM_SDCARD="
            + base.appendingPathComponent("sdcard/\(titleID)").path)
        previas.append("DM_ALBUM_DIR="
            + base.appendingPathComponent("album").path)
        // La lista viva, no la del archivo: el estado
        // se guarda con 400 ms de pausa y sincronizar
        // desde disco revertía un Mii recién editado
        // cuya base ya se había volcado (06-7).
        if let mii = MiiCharInfo.lineaEntorno(
            miis: Tienda.compartida?.superficie.miis
                ?? superficieGuardada()?.miis) {
            previas.append(mii)
        }
        previas += lineasLocal
        previas += CatalogoInterruptores.lineasAjustes(
            juego: juego.ajustes, catalogo: juego.catalogo,
            global: global, hzPantalla: hz)
        // Overlays del pack (filas scene_res/variant/ui_shape):
        // el packer los dejaba en el pack y el launcher no
        // los consumía, así que la escena elegida, la UI a
        // otra forma y el código+RomFS de la variante nunca
        // corrían. Orden del original (GameActivity): la
        // variante primero (su código necesita su RomFS),
        // después los mods, la escena y por último la UI;
        // una línea DM_ROMFS_OVERLAY manual del jugador gana
        // entera y no se compone nada encima.
        var notasPack: [String] = []
        var lineaOverlayPack: String?
        func ultimoValor(_ clave: String,
                         en textos: [String],
                         recortarValor: Bool = true)
            -> String? {
            var encontrado: String?
            for texto in textos {
                // Solo \n: el env ya viene unido por \n y
                // un U+2028 dentro de un valor manual no
                // es otra línea DM_PATCH_VARIANT (r54).
                for linea in texto.split(
                    separator: "\n",
                    omittingEmptySubsequences: false) {
                    // r199 (01-9): recortarJava quitaba
                    // tambien VT/FF/controles y los espacios
                    // del valor, que ArranqueHost no quita
                    // (solo espacio/tab/CR al principio y al
                    // final de la linea): una linea con VT
                    // delante contaba aqui como manual y el
                    // host la saltaba por clave no valida, y
                    // «DM_COOP= auto» contaba como auto
                    // cuando el motor lee « auto». El recorte
                    // es el del host; quien lee con recorte
                    // propio (fps/aspecto) recorta al parsear.
                    let limpia = String(linea)
                        .trimmingCharacters(
                            in: CharacterSet(
                                charactersIn: " \t\r"))
                    if limpia.hasPrefix(clave + "=") {
                        let crudo = String(limpia.dropFirst(
                            clave.count + 1))
                        encontrado = recortarValor
                            ? crudo.trimmingCharacters(
                                in: CharacterSet(
                                    charactersIn: "\t\r"))
                            : crudo
                    }
                }
            }
            return encontrado
        }
        var descartarVariante = false
        do {
            // Los archivos o enlaces pueden haber cambiado en Archivos
            // sin cambiar el tamaño ni la fecha de pack.tsv.
            let overlays = RutasJuego.overlaysPack(
                titleID: titleID, usarCache: false)
            // Variante efectiva: la manual (catálogo, env.txt,
            // entorno extra o env del juego, en envTxt) manda;
            // sin ella dispara el límite/aspecto elegido.
            var varianteOverlay: String?
            // r200 (01-4): el loader lee la variante con
            // env_view (loader.c), que recorta espacio/tab/
            // CR/LF de ambos extremos: «DM_PATCH_VARIANT= 60»
            // cargaba la variante en el motor pero aqui no
            // casaba con la fila, se descartaba la clave y
            // salia la nota de variante inexistente. El
            // recorte es solo para casarla; el resto de
            // claves crudas (DM_COOP...) no se toca.
            let manualVariante = ultimoValor(
                "DM_PATCH_VARIANT", en: [envTxt])?
                .trimmingCharacters(in: CharacterSet(
                    charactersIn: " \t\r\n"))
            // El fps/aspecto manual del jugador va tras
            // las líneas amables y gana: la variante que
            // dispara sigue a ese valor efectivo, no a la
            // elección de la página. Sin esto, un
            // DM_FPS_LIMIT=30 manual viejo en Animal
            // Crossing arrancaba su variante 60 (defecto
            // de r23) paceada a 30, y un manual a 60 con
            // elección 30 no la disparaba nunca.
            // Una línea manual vacía quita la clave al
            // arrancar (ArranqueHost: KEY= deshace la línea
            // amable) y una inválida la pisa con un valor
            // que el lector no pacea: en ambos casos la
            // variante/UI no debe seguir al valor amable
            // como si la línea no existiera.
            let lineaManualLimite = ultimoValor(
                "DM_FPS_LIMIT", en: [envTxt])
            // r199 (01-8): fps_env_int es entero exacto
            // (r113): «60fps» no pacea a 60, deja el limite
            // en 0 con RED. Leer el prefijo como atoi
            // disparaba la variante de fps sin limite que
            // la pacee. Solo signo y digitos, con el
            // recorte que fps_env_int hace.
            let manualLimite = lineaManualLimite.flatMap {
                texto -> Int? in
                var resto = Substring(texto.trimmingCharacters(
                    in: CharacterSet(
                        charactersIn: " \t\r\n")))
                var signo = 1
                if resto.hasPrefix("-") {
                    signo = -1
                    resto = resto.dropFirst()
                } else if resto.hasPrefix("+") {
                    resto = resto.dropFirst()
                }
                // Solo dígitos ASCII: con isNumber, «60²» daba
                // el prefijo entero, Int() fallaba y el límite
                // manual se leía como ausente, mientras el
                // motor (atoi) lee 60 (r50).
                let digitos = resto.prefix {
                    $0.isASCII && $0.isNumber
                }
                guard !digitos.isEmpty,
                      digitos.count == resto.count
                else { return nil }
                // r193 (01-4): un límite de dígitos enormes daba
                // Int nil y la variante seguía como sin límite
                // manual; satura, como partesVersion (r192).
                // r196 (01-5): «000...060» con mas digitos que
                // Int daba nil -> Int.max y la variante de fps
                // no seguia al 60 que atoi lee; ceros fuera
                // antes de convertir, saturando lo enorme.
                let sinCeros = digitos.drop(while: { $0 == "0" })
                let valor = sinCeros.isEmpty ? 0
                    : sinCeros.count > 9 ? Int.max
                    : Int(sinCeros) ?? Int.max
                return signo < 0 ? -valor : valor
            }
            let lineaManualAspecto = ultimoValor(
                "DM_VK_PICTURE_ASPECT", en: [envTxt])
            let manualAspecto = lineaManualAspecto.flatMap {
                texto -> String? in
                let recortado = texto.trimmingCharacters(
                    in: CharacterSet(
                        charactersIn: " \t\r\n"))
                // r202 (01-4): el lector del motor
                // (asp_shape) acepta lados de hasta 100000
                // («2560:1080»); la regex de 1-3 digitos lo
                // leia ausente y la variante/UI no seguian
                // al aspecto que el motor si aplica.
                guard recortado.range(
                    of: "^[1-9][0-9]{0,5}:[1-9][0-9]{0,5}\\z",
                    options: .regularExpression) != nil
                else { return nil }
                let lados = recortado.split(separator: ":")
                    .compactMap { Int($0) }
                // r203 (01-1): asp_shape tambien rechaza la
                // razon fuera de (0.4, 4) («100:1», «1:100»);
                // aqui se aceptaba y la variante/UI seguian
                // a un aspecto que el motor no aplica.
                guard lados.count == 2,
                      lados.allSatisfy({ $0 <= 100000 })
                else { return nil }
                let razon = Double(lados[0]) / Double(lados[1])
                return razon > 0.4 && razon < 4.0
                    ? recortado : nil
            }
            let aspectoEfectivo = lineaManualAspecto != nil
                ? manualAspecto
                : juego.catalogo.relacionAspectoValida(
                    juego.ajustes.relacionAspecto)
            if let manualVariante {
                if !manualVariante.isEmpty,
                   let fila = overlays.variantes.first(
                       where: {
                           minusculasASCII($0.nombre)
                               == minusculasASCII(manualVariante)
                       }) {
                    if fila.lista {
                        varianteOverlay = fila.overlay
                        // La de fps va a un fotograma por tick
                        // de pantalla, como el original; una
                        // línea suya del jugador va después y
                        // gana.
                        // r196 (01-6): todo nombre numerico contaba
                        // de fps: la variante manual de aspecto
                        // «43» (4:3) sin catalogo recibia el
                        // intervalo de pantalla de la de fps.
                        let esDeFps = juego.catalogo.variantes
                            .contains(where: {
                                $0.nombre == fila.nombre
                                    && $0.etiqueta.hasSuffix("fps")
                            }) || (juego.catalogo.variantes.isEmpty
                                && [15, 20, 30, 40, 45, 60, 90, 120]
                                    .contains(Int(fila.nombre) ?? -1))
                        // r198 (01-6): una linea manual vacia
                        // deshace la clave al arrancar
                        // (ArranqueHost), pero contaba como
                        // linea presente y la variante de fps
                        // se quedaba sin intervalo de pantalla.
                        if esDeFps,
                           (ultimoValor("DM_PRESENT_INTERVAL",
                                        en: [envTxt]) ?? "").isEmpty {
                            previas.append(
                                "DM_PRESENT_INTERVAL=display")
                        }
                    } else {
                        // El loader también lee DM_PATCH_VARIANT. Sin
                        // borrarlo aún cargaría el módulo incompleto.
                        descartarVariante = true
                        notasPack.append(
                            "La variante «\(manualVariante)» del "
                            + "pack está incompleta (falta código "
                            + "o RomFS): arranca el "
                            + "código normal, construye de nuevo.")
                    }
                } else if !manualVariante.isEmpty {
                    // Manual que el pack no declara: el
                    // loader lo descartaba con el log en
                    // rojo y aquí no se decía nada (r29).
                    descartarVariante = true
                    notasPack.append(
                        "Tu DM_PATCH_VARIANT=\(manualVariante) "
                        + "no es una variante de este pack: "
                        + "arranca el código normal.")
                }
            } else if let disparada = RutasJuego
                .varianteDisparada(
                    overlays: overlays,
                    // La variante sigue al límite que corre
                    // en esta pantalla (fpsModeAtStart
                    // capado del original): un 120 guardado
                    // en 60 Hz dispara la de 60, no la de
                    // 120 (r63).
                    limiteFps: JuegoCatalogo.capadoPantalla(
                        lineaManualLimite != nil
                            ? manualLimite
                            : juego.catalogo
                                .limiteFpsEfectivo(
                                    eleccion: juego.ajustes
                                        .limiteFps,
                                    global: global
                                        .limiteFpsGlobal),
                        hz: hz),
                    relacionAspecto: aspectoEfectivo,
                    catalogo: juego.catalogo) {
                if disparada.lista {
                    previas.append(
                        "DM_PATCH_VARIANT=\(disparada.nombre)")
                    if disparada.esFps,
                       (ultimoValor("DM_PRESENT_INTERVAL",
                                    en: [envTxt]) ?? "").isEmpty {
                        previas.append(
                            "DM_PRESENT_INTERVAL=display")
                    }
                    varianteOverlay = disparada.overlay
                    notasPack.append(
                        "Variante «\(disparada.nombre)» del pack "
                        + "en marcha (código y RomFS de la "
                        + "variante), por "
                        + (disparada.esFps
                           ? "el límite de fps efectivo."
                           : "la relación de aspecto efectiva."))
                } else {
                    notasPack.append(
                        "La variante «\(disparada.nombre)» del "
                        + "pack está incompleta (falta código "
                        + "o RomFS): arranca el juego "
                        + "tal cual, construye de nuevo.")
                    if disparada.esFps,
                       lineaManualLimite == nil {
                        // Sin su código, el límite de la
                        // variante dejaría el juego a otra
                        // velocidad: el del juego, como el
                        // Game owned del original. Con un
                        // límite manual expreso manda él,
                        // que va después en el env.
                        previas.append("DM_FPS_LIMIT=0")
                    }
                }
            }
            // Escena 3D elegida en la página del juego.
            var escenaOverlay: String?
            if let eleccion = juego.ajustes.escenaResolucion {
                if let escena = overlays.escenas.first(
                    where: {
                        minusculasASCII($0.nombre)
                            == minusculasASCII(eleccion)
                    }) {
                    escenaOverlay = escena.carpeta
                    notasPack.append(
                        "Escena 3D «\(eleccion)» del pack en "
                        + "el overlay de RomFS.")
                } else {
                    notasPack.append(
                        "La escena 3D «\(eleccion)» no está en "
                        + "este pack (construye de nuevo): la "
                        + "paleta del juego.")
                }
            }
            // UI a otra forma: solo con una relación de
            // aspecto efectiva distinta de 16:9 (la manual
            // gana a la de los ajustes), como
            // Pack.uiOverlay del original.
            var uiOverlay: String?
            // «screen» se resuelve a la forma real antes
            // de juzgar la UI (Pack.uiOverlay mira el
            // DM_VK_PICTURE_ASPECT emitido): con la
            // palabra cruda nunca entraba (r63).
            let aspectoUI = aspectoEfectivo == "screen"
                ? JuegoCatalogo.formaPantalla()
                : aspectoEfectivo
            if let uiForma = overlays.uiForma,
               let aspecto = aspectoUI {
                // r192 (01-4): Double("inf") y lados negativos
                // («-16:9») cumplían la diferencia y activaban
                // el overlay UI; ambos lados finitos y > 0, y
                // exactamente dos campos («16:9:x» no vale).
                let camposAspecto = aspecto.split(
                    separator: ":", omittingEmptySubsequences: false)
                let lados = camposAspecto.compactMap { Double($0) }
                if camposAspecto.count == 2, lados.count == 2,
                   lados[0].isFinite, lados[1].isFinite,
                   lados[0] > 0, lados[1] > 0,
                   abs(lados[0] / lados[1] - 16.0 / 9.0) > 0.01 {
                    uiOverlay = uiForma
                    notasPack.append(
                        "UI del pack a la forma \(aspecto) en "
                        + "el overlay de RomFS.")
                }
            }
            // Cadena final: variante, mods escenificados (su
            // línea ya va en el entorno extra), escena, UI.
            // Manual del jugador (cualquier carpeta que no
            // sea de mods-stage, o vacía) gana entera.
            let overlayEnEnv = ultimoValor(
                "DM_ROMFS_OVERLAY", en: [envTxt])
            var dirsMods: [String] = []
            var manualOverlay = false
            if let overlayEnEnv {
                // r193 (01-6): bastaba que la marca cayera dentro
                // de un componente («copiaroot/mods-stage/…») o
                // fuera de otro juego/zona para contar una línea
                // manual como mods escenificados y añadirle los
                // overlays del pack encima. Solo la forma emitida
                // de este juego: …/root/mods-stage/<title ID>/
                // <mod>/romfs, como juzga emitir (PartidasMods).
                let dirs = overlayEnEnv.split(
                    separator: ":", omittingEmptySubsequences: false)
                    .map(String.init)
                if !dirs.isEmpty, dirs.allSatisfy({ dir in
                    guard let marca = dir.range(
                        of: "/root/mods-stage/\(titleID)/")
                        ?? (dir.hasPrefix(
                            "root/mods-stage/\(titleID)/")
                            ? dir.range(of: "root/mods-stage/"
                                        + "\(titleID)/")
                            : nil)
                    else { return false }
                    let resto = dir[marca.upperBound...]
                        .split(separator: "/",
                               omittingEmptySubsequences: false)
                    // r197 (01-8): «<mod>» podia ser «..» o «.»:
                    // …/mods-stage/<title ID>/../romfs resuelve
                    // a mods-stage/romfs, fuera de este juego, y
                    // contaba como mods escenificados con los
                    // overlays del pack encima.
                    return resto.count == 2 && !resto[0].isEmpty
                        && resto[0] != "." && resto[0] != ".."
                        && resto[1] == "romfs"
                }) {
                    dirsMods = dirs
                } else {
                    manualOverlay = true
                }
            }
            let delPack = [varianteOverlay, escenaOverlay,
                           uiOverlay].compactMap { $0 }
            if manualOverlay {
                if !delPack.isEmpty {
                    notasPack.append(
                        "Tu DM_ROMFS_OVERLAY manual manda: los "
                        + "overlays del pack (variante/escena/UI) "
                        + "no se añaden.")
                }
            } else if !delPack.isEmpty {
                var cadena: [String] = []
                for dir in [varianteOverlay].compactMap({ $0 })
                    + dirsMods
                    + [escenaOverlay, uiOverlay]
                        .compactMap({ $0 })
                where !cadena.contains(dir) {
                    cadena.append(dir)
                }
                lineaOverlayPack = "DM_ROMFS_OVERLAY="
                    + cadena.joined(separator: ":")
            }
        }
        // Usuario de este juego (el fijado por juego, si no el activo,
        // si no el primero) y partidas separadas por usuario:
        // DM_SAVE=saves/<titleID> vía directorio_guardado
        // (ArranqueHost protege DM_SAVE en env_txt: lo pone el
        // launcher) y DM_USER/DM_USERS al final del env, que el
        // puente sí admite por env_txt y así ganan a cualquier
        // interruptor guardado. La superficie sale de la Tienda viva
        // si está accesible; si no, del estado guardado.
        let superficie = Tienda.compartida?.superficie
            ?? superficieGuardada() ?? EstadoSuperficie()
        let usuario = superficie.usuarioActivo(paraJuego: juego.id)
        // DM_SAVE es la base; el motor separa por usuario con
        // DM_USERS (saves/<id>_user_<uid>). prepararSaves crea la
        // carpeta del usuario y migra por copia la partida antigua.
        guard RutasJuego.prepararSaves(
            titleID: titleID, usuarioID: usuario?.id,
            otrosUsuarios: superficie.usuarios.map(\.id)) != nil
        else {
            return Resultado(
                correcto: false,
                mensaje: "No se pudo preparar la carpeta de "
                    + "partidas de este usuario en "
                    + "Documents/Peanuts/saves (¿un archivo o "
                    + "enlace con ese nombre, sin espacio, o la "
                    + "partida antigua no se pudo copiar entera?). "
                    + "No se ha arrancado: jugar así sería jugar "
                    + "sin poder guardar o pisar la partida "
                    + "anterior. Libera espacio, revisa esa "
                    + "carpeta en Archivos y vuelve a jugar.")
        }
        let savesURL = RutasJuego.saves(titleID: titleID) ?? base
        let lineasUsuario = lineasEntornoUsuario(superficie: superficie,
                                                 activo: usuario)
        // La cadena compuesta va tras el envTxt (pisa la
        // línea de solo-mods del entorno extra con la misma
        // cadena más los overlays del pack en su orden) y
        // antes de las líneas de usuario.
        let partesEnv = [previas.joined(separator: "\n"), envTxt,
                         descartarVariante ? "DM_PATCH_VARIANT=" : "",
                         lineaOverlayPack ?? "",
                         lineasUsuario.joined(separator: "\n")]
            .filter { !$0.isEmpty }
        let envFinal = partesEnv.joined(separator: "\n")
        // juegoEnMarchaID se fija solo si el host acepta:
        // antes un fallo dejaba un juego «en marcha» falso
        // y bloqueaba cualquier otro intento.
        // Piezas del pack solo si existen de verdad: sin profile.bin
        // se pasa nil y decide ArranqueHost (hoy lo exige y rechaza
        // con su motivo en español); seed.bin va como semilla del
        // perfil y shader_map.tsv solo si está, para no apuntar
        // DM_NVN_SHMAP a un archivo fantasma.
        let perfilTexto = RutasJuego.archivoEnPack(
            titleID: titleID, nombre: "profile.bin")
            .map { $0.path as NSString }
        let semillaTexto = RutasJuego.archivoEnPack(
            titleID: titleID, nombre: "seed.bin")
            .map { $0.path as NSString }
        let mapaTexto = RutasJuego.archivoEnPack(
            titleID: titleID, nombre: "shader_map.tsv")
            .map { $0.path as NSString }
        let programasTexto = RutasJuego.archivoEnPack(
            titleID: titleID, nombre: "programs.bin")
            .map { $0.path as NSString }

        // Las NSString viven durante la llamada; ArranqueHost copia todo.
        var textos: [NSString] = [
            titleID as NSString,
            pack.path as NSString,
            romfs as NSString,
            savesURL.path as NSString,
            base.appendingPathComponent("temp/\(titleID)").path as NSString,
            base.appendingPathComponent("root").path as NSString,
            // Sin montaje (pack ausente o carpeta de montaje
            // enlazada) el motor recibe una carpeta vacía
            // propia, nunca la ruta enlazada de `aoc/`.
            (aoc.directorio
                ?? base.appendingPathComponent(
                    "aoc-vacio/\(titleID)")).path as NSString,
            pack.appendingPathComponent("msl").path as NSString,
            base.appendingPathComponent("home").path as NSString,
            NSTemporaryDirectory() as NSString,
            base.appendingPathComponent("logs/\(titleID)-log.txt").path as NSString,
            base.path as NSString,
            envFinal as NSString,
        ]
        if let perfilTexto { textos.append(perfilTexto) }
        if let semillaTexto { textos.append(semillaTexto) }
        if let programasTexto { textos.append(programasTexto) }
        if let mapaTexto { textos.append(mapaTexto) }
        let clavesTexto = (romfs.hasPrefix("nsp:") || aoc.necesitaClaves)
            ? clavesURL.map { $0.path as NSString } : nil
        if let clavesTexto { textos.append(clavesTexto) }
        var params = pn_arranque_params_t()
        params.title_id = textos[0].utf8String
        params.directorio_pack = textos[1].utf8String
        params.romfs = textos[2].utf8String
        params.ruta_perfil = perfilTexto?.utf8String
        params.ruta_semilla = semillaTexto?.utf8String
        params.ruta_programas = programasTexto?.utf8String
        params.directorio_guardado = textos[3].utf8String
        params.directorio_temporal = textos[4].utf8String
        params.directorio_raiz = textos[5].utf8String
        params.directorio_aoc = textos[6].utf8String
        params.ruta_claves = clavesTexto?.utf8String
        params.directorio_msl = textos[7].utf8String
        params.ruta_mapa_shaders = mapaTexto?.utf8String
        // Fuente compartida (GameFonts del original): standard.ttf del
        // bundle copiada a fonts/ si falta o difiere, y DM_FONT_DIR a
        // esa carpeta. Antes nil y DM_FONT_DIR protegido en env_txt:
        // hle_sdk16 no encontraba ninguna fuente en iOS (sus rutas de
        // sistema son /system/fonts de Android) y el tipo 0 quedaba
        // vacío, que es el crash que su comentario documenta. Las
        // fuentes que el jugador ponga en fonts/ (cjk_*.ttf) se
        // respetan: solo standard.ttf se repone.
        let carpetaFuentes = base.appendingPathComponent("fonts")
        // fonts/ enlazada: reponer standard.ttf escribía
        // en la carpeta apuntada y el motor leía las
        // fuentes de allí (r28, misma clase que packs/).
        guard !PartidasJuegoView.esEnlace(carpetaFuentes) else {
            return Resultado(
                correcto: false,
                mensaje: "La carpeta fonts/ de los datos de la "
                    + "app es un enlace simbólico, así que no "
                    + "se ha arrancado: sin la fuente "
                    + "standard.ttf en una carpeta de verdad el "
                    + "juego se cierra al abrir un menú. Quita "
                    + "el enlace y vuelve a jugar.")
        }
        try? FileManager.default.createDirectory(
            at: carpetaFuentes, withIntermediateDirectories: true)
        let destinoFuente = carpetaFuentes
            .appendingPathComponent("standard.ttf")
        if let origen = Bundle.main.url(forResource: "standard",
                                        withExtension: "ttf"),
           let datos = try? Data(contentsOf: origen) {
            // Comparar con tope: una standard.ttf enorme
            // puesta a mano en fonts/ se cargaba entera en
            // cada arranque para ver que difería.
            if PartidasJuegoView.esEnlace(destinoFuente)
                || destinoFuente.datosSiNoPasaDe(datos.count) != datos {
                // Sin try? silencioso: si la copia fallaba
                // (sin espacio, fonts/ enlace a carpeta sin
                // permiso) se arrancaba igual y el motor
                // caía por el tipo 0 vacío que el comentario
                // de arriba documenta, sin motivo visible.
                do {
                    try datos.write(to: destinoFuente,
                                    options: .atomic)
                } catch {
                    return Resultado(
                        correcto: false,
                        mensaje: "No se pudo dejar la fuente "
                            + "standard.ttf en fonts/: libera "
                            + "espacio y vuelve a jugar. Sin esa "
                            + "fuente el juego se cierra al abrir "
                            + "un menú.")
                }
            }
        } else if PartidasJuegoView.esEnlace(destinoFuente)
            || (try? destinoFuente.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]))
                .map({ $0.isRegularFile != true
                    || ($0.fileSize ?? 0) == 0 }) ?? true {
            // r197 (01-9): una carpeta «standard.ttf» (su
            // fileSize no es 0) o un enlace pasaba por fuente
            // puesta a mano y se arrancaba sin fuente real.
            // Ni en el bundle ni puesta a mano: arrancar es
            // el mismo cierre sin motivo.
            return Resultado(
                correcto: false,
                mensaje: "Falta la fuente standard.ttf (ni en "
                    + "la app ni en fonts/): sin ella el juego "
                    + "se cierra al abrir un menú, así que no "
                    + "se ha arrancado.")
        }
        let fuentesTexto = carpetaFuentes.path as NSString
        textos.append(fuentesTexto)
        params.directorio_fuentes = fuentesTexto.utf8String
        // Fuentes del firmware del jugador (r102): el
        // constructor las extrae a trabajo/<title>/fuentes
        // (PackerBackend) y nadie las fijaba al arrancar:
        // el juego degradaba a la standard.ttf del bundle
        // y el «sysfont:» del companion leía ausente, a
        // diferencia del original. Solo si existen de
        // verdad y sin enlaces de por medio (misma guarda
        // que fonts/); si esta construcción no trajo
        // firmware, nil y se sigue como antes.
        let carpetaFirmware = base.appendingPathComponent(
            "trabajo/\(titleID)/fuentes", isDirectory: true)
        func fuenteFirmware(_ nombre: String) -> NSString? {
            let url = carpetaFirmware
                .appendingPathComponent(nombre)
            // r197 (01-10): solo se miraban fuentes/ y el
            // archivo; con trabajo/ o trabajo/<title ID> como
            // enlace, fuentes/ real a traves de el servia las
            // fuentes de otra carpeta como las del firmware
            // extraido (misma guarda que packs/).
            guard !PartidasJuegoView.esEnlace(base),
                  !PartidasJuegoView.esEnlace(
                      base.appendingPathComponent("trabajo")),
                  !PartidasJuegoView.esEnlace(
                      carpetaFirmware.deletingLastPathComponent()),
                  !PartidasJuegoView.esEnlace(carpetaFirmware),
                  !PartidasJuegoView.esEnlace(url),
                  let valores = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]),
                  valores.isRegularFile == true,
                  (valores.fileSize ?? 0) > 0
            else { return nil }
            return url.path as NSString
        }
        if let standard = fuenteFirmware("standard.ttf") {
            textos.append(standard)
            params.ruta_fuente_firmware = standard.utf8String
        }
        if let ext = fuenteFirmware("nintendo_ext.ttf") {
            textos.append(ext)
            params.ruta_fuente_firmware_ext = ext.utf8String
        }
        params.directorio_casa = textos[8].utf8String
        params.directorio_tmp = textos[9].utf8String
        params.ruta_registro = textos[10].utf8String
        params.directorio_trabajo = textos[11].utf8String
        params.env_txt = textos[12].utf8String
        params.hz_pantalla = Int32(hz)

        try? FileManager.default.createDirectory(
            at: base.appendingPathComponent("logs", isDirectory: true),
            withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: base.appendingPathComponent("home", isDirectory: true),
            withIntermediateDirectories: true)

        // Estado a disco ya, sin esperar la pausa de 400 ms: el
        // proceso queda comprometido con el juego y puede no volver
        // a la biblioteca en este proceso.
        Tienda.compartida?.guardarEstadoAhora()
        // r135 (06-2): sin poner a cero los 512; primer byte
        // a cero e inicializados hasta el NUL del puente.
        var codigo = PN_ARRANQUE_OK
        let error = [CChar](unsafeUninitializedCapacity: 512) {
            puntero, inicializados in
            puntero[0] = 0
            codigo = withExtendedLifetime(textos) {
                pn_arranque_preparar(&params, puntero.baseAddress,
                                     puntero.count)
            }
            var n = 0
            while n < puntero.count && puntero[n] != 0 { n += 1 }
            inicializados = min(n + 1, puntero.count)
        }
        let mensaje = textoDeBufferC(error)
        if codigo == PN_ARRANQUE_OK {
            switch ultimoValor("DM_OVERLAY", en: [envTxt]) {
            case "0": overlayManual = false
            case "1": overlayManual = true
            default: overlayManual = nil
            }
            coopManual = ultimoValor("DM_COOP", en: [envTxt])
            amiiboEnArranque = ultimoValor(
                "PN_AMIIBO", en: [envTxt],
                recortarValor: false)
            companionEnArranque = ultimoValor(
                "PN_COMPANION", en: [envTxt],
                recortarValor: false)
            juegoEnMarchaID = juego.id
            // El armado Local se consume solo ahora: si
            // preparar fallaba antes (JIT, RomFS, fuente,
            // host), ya estaba consumido y el reintento
            // arrancaba sin sala ni unión.
            consumirLocal()
            // ultimoJugado = ahora y guardado inmediato, antes de
            // presentar la ventana: «seguir jugando» y el orden por
            // reciente quedan verdad aunque el juego cierre el proceso.
            Tienda.compartida?.registrarArranque(juegoID: juego.id)
            // Qué DLC quedaron montados y cuáles no, en el log del
            // juego (la línea DLC del original), en español.
            let lineaDLC = aoc.montados.isEmpty
                ? "DLC: ninguno montado"
                : "DLC montados: "
                    + aoc.montados.map(String.init).joined(separator: ", ")
            lineaDLC.withCString { pn_arranque_nota($0) }
            for saltado in aoc.saltados {
                saltado.withCString { pn_arranque_nota($0) }
            }
            for nota in notasPack {
                nota.withCString { pn_arranque_nota($0) }
            }
        }
        // Sin motivo del host, la alerta salía vacía y
        // no decía ni que no arrancó ni qué hacer.
        return Resultado(
            correcto: codigo == PN_ARRANQUE_OK,
            mensaje: mensaje.isEmpty && codigo != PN_ARRANQUE_OK
                ? "El juego no pudo arrancar y el motor no "
                  + "devolvió el motivo (código \(codigo)). "
                  + "No se ha consumido la sala ni la unión "
                  + "armada: vuelve a tocar Jugar; si se repite, "
                  + "comparte el registro desde Ayuda."
                : mensaje)
    }

    /// Acceso de seguridad de prod.keys, abierto durante todo el
    /// proceso (el host lee las claves al montar el RomFS/DLC
    /// directo, como el fd que Android mantiene).
    private static var accesoClaves: (marca: Data, url: URL)?

    /// prod.keys del jugador (bookmark de la configuración
    /// inicial) si existe hoy; nil si no hay o ya no está.
    private static func resolverClaves() -> URL? {
        guard let tienda = Tienda.compartida
        else { return nil }
        // r241 (01-10): sin bookmark guardado ya no hay claves
        // que resolver; el acceso cacheado de un bookmark
        // anterior quedaba abierto todo el proceso.
        guard let marca = tienda.configuracion.bookmarkClaves
        else {
            if let anterior = accesoClaves {
                anterior.url
                    .stopAccessingSecurityScopedResource()
                accesoClaves = nil
            }
            return nil
        }
        // La caché va ligada al bookmark vigente: elegir
        // otro prod.keys en Importar cambiaba el guardado
        // pero el arranque directo seguía con el acceso
        // viejo abierto hasta reiniciar la app, si el
        // archivo anterior aún existía (r55).
        // r196 (01-7): bastaba que la ruta existiera: el
        // prod.keys sustituido por una carpeta o un archivo
        // vacio pasaba como claves y el host fallaba al
        // montar; y al cambiar de bookmark el acceso viejo
        // quedaba abierto todo el proceso.
        func clavesValidas(_ url: URL) -> Bool {
            let valores = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey])
            return valores?.isRegularFile == true
                && (valores?.fileSize ?? 0) > 0
        }
        if let accesoClaves, accesoClaves.marca == marca,
           clavesValidas(accesoClaves.url) {
            return accesoClaves.url
        }
        var caducado = false
        guard let url = try? URL(resolvingBookmarkData: marca,
                                 options: [.withoutUI],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &caducado)
        else {
            // r241 (01-10): este fallo quedaba fuera del cierre
            // de r239 (01-9): bookmark cambiado e irresoluble,
            // el acceso anterior seguia abierto y cacheado.
            if let anterior = accesoClaves,
               anterior.marca != marca {
                anterior.url
                    .stopAccessingSecurityScopedResource()
                accesoClaves = nil
            }
            return nil
        }
        // El acceso se abre ANTES de mirar si existe: fuera
        // del contenedor, fileExists sin acceso dice que no
        // existe aunque el bookmark sea bueno (como en el
        // resolver del constructor), y jugar directo de
        // NSP/XCI pedía «añade tus claves en Importar» con
        // las claves ya añadidas. Queda abierto todo el
        // proceso, como la carpeta de juegos.
        let abierto = url.startAccessingSecurityScopedResource()
        // r239 (01-9): si el bookmark vigente ya no es el del
        // acceso cacheado y este intento falla (archivo no
        // valido o reapertura tras refrescar), el acceso
        // anterior quedaba abierto todo el proceso y la cache
        // desincronizada de la marca guardada. Al fallar con
        // bookmark distinto, cerrar y olvidar el anterior: el
        // reintento resuelve de cero. Con el mismo bookmark no
        // se toca (sigue siendo el acceso bueno).
        func cerrarAnteriorSiCambioBookmark() {
            if let anterior = accesoClaves,
               anterior.marca != marca {
                anterior.url
                    .stopAccessingSecurityScopedResource()
                accesoClaves = nil
            }
        }
        guard clavesValidas(url)
        else {
            if abierto { url.stopAccessingSecurityScopedResource() }
            cerrarAnteriorSiCambioBookmark()
            return nil
        }
        // Caducado: se refresca el bookmark guardado, como
        // el de la carpeta de juegos, en vez de resolver la
        // ruta vieja en cada arranque. El refresco abre y
        // cierra su propio acceso: se cierra el de arriba
        // antes y se reabre el que queda para el proceso.
        var marcaVigente = marca
        if caducado {
            if abierto { url.stopAccessingSecurityScopedResource() }
            if let nueva = tienda.bookmark(de: url) {
                tienda.configuracion.bookmarkClaves = nueva
                marcaVigente = nueva
            }
            // r194 (01-10): la reapertura tras refrescar no se
            // miraba: si fallaba se devolvia la URL sin acceso y
            // el motor leia las claves fuera de scope.
            guard url.startAccessingSecurityScopedResource() else {
                cerrarAnteriorSiCambioBookmark() // r239 (01-9)
                return nil
            }
        }
        // r205 (01-8): con la misma ruta pero otro bookmark se
        // abría un acceso nuevo y el anterior no se cerraba: el
        // conteo de scope crecía en cada cambio así. El acceso
        // nuevo ya está abierto; cerrar el anterior deja uno.
        if let anterior = accesoClaves {
            anterior.url.stopAccessingSecurityScopedResource()
        }
        accesoClaves = (marcaVigente, url)
        return url
    }

    /// DM_USERS/DM_USER como los lee hle_account.c:
    /// `<uid 32 hex>:<nombre %codificado, máx. 32 bytes>,…` y el uid
    /// del que empieza. El uid sale del id del usuario (UUID sin
    /// guiones); un usuario sin uid válido se salta en vez de
    /// inventarle uno que cambiaría en cada arranque.
    private static func lineasEntornoUsuario(superficie: EstadoSuperficie,
                                             activo: Usuario?) -> [String] {
        var entradas: [String] = []
        var uidActivo: String? = nil
        // r194 (01-5): dos usuarios con el mismo id (o solo
        // difiriendo en mayusculas: uidHex pasa a minusculas)
        // emitian el mismo UID dos veces en DM_USERS; primera
        // entrada gana, como en el manifiesto (r192/r193).
        var uidsVistos: Set<String> = []
        for usuario in superficie.usuarios {
            guard let uid = uidHex(usuario.id) else { continue }
            if usuario.id == activo?.id { uidActivo = uid }
            guard uidsVistos.insert(uid).inserted else { continue }
            entradas.append(uid + ":" + nombreCodificado(usuario.nombre))
        }
        guard !entradas.isEmpty else { return [] }
        // r202 (01-6): el motor lee como mucho 8 usuarios
        // (USERS_MAX, hle_account.c) y descarta el resto;
        // un estado restaurado con mas dejaba al activo
        // fuera, DM_USER no casaba y arrancaba el primero
        // con la partida preparada para el activo. El
        // activo entra siempre; el resto, en su orden.
        if entradas.count > 8 {
            if let uidActivo,
               let i = entradas.firstIndex(where: {
                   $0.hasPrefix(uidActivo + ":")
               }), i >= 8 {
                entradas.insert(entradas.remove(at: i), at: 0)
            }
            entradas = Array(entradas.prefix(8))
        }
        var lineas = ["DM_USERS=" + entradas.joined(separator: ",")]
        if let uidActivo { lineas.append("DM_USER=" + uidActivo) }
        return lineas
    }

    private static func uidHex(_ id: String) -> String? {
        let limpio = id.replacingOccurrences(of: "-", with: "").lowercased()
        guard limpio.count == 32,
              limpio.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              // r198 (01-7): el uid todo ceros es el invalido
              // de nn::account; emitirlo en DM_USERS/DM_USER
              // dejaba al motor con otro uid (el fijo) y la
              // partida separada de la que se preparo.
              limpio != String(repeating: "0", count: 32)
        else { return nil }
        return limpio
    }

    private static func nombreCodificado(_ nombre: String) -> String {
        // r200 (01-3): un control en el nombre guardado
        // (tabulador, salto, U+0001...) se percent-codificaba
        // y users_load (hle_account.c) marca bad_name todo
        // byte decodificado < 0x20 o 0x7f: la entrada entera
        // salia de DM_USERS y, si era el activo, arrancaba
        // el primer usuario con la partida de otro. Fuera
        // antes de codificar; sin nombre queda «Jugador».
        let limpio = String(nombre.unicodeScalars.filter {
            $0.value >= 0x20 && $0.value != 0x7f
        })
        var recortado = ""
        var bytes = 0
        for caracter in limpio {
            let n = String(caracter).utf8.count
            if bytes + n > 32 { break }
            recortado.append(caracter)
            bytes += n
        }
        if recortado.isEmpty { recortado = "Jugador" }
        var salida = ""
        for byte in recortado.utf8 {
            let esSeguro = (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || (byte >= 48 && byte <= 57)
                || byte == 46 || byte == 45 || byte == 95
            if esSeguro {
                salida.append(Character(UnicodeScalar(byte)))
            } else {
                salida += String(format: "%%%02X",
                                 UInt32(byte))  // r226 (01-2): %X lee UInt32, byte es UInt8
            }
        }
        return salida
    }

    /// Superficie (usuarios) del estado guardado, para cuando la
    /// Tienda viva no está accesible; mismo archivo que ajustes.
    private struct EstadoSoloSuperficie: Decodable {
        var superficie: EstadoSuperficie?
    }

    private static func superficieGuardada() -> EstadoSuperficie? {
        guard let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask).first,
              // Mismo tope que la Tienda (64 MiB): sin él un
              // estado enorme se cargaba entero al arrancar.
              let datos = base
                .appendingPathComponent("peanuts-estado.json")
                .datosSiNoPasaDe(64 << 20),
              !ValorJSON.anidamientoExcesivo(datos),
              let estado = try? JSONDecoder()
                .decode(EstadoSoloSuperficie.self,
                        from: datosSinBOM(datos))
        else { return nil }
        return estado.superficie
    }

    /// Ajustes globales del estado guardado (peanuts-estado.json
    /// en Application Support, el mismo archivo que escribe la
    /// Tienda): solo el campo ajustes, tolerante a lo demás.
    private struct EstadoSoloAjustes: Decodable {
        var ajustes: AjustesApp?
    }

    private static func ajustesGuardados() -> AjustesApp? {
        guard let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask).first,
              let datos = base
                .appendingPathComponent("peanuts-estado.json")
                .datosSiNoPasaDe(64 << 20),
              !ValorJSON.anidamientoExcesivo(datos),
              let estado = try? JSONDecoder()
                .decode(EstadoSoloAjustes.self,
                        from: datosSinBOM(datos))
        else { return nil }
        return estado.ajustes
    }

    static var estadoTexto: String {
        String(cString: pn_arranque_estado_texto())
    }

    static var enMarcha: Bool {
        pn_arranque_estado() == PN_ARRANQUE_EN_MARCHA
            || pn_arranque_estado() == PN_ARRANQUE_PREPARADO
    }
}

// MARK: - La ventana (DmRootVC de front_ios.m)

private struct ControladorJuego: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        guard let puntero = pn_arranque_vista_raiz() else {
            // No debería pasar: solo se presenta tras preparar bien.
            // Si pasa, se dice en español en vez de la pantalla negra
            // con el aviso en inglés del front sin juego montado.
            let vc = UIViewController()
            vc.view.backgroundColor = .black
            let etiqueta = UILabel()
            etiqueta.text = "El juego no está preparado. "
                + String(cString: pn_arranque_mensaje())
            etiqueta.textColor = .white
            // Dynamic Type (r275 01-4), como el aviso
            // de arranque del front: la fuente fija por
            // defecto no crecia con el tamano del sistema.
            etiqueta.font = UIFontMetrics(
                forTextStyle: .body).scaledFont(
                    for: .systemFont(ofSize: 17),
                    maximumPointSize: 34)
            etiqueta.adjustsFontForContentSizeCategory = true
            etiqueta.numberOfLines = 0
            etiqueta.textAlignment = .center
            etiqueta.translatesAutoresizingMaskIntoConstraints = false
            vc.view.addSubview(etiqueta)
            NSLayoutConstraint.activate([
                etiqueta.centerYAnchor.constraint(equalTo: vc.view.centerYAnchor),
                etiqueta.leadingAnchor.constraint(
                    equalTo: vc.view.leadingAnchor, constant: 40),
                etiqueta.trailingAnchor.constraint(
                    equalTo: vc.view.trailingAnchor, constant: -40),
            ])
            return vc
        }
        // front_ios_root devuelve el DmRootVC nuevo (+0 por ARC);
        // el representable lo retiene mientras se presenta.
        return Unmanaged<UIViewController>.fromOpaque(puntero)
            .takeUnretainedValue()
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}

/// Pantalla completa del juego: la ventana del front (DmRootVC)
/// con el overlay de Peanuts encima (píldora de rendimiento,
/// menú de sesión y menú rápido, EnJuego.swift), el ciclo de
/// vida de la escena y el estado térmico conectados al host.
/// La píldora no captura toques; los botones de borde y los
/// menús sí, como las muescas del original. La Tienda llega por
/// el entorno de la vista que presenta la pantalla completa.
struct VentanaJuegoView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dismiss) private var cerrar
    @Environment(\.scenePhase) private var faseEscena
    @State private var faseAnterior: ScenePhase = .active
    /// r263 (01-1): primera aparición de esta ventana.
    @State private var aparecida = false
    /// Pausa manual del menú de sesión (ver EnJuegoRealView).
    @State private var pausado = false

    var body: some View {
        ZStack {
            ControladorJuego()
            if let juegoID = ArranqueJuego.juegoEnMarchaID {
                EnJuegoRealView(juegoID: juegoID, pausado: $pausado)
            } else {
                // Sin juego en marcha no hay menú de sesión
                // que parar y la pantalla completa no se
                // cierra deslizando: la etiqueta de «no está
                // preparado» era un callejón sin salida y
                // solo quedaba matar la app (r87).
                VStack {
                    HStack {
                        Button("Cerrar") { cerrar() }
                            .font(.headline).foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(.black.opacity(0.55),
                                        in: Capsule())
                            .frame(minWidth: 44, minHeight: 44)
                        Spacer()
                    }
                    Spacer()
                }
                // La ventana ignora el área segura: a
                // 16 pt del borde el «Cerrar» caía bajo
                // la Dynamic Island en vertical y bajo
                // el recorte en horizontal (r92), como
                // los botones de borde de EnJuego.
                .padding(.top,
                         16 + AreaSeguraVentana.insets.top)
                .padding(.leading,
                         16 + AreaSeguraVentana.insets.leading)
                .padding(.trailing,
                         16 + AreaSeguraVentana.insets.trailing)
            }
        }
            .ignoresSafeArea()
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .onAppear {
                // r102 (01-4): si la ventana nace ya en fondo o
                // inactiva, onChange no dispara y el foco inicial
                // se perdía; se registra y front_ios_boot lo
                // repite al crear la capa (o se aplica ya si
                // existe).
                // r263 (01-1): nacer en activa tampoco disparaba
                // onChange, y si esta ventana es una reaparición
                // tras fondo/resign (identidad nueva, faseAnterior
                // a su defecto) el front seguía en fondo/inactivo
                // con la puerta gráfica cerrada hasta el próximo
                // ciclo. En la primera aparición se manda también
                // el 3 (antes de existir la capa queda registrado
                // y el arranque no lo repite, como el -1 inicial);
                // con pausa manual se reaplica entera, como en
                // onChange. Reaparecer sin desaparecer (una hoja
                // encima) no lo repite: onChange ya lo mandó.
                if faseEscena == .background {
                    pn_arranque_evento_foco(1)
                    faseAnterior = .background
                } else if faseEscena == .inactive {
                    pn_arranque_evento_foco(0)
                    faseAnterior = .inactive
                } else if faseEscena == .active, !aparecida {
                    pn_arranque_evento_foco(3)
                    if pausado { PuenteMotor.pausar() }
                    faseAnterior = .active
                }
                aparecida = true
            }
            // r107-17: el aviso de memoria vive en la raiz
            // (PeanutsIOSApp), no solo con la ventana de
            // juego montada: en biblioteca/construyendo
            // tambien suelta presion y lo anota, una vez.
            .onChange(of: faseEscena) { _, nueva in
                // Como el SceneDelegate de main.m: 0 resign, 1 fondo,
                // 2 primer plano, 3 activa. SwiftUI pasa
                // fondo -> inactive -> active; ese inactive es el 2.
                let veniaDeFondo = faseAnterior == .background
                switch nueva {
                case .background:
                    pn_arranque_evento_foco(1)
                case .inactive:
                    pn_arranque_evento_foco(veniaDeFondo ? 2 : 0)
                case .active:
                    pn_arranque_evento_foco(3)
                @unknown default:
                    break
                }
                // Con la pausa manual puesta, volver a primer
                // plano deshacía media pausa: el foco 2 reabre
                // la puerta gráfica (dm_gfx_suspend(0)) y el 3
                // devuelve el foco y la película al juego,
                // mientras la interfaz seguía diciendo
                // «Pausa» y el reloj de tiempo jugado parado.
                // Los hilos guest y el reloj seguían congelados
                // por sus motivos propios, pero el juego recibía
                // foco en plena pausa. Se reaplica la pausa
                // entera tras el evento de foco; r246 (01-1):
                // no todo es booleano (dm_gfx_suspend es un
                // contador), así que PuenteMotor guarda su
                // propio suspend y reaplicar no lo suma.
                // «Pausa al volver» (r72): nadie lo leía y
                // al volver de segundo plano el juego
                // seguía solo aunque viniera encendido
                // (su defecto). Se pausa como a mano,
                // reloj incluido, antes de reaplicar.
                if veniaDeFondo, nueva == .inactive,
                   !pausado,
                   tienda.biblioteca.first(
                       where: {
                           $0.id == ArranqueJuego
                               .juegoEnMarchaID
                       })?.ajustes.pausaAlVolver == true {
                    pausado = true
                    TiempoJugado.compartido.pausar()
                }
                if pausado, nueva == .active
                    || (nueva == .inactive && veniaDeFondo) {
                    PuenteMotor.pausar()
                }
                faseAnterior = nueva
            }
            // r216 (01-5): NotificationCenter entrega en el
            // hilo que publica y el contrato no garantiza
            // main para estos avisos del sistema; el
            // @State se toca en main, como el resto.
            .onReceive(NotificationCenter.default.publisher(
                for: ProcessInfo.thermalStateDidChangeNotification)
                .receive(on: RunLoop.main)) { _ in
                // El host ya lee dm_thermal_now() y aplica DM_THERMAL_CAP
                // si el perfil lo pide; aquí solo queda en el log, sin
                // inventar un recorte de fps que el original no hace.
                // r240 (01-2): textoTermico era un @State que
                // nadie pintaba; asignarlo invalidaba el body
                // entero (overlay incluido) en cada cambio
                // térmico solo para componer esta nota.
                let estado = ProcessInfo.processInfo.thermalState
                "estado térmico: \(Self.texto(estado))".withCString {
                    pn_arranque_nota($0)
                }
            }
            .onDisappear {
                aparecida = false // r263 (01-1)
                // r256 (01-2): startGame/el foco 3 dejan el
                // autobloqueo desactivado y nadie lo devolvía
                // al cerrar la ventana sin juego en marcha
                // (el «Cerrar» sin juego preparado): la
                // pantalla ya no se bloqueaba nunca en el
                // lanzador. La misma fórmula de la raíz; con
                // juego en marcha sigue desactivado.
                UIApplication.shared.isIdleTimerDisabled =
                    tienda.ajustes.pantallaEncendidaPreparando
                    && (tienda.escaneando
                        || tienda.hayConstruyendoBiblioteca)
                    || ArranqueJuego.juegoEnMarchaID != nil
            }
            .onReceive(NotificationCenter.default.publisher(
                for: Notification.Name.NSProcessInfoPowerStateDidChange)
                .receive(on: RunLoop.main)) { _ in
                // Low Power Mode baja la pantalla a 60 Hz: front_ios lo
                // relee (screen_refresh) y el display link se ajusta.
                let bajo = ProcessInfo.processInfo.isLowPowerModeEnabled
                "modo de bajo consumo: \(bajo ? "sí" : "no")".withCString {
                    pn_arranque_nota($0)
                }
            }
    }

    private static func texto(_ estado: ProcessInfo.ThermalState) -> String {
        switch estado {
        case .nominal: return "normal"
        case .fair: return "templado"
        case .serious: return "caliente"
        case .critical: return "crítico"
        @unknown default: return "desconocido"
        }
    }
}

// MARK: - Chequeo de dispositivo que front_ios espera de main.m

/// front_ios_device_check (main.m de nxnative): sin texturas BC el
/// juego no puede correr y se dice en pantalla en vez de abortar en
/// la primera textura. Definición fuerte que desplaza a la débil de
/// front_adaptador.m (NULL = compatible sin comprobar). El iPhone 17
/// Pro tiene BC; esto protege iPads/iPhones viejos.
private enum ChequeoDispositivo {
    // Lo llama el front (hilo principal, al crear DmRootVC) vía
    // @_cdecl, fuera de todo actor: estado global declarado tal
    // cual, sin fingir aislamiento que el callback C no tiene.
    nonisolated(unsafe) static var mensaje: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) static var comprobado = false
    static let cerrojo = NSLock()
}

@_cdecl("front_ios_device_check")
func frontIosDeviceCheck() -> UnsafePointer<CChar>? {
    // r104 (01-8): una sola comprobación bajo lock; el mensaje se
    // publica antes que la bandera.
    ChequeoDispositivo.cerrojo.lock()
    defer { ChequeoDispositivo.cerrojo.unlock() }
    if ChequeoDispositivo.comprobado {
        return ChequeoDispositivo.mensaje.map { UnsafePointer($0) }
    }
    let gpu = MTLCreateSystemDefaultDevice()
    if let gpu, gpu.supportsBCTextureCompression {
        ChequeoDispositivo.comprobado = true
        return nil
    }
    let nombre = gpu?.name ?? "sin dispositivo Metal"
    let texto = "La GPU de este dispositivo (\(nombre)) no puede leer "
        + "las texturas BC que usan los juegos. Hace falta un iPhone "
        + "15 Pro o más nuevo (A17 Pro o posterior) o un iPad con M1 "
        + "o posterior."
    ChequeoDispositivo.mensaje = strdup(texto)
    // r105 (01-6): strdup fallido no se cachea como
    // «compatible» (mensaje nil): se reintenta al volver.
    if ChequeoDispositivo.mensaje != nil {
        ChequeoDispositivo.comprobado = true
    }
    return ChequeoDispositivo.mensaje.map { UnsafePointer($0) }
}

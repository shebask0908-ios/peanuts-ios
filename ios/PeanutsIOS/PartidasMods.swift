import CryptoKit
import Darwin
import Foundation // r126 (06-3): URL/Data/FileManager below, not via SwiftUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// r172 (06-9): Data(utf8) copiaba el texto entero
/// (nombre guardado de megas, código de 256 KiB por
/// truco) solo para hashearlo; sobre el almacenamiento
/// contiguo, misma huella.
private func huellaSHA256Hex(_ texto: String) -> String {
    var texto = texto
    var contexto = SHA256()
    texto.withUTF8 { bytes in
        contexto.update(
            bufferPointer: UnsafeRawBufferPointer(bytes))
    }
    return ModKits.hexMinusculas(contexto.finalize())
}

/// r174 (06-4): trozosFisicos materializaba el array
/// de todas las líneas (manifiesto de hasta 200.000,
/// pack.tsv de 1 MiB, archivo de trucos) antes de
/// recorrerlas; corte a corte por bytes, con los
/// mismos cortes CRLF/CR/LF y vacías que el split
/// tras normalizar (incluida la vacía final).
private struct TrozosFisicosPerezosos:
    Sequence, IteratorProtocol {
    private var resto: Substring?
    init(_ texto: String) { resto = texto[...] }
    mutating func next() -> Substring? {
        guard let actual = resto else { return nil }
        let bytes = actual.utf8
        // r200 (06-1): bytes.endIndex se pedia por
        // byte de la linea al partir el texto.
        let finBytes = bytes.endIndex
        var i = bytes.startIndex
        while i < finBytes {
            let byte = bytes[i]
            if byte == 0x0D || byte == 0x0A {
                var j = bytes.index(after: i)
                if byte == 0x0D, j < finBytes,
                   bytes[j] == 0x0A {
                    j = bytes.index(after: j)
                }
                resto = actual[j...]
                return actual[..<i]
            }
            i = bytes.index(after: i)
        }
        resto = nil
        return actual
    }
}

/// Tiempo extra en segundo plano para una operación
/// larga de archivos (r103, 06-2): sin él, bloquear la
/// pantalla o salir de la app suspendía la operación a
/// mitad y, si iOS mataba el proceso suspendido, lo ya
/// copiado quedaba sin registrar y sin aviso. Solo se
/// usa en el hilo principal (empezar/terminar y el
/// vencimiento, que iOS llama también ahí); terminar
/// dos veces no hace nada.
final class TareaFondoOperacion {
    private var identificador: UIBackgroundTaskIdentifier = .invalid

    func empezar(nombre: String) {
        terminar()
        identificador = UIApplication.shared
            .beginBackgroundTask(withName: nombre) { [weak self] in
                self?.terminar()
            }
    }

    func terminar() {
        guard identificador != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identificador)
        identificador = .invalid
    }
}

/// Partidas por juego y por usuario, traducción de `app/Save*` del
/// original: copia de seguridad con fecha, restaurar, importar, copiar a
/// otro usuario y borrar. Todo es copia real de archivos: la viva es
/// saves/<title ID>_user_<uid> (hermana de DM_SAVE, como
/// dm_account_save_dir; la raíz saves/<title ID> antigua solo se
/// lee si aún no se migró) y, para el primer usuario, la de
/// dispositivo saves/<title ID>_device en la misma copia
/// (main/ + device/, como SaveStore del original); las
/// copias e importadas viven fuera de DM_SAVE, en
/// importadas/<title ID>/<usuario>/, para que el motor no las monte
/// como parte de la partida. Restaurar hace antes una copia
/// automática de la viva. Nada sale del dispositivo.
struct PartidasJuegoView: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-08.1
    let juegoID: String
    @State private var importando = false
    // El usuario para el que se abrió el selector: al
    // volver, el activo puede ser otro (segunda ventana,
    // usuario borrado) y la partida entraba en la lista
    // de quien no era, o de un usuario ya inexistente.
    @State private var usuarioImportarID: String?
    @State private var aviso: String?
    @State private var confirmarBorrar: CopiaPartida?
    @State private var confirmarRestaurar: CopiaPartida?
    @State private var operando = false
    /// Foco VoiceOver de la operación
    /// (r268-08.3): copiar/restaurar/importar/
    /// borrar apaga todos los botones y el
    /// progreso nacía arriba sin foco, y al
    /// terminar la fila borrada ya no está para
    /// devolverlo; va al progreso y vuelve a
    /// «Copia de seguridad de la partida», que
    /// queda siempre.
    @AccessibilityFocusState
    private var focoVozPartidas: String?
    /// Carpeta de partidas en la nube elegida
    /// (CloudSaves.m): ruta que el bookmark resuelve
    /// hoy, o nil sin elegir / sin resolver.
    @State private var eligiendoNube = false
    @State private var carpetaNube: String?
    // r195 (06-10): nombre seguro de la carpeta de la nube,
    // calculado al refrescar y no en cada render.
    @State private var nombreCarpetaNubeSeguro: String?
    @State private var nubePorReelegir = false
    /// Una operación de partidas en curso en toda la app
    /// (r102, 06-1): copiar/restaurar/importar/borrar ya
    /// no van en el hilo principal —hasta 100 partidas de
    /// 4 GiB lo congelaban sin progreso ni salida—, pero
    /// siguen siendo de una en una, como cuando el hilo
    /// principal las serializaba: dos a la vez se pisaban
    /// el barrido de huérfanos, la viva y device/. Solo
    /// se toca en el hilo principal (acciones y el
    /// MainActor.run que aplica el resultado);
    /// ArranqueJuego.preparar lo mira para no arrancar
    /// el juego encima de la operación.
    nonisolated(unsafe) static var operacionEnCurso = false
    /// De qué juego es la operación en curso (r104,
    /// 06-3): quitar ese juego de la biblioteca a
    /// mitad borraba sus registros y la operación
    /// registraba los suyos de nuevo al terminar.
    /// Solo se toca en el hilo principal, como la
    /// bandera de arriba.
    nonisolated(unsafe) static var
        juegoOperacionEnCursoID: String?

    /// Foto del estado que la operación necesita, tomada
    /// en el hilo principal: el trabajo de archivos va
    /// fuera con esta foto (Tienda es @MainActor y su
    /// estado no se toca desde otro hilo) y los cambios
    /// de registro se recogen aquí para aplicarlos en el
    /// principal al terminar, sin pisar lo que cambiara
    /// en pantalla mientras tanto.
    private struct TrabajoPartidas {
        var usuarios: [Usuario]
        var copias: [CopiaPartida]
        var nombreJuego: String?
        var nuevas: [CopiaPartida] = []
        var borrada: CopiaPartida?
        var restaurada: CopiaPartida?
        // r117 (06-9): una lista, no uno: localizar() se llama
        // por cada previa automática probada (hasta 64) y cada
        // marcador caducado pisaba el anterior, así que solo
        // el último refresco se guardaba y los demás volvían
        // a caducar hasta dejar de resolver.
        var marcadoresRefrescados: [CopiaPartida] = []
    }

    private var juego: JuegoBiblioteca? {
        // r193 (06-2): escaneo de la biblioteca (hasta
        // 10.000) en cada render de Partidas; el indice
        // cacheado da la primera coincidencia, como first.
        tienda.juego(id: juegoID)
    }
    private var usuario: Usuario? {
        tienda.superficie.usuarioActivo(paraJuego: juegoID)
    }
    private func indicesCopias(usuarioID: String?) -> [Int] { // r190 (06-4)
        // Índices, no copias (r94): filter+sorted
        // copiaba las hasta 10.000 CopiaPartida en
        // cada render. Orden por fecha descendente
        // y, a igual fecha, el orden guardado,
        // como el sorted estable de antes.
        let todas = tienda.superficie.copiasPartida
        var indices: [Int] = []
        // r176 (06-5): reserva para las 10.000 aunque
        // solo entren las de este juego/usuario, y
        // sorted copiaba el array por render; reserva
        // acotada y orden en el sitio, mismo orden.
        indices.reserveCapacity(min(todas.count, 1024))
        for (i, copia) in todas.enumerated()
        where copia.juegoID == juegoID
            && copia.usuarioID == usuarioID {
            indices.append(i)
        }
        // r194 (06-6): el comparador releia la fecha de
        // las dos copias en cada comparacion del sort
        // (hasta 10.000); fechas ligadas una vez, mismo
        // orden (fecha descendente, luego el guardado).
        // r195 (06-1): orden y su map eran dos arrays mas
        // por render (hasta 10.000); pares fecha/indice
        // ordenados en el sitio y volcados sobre indices.
        // r197 (06-1): con cero o una copia el map de
        // pares y su orden nacian igual por render.
        guard indices.count > 1 else { return indices }
        var pares = indices.map { (fecha: todas[$0].fecha, indice: $0) }
        pares.sort {
            $0.fecha != $1.fecha ? $0.fecha > $1.fecha
                : $0.indice < $1.indice
        }
        for i in indices.indices { indices[i] = pares[i].indice }
        return indices
    }

    var body: some View {
        // Una vez por render (r92): isEmpty y el
        // ForEach filtraban y ordenaban las hasta
        // 10.000 copias dos veces.
        // r190 (06-3/4): usuario/juego se buscaban en cada
        // acceso del body (y usuario otra vez dentro de
        // indicesCopias), y filaCopia recorria los
        // usuarios por fila y render para saber si hay
        // otro: una vez cada uno. Las copias listadas son
        // del usuario actual, asi que hayOtro vale igual.
        let usuarioActual = usuario
        let juegoActual = juego
        let copiasActuales = indicesCopias(
            usuarioID: usuarioActual?.id)
        // r201 (06-2): tienda.superficie.copiasPartida
        // se releia por fila del ForEach y render
        // para indexarla; la lista una vez (CoW),
        // mismas copias en el mismo orden.
        let copiasPartidaActuales =
            tienda.superficie.copiasPartida
        // r197 (06-2): hayOtro, los nombres seguros, el
        // indice del usuario y el del global eran tres
        // recorridos de usuarios mas un textoSeguro del
        // global ya calculado en la lista, por render;
        // una pasada, mismos textos y veredictos
        // (usuarioActivo: primera coincidencia de id o
        // el primero; sin usuarios, «Jugador 1»).
        var hayOtroUsuario = false
        var indiceUsuarioActual: Int?
        var indiceUsuarioGlobal: Int?
        let idUsuarioGlobal =
            tienda.superficie.usuarioActivoID
        // r191 (06-6): el nombre seguro de cada usuario se
        // calculaba por fila y render en el submenu de
        // copiar (hasta 10.000 copias x usuarios) y otra
        // vez en el Picker; una vez por render, mismos
        // textos y orden.
        var nombresUsuariosSeguros: [String] = []
        // r201 (06-1): tienda.superficie.usuarios se
        // releia en la reserva, el recorrido y el
        // Picker (indices y fila) por render; la
        // lista una vez (CoW), mismos usuarios.
        let usuariosActuales = tienda.superficie.usuarios
        nombresUsuariosSeguros.reserveCapacity(
            usuariosActuales.count)
        // r200 (06-2): usuario.id y usuarioActual?.id
        // se releian en los tres juicios por usuario
        // y render; id actual una vez e id por fila.
        let idUsuarioActual = usuarioActual?.id
        for (indice, usuario) in usuariosActuales
            .enumerated() { // r201 (06-1)
            nombresUsuariosSeguros.append(
                textoSeguroAcotado(usuario.nombre,
                                   maximo: 128))
            let idUsuario = usuario.id
            if idUsuario != idUsuarioActual {
                hayOtroUsuario = true
            }
            if indiceUsuarioActual == nil,
               idUsuario == idUsuarioActual {
                indiceUsuarioActual = indice
            }
            if indiceUsuarioGlobal == nil,
               idUsuario == idUsuarioGlobal {
                indiceUsuarioGlobal = indice
            }
        }
        let nombreGlobalSeguro =
            (indiceUsuarioGlobal
             ?? (nombresUsuariosSeguros.isEmpty
                 ? nil : 0))
            .map { nombresUsuariosSeguros[$0] }
            ?? "Jugador 1"
        // r194 (06-2): el nombre seguro del usuario y el
        // title ID se recalculaban en el texto de vacio,
        // la carpeta y el dialogo de restaurar por render.
        // r196 (06-2): el nombre seguro del usuario se
        // recalculaba aunque ya estaba en
        // nombresUsuariosSeguros (usuarioActivo da la
        // primera coincidencia de id o el primero).
        let nombreUsuarioSeguro = indiceUsuarioActual
            .map { nombresUsuariosSeguros[$0] }
            ?? "este usuario" // r197 (06-2)
        let titleIDSeguro = juegoActual?.catalogo.titleID
            ?? "…"
        return Form {
            if operando {
                // Fuera del hilo principal la pantalla ya
                // no se congela, pero sin esto parecía que
                // no pasaba nada (como companion, r88).
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Trabajando con las partidas… "
                             + "espera a que termine.")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "Trabajando con las partidas")
                    .accessibilityFocused(
                        $focoVozPartidas,
                        equals: "operando-partidas") // r268-08.3
                }
            }
            Section("Usuario de este juego") {
                Picker("Usuario", selection: Binding(
                    get: { tienda.superficie.usuarioPorJuego[juegoID] ?? "" },
                    set: { tienda.superficie.usuarioPorJuego[juegoID] =
                        $0.isEmpty ? nil : $0 })) {
                    Text("El global (\(nombreGlobalSeguro))") // r121 (06-1), r191 (06-6)
                        .tag("")
                    // Identidad por posición: con id
                    // repetido en datos viejos SwiftUI
                    // reutilizaba la fila de otro usuario.
                    // r179 (06-4): Array(enumerated()) copiaba
                    // los usuarios por render; indices.
                    ForEach(usuariosActuales.indices,
                            id: \.self) { indiceUsuario in
                        let u = usuariosActuales[indiceUsuario]
                        Text(nombresUsuariosSeguros[indiceUsuario])
                            .tag(u.id) // r121 (06-1), r191 (06-6)
                    }
                }
                .disabled(operando)
                .accessibilityLabel(
                    operando
                    ? "Usuario: espera a que "
                        + "termine el trabajo "
                        + "con las partidas"
                    : "Usuario") // r265-08.5
                NavigationLink("Usuarios y Miis") { UsuariosView() }
                    .disabled(operando)
                    .accessibilityLabel(
                        operando
                        ? "Usuarios y Miis: espera "
                            + "a que termine el "
                            + "trabajo con las "
                            + "partidas"
                        : "Usuarios y Miis") // r265-08.5
                Text("Partidas separadas por usuario, como en el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-08.1
            }
            Section("Copias de seguridad") {
                if copiasActuales.isEmpty {
                    Text("Sin copias todavía para \(nombreUsuarioSeguro). "
                         + "Crea una de la partida viva o importa la tuya.")
                        .foregroundStyle(tema.texto2) // r265-08.1
                }
                // Identidad por posición: con id repetido en
                // datos viejos SwiftUI reutilizaba la fila
                // de otra copia (restaurar/borrar por gesto).
                // Por índices (r93): Array(enumerated())
                // copiaba las hasta 10.000 copias otra
                // vez en cada render, ya filtradas y
                // ordenadas una vez.
                ForEach(copiasActuales,
                        id: \.self) { i in
                    filaCopia(
                        copiasPartidaActuales[i], // r201 (06-2)
                        hayOtroUsuario: hayOtroUsuario,
                        nombresUsuariosSeguros:
                            nombresUsuariosSeguros)
                }
            }
            Section {
                Button("Copia de seguridad de la partida") {
                    crearCopiaSeguridad()
                }
                .disabled(operando)
                .accessibilityLabel(
                    operando
                    ? "Copia de seguridad de la "
                        + "partida: espera a que "
                        + "termine el trabajo "
                        + "con las partidas"
                    : "Copia de seguridad de la partida") // r265-08.5
                .accessibilityFocused(
                    $focoVozPartidas,
                    equals: "copia-partida") // r268-08.3
                Button("Importar partida (archivo, zip o carpeta)") {
                    usuarioImportarID = usuarioActual?.id
                    importando = true
                }
                .disabled(operando)
                .accessibilityLabel(
                    operando
                    ? "Importar partida: espera "
                        + "a que termine el "
                        + "trabajo con las "
                        + "partidas"
                    : "Importar partida (archivo, "
                        + "zip o carpeta)") // r265-08.5
                .accessibilityFocused(
                    $focoVozPartidas,
                    equals: "importar-partida") // r268-08.3
                Text("La copia se hace de verdad, archivo a archivo, a "
                     + "importadas/ fuera de la carpeta viva. También valen "
                     + "partidas de emuladores: se copian tal cual y se "
                     + "registran con su fecha; si su formato no es el de "
                     + "la consola, el juego puede no reconocerlas al "
                     + "restaurar, y eso no se disimula.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-08.1
            }
            Section("Carpeta de partidas") {
                LabeledContent("Dónde viven",
                               value: "Archivos › Peanuts › saves")
                Text("La partida viva de este juego es saves/"
                     + "\(titleIDSeguro)_user_<uid> "
                     + "(hermana de DM_SAVE, una por usuario), visible en Archivos "
                     + "como en el original. "
                     + "Las copias e importadas van a importadas/"
                     + "\(titleIDSeguro), fuera de "
                     + "DM_SAVE, para que el motor no las monte como "
                     + "parte de la partida. Elegir otra carpeta externa "
                     + "para la partida viva con selector aún no está: "
                     + "la ruta del motor es esta.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-08.1
            }
            Section("Partidas en la nube") {
                LabeledContent(
                    "Carpeta",
                    value: nombreCarpetaNubeSeguro
                        ?? (nubePorReelegir
                          ? "Hay que elegirla de nuevo"
                          : "Sin elegir"))
                Button(carpetaNube == nil && !nubePorReelegir
                       ? "Elegir carpeta de la nube…"
                       : "Cambiar carpeta de la nube…") {
                    eligiendoNube = true
                }
                .disabled(operando
                          || ArranqueJuego.juegoEnMarchaID != nil)
                // Apagado con su motivo
                // (r265-08.5): operando o
                // con juego en marcha
                // solo se oía en gris.
                .accessibilityLabel(
                    (carpetaNube == nil && !nubePorReelegir
                     ? "Elegir carpeta de la nube"
                     : "Cambiar carpeta de la nube")
                    + (operando
                       ? ": espera a que termine "
                           + "el trabajo con las "
                           + "partidas"
                       : ArranqueJuego.juegoEnMarchaID != nil
                       ? ": hay un juego en marcha"
                       : "…"))
                // En el botón, no en el Form: dos
                // fileImporter en la misma vista se
                // pisaban y uno de los dos selectores
                // no salía.
                .fileImporter(isPresented: $eligiendoNube,
                              allowedContentTypes: [.folder],
                              allowsMultipleSelection: false) {
                    resultado in
                    switch resultado {
                    case .success(let urls):
                        guard let url = urls.first else {
                            aviso = "El selector no devolvió "
                                + "ninguna carpeta. "
                                + "Inténtalo de nuevo."
                            return
                        }
                        // La propia carpeta visible (o
                        // dentro de ella) no es una
                        // carpeta de nube (r104, 06-2):
                        // el motor escribiría
                        // <elegida>/<title ID>/save.dmsync
                        // dentro de la propia partida y
                        // el siguiente envío lo
                        // empaquetaría dentro de sí
                        // mismo. dm_store_cloud_saves lo
                        // rechaza también; aquí se dice
                        // por qué, en vez del aviso
                        // genérico.
                        if esCarpetaPropiaNube(url) {
                            aviso = "Esa carpeta es la de "
                                + "Peanuts en Archivos, o "
                                + "está dentro de ella: la "
                                + "sincronización se "
                                + "guardaría dentro de la "
                                + "propia partida. Elige una "
                                + "carpeta de fuera, por "
                                + "ejemplo de iCloud Drive."
                        } else if dm_store_cloud_saves(url) {
                            refrescarNube()
                            aviso = "Carpeta de partidas en "
                                + "la nube guardada: «"
                                + textoSeguroAcotado(
                                    url.lastPathComponent,
                                    maximo: 128) // r119 (06-10)
                                + "». Se usará al arrancar el juego."
                        } else {
                            aviso = "Esa carpeta no se pudo "
                                + "guardar para las partidas "
                                + "en la nube. Elige una "
                                + "carpeta de verdad, por "
                                + "ejemplo de iCloud Drive."
                        }
                    case .failure(let error):
                        aviso = mensajeErrorSelector(
                            error,
                            que: "la carpeta de la nube")
                    }
                }
                if carpetaNube != nil || nubePorReelegir {
                    Button("Quitar carpeta de la nube",
                           role: .destructive) {
                        dm_clear_cloud_saves()
                        refrescarNube()
                        // r244 (06-2): dm_clear_cloud_saves
                        // no devuelve nada y el éxito se
                        // decía siempre: si el bookmark
                        // seguía guardado, la pantalla lo
                        // volvía a enseñar como elegido
                        // bajo un aviso de «quitada». El
                        // refresco manda.
                        aviso = carpetaNube == nil
                            && !nubePorReelegir
                            ? "Carpeta de partidas en la "
                                + "nube quitada: la partida ya no "
                                + "se sincronizará. Lo que haya "
                                + "en esa carpeta no se borra."
                            : "No se pudo quitar la carpeta de "
                                + "partidas en la nube: sigue "
                                + "guardada y se usará al arrancar "
                                + "el juego. Vuelve a intentarlo."
                    }
                    .disabled(operando
                              || ArranqueJuego.juegoEnMarchaID != nil)
                    .accessibilityLabel(
                        "Quitar carpeta de la nube"
                        + (operando
                           ? ": espera a que "
                               + "termine el trabajo "
                               + "con las partidas"
                           : ArranqueJuego.juegoEnMarchaID != nil
                           ? ": hay un juego en marcha"
                           : "")) // r265-08.5
                }
                Text("Elige una carpeta, por ejemplo de iCloud "
                     + "Drive: dentro, el motor guarda la partida "
                     + "del primer usuario en una subcarpeta con "
                     + "el ID del juego. Al arrancar trae la copia "
                     + "de la nube si es la que cambió (la de este "
                     + "iPhone queda guardada en sus copias de "
                     + "sincronización) y tras guardar en el juego "
                     + "la envía de vuelta. Sin carpeta elegida "
                     + "no se sincroniza nada. Cámbiala o quítala "
                     + "antes de arrancar el juego.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-08.1
            }
        }.temaFormulario()
        .onAppear { refrescarNube() }
        // Vuelta del foco al terminar
        // (r268-08.3): el aviso de fin se enseña
        // igual y al cerrarlo el foco queda en
        // «Copia de seguridad», también si la
        // operación borró la fila de origen.
        .onChange(of: operando) { _, ahora in
            if !ahora,
               focoVozPartidas == "operando-partidas" {
                focoVozPartidas = "copia-partida"
            }
        }
        .navigationTitle("Partidas")
        // Como companion (r88): salir a mitad dejaba la
        // operación sin pantalla donde avisar.
        .navigationBarBackButtonHidden(operando)
        .fileImporter(isPresented: $importando,
                      allowedContentTypes: [.item, .folder, .zip],
                      allowsMultipleSelection: true) { resultado in
            let urls: [URL]
            switch resultado {
            case .success(let elegidas): urls = elegidas
            case .failure(let error):
                usuarioImportarID = nil
                // Cancelar no avisa; un fallo real del selector, sí.
                aviso = mensajeErrorSelector(error, que: "la partida")
                return
            }
            let destinoID = usuarioImportarID
            usuarioImportarID = nil
            guard let usuario = tienda.superficie.usuarios
                .first(where: { $0.id == destinoID }) else {
                aviso = "El usuario para el que ibas a importar "
                    + "ya no existe: no se ha importado nada."
                return
            }
            guard !urls.isEmpty else {
                aviso = "El selector no devolvió ningún "
                    + "archivo. Inténtalo de nuevo."
                return
            }
            // Origen del foco (r268-08.3): con el
            // selector de por medio ya no estaba en
            // «Importar partida».
            focoVozPartidas = "importar-partida"
            ejecutarOperacion { vista, trabajo in
                vista.importarPartidas(urls, usuario: usuario,
                                       trabajo: &trabajo)
            }
        }
        .alert("Partidas", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .confirmationDialog("¿Borrar esta copia de la lista?",
                            isPresented: Binding(
                                get: { confirmarBorrar != nil },
                                set: { if !$0 { confirmarBorrar = nil } }),
                            titleVisibility: .visible) {
            Button("Seguir sin borrar", role: .cancel) {}
            Button("Borrar copia", role: .destructive) {
                if let copia = confirmarBorrar {
                    // Origen del foco (r268-08.3).
                    focoVozPartidas =
                        "opciones-copia-" + copia.id
                    borrarCopia(copia)
                }
                confirmarBorrar = nil
            }
        } message: {
            Text("Se borra la copia que Peanuts guarda en importadas/ y su registro; tu archivo original, fuera de Peanuts, no se toca.")
        }
        .confirmationDialog("¿Restaurar esta copia?",
                            isPresented: Binding(
                                get: { confirmarRestaurar != nil },
                                set: { if !$0 { confirmarRestaurar = nil } }),
                            titleVisibility: .visible) {
            Button("Seguir sin restaurar", role: .cancel) {}
            Button("Restaurar", role: .destructive) {
                if let copia = confirmarRestaurar {
                    focoVozPartidas =
                        "opciones-copia-" + copia.id
                    restaurar(copia)
                }
                confirmarRestaurar = nil
            }
        } message: {
            Text("Sustituye la partida viva de "
                 + "\(nombreUsuarioSeguro) por «"
                 + "\(textoSeguroAcotado(confirmarRestaurar?.nombre ?? "", maximo: 128))». " // r121 (06-1)
                 // r249 (06-1): sin partida viva (primer
                 // arranque, importar y restaurar) no hay
                 // previa que guardar; el diálogo la
                 // prometía igual.
                 + "Si hay partida viva, antes se guarda una "
                 + "copia automática de ella, por si quieres "
                 + "volver.")
        }
    }

    /// La carpeta de la nube tal como el bookmark la
    /// resuelve hoy (CloudSaves.m abre su alcance y lo
    /// mantiene, como al arrancar el juego). Bookmark
    /// guardado que ya no resuelve —firma distinta,
    /// carpeta borrada o sustituida por un archivo— se
    /// dice «hay que elegirla de nuevo», no «sin
    /// elegir»: la sincronización está apagada hasta
    /// reelegirla, como avisa el motor en su registro.
    private func refrescarNube() {
        // r193 (06-4): los dos @State se reasignaban en
        // cada onAppear aunque no cambiaran, y el bookmark
        // de UserDefaults se leia tambien con carpeta
        // resuelta (donde el && ya daba false); mismos
        // valores, asignacion solo si difieren.
        let carpeta = dm_cloud_saves_path(nil)
        // r196 (06-1): el nombre seguro (URL + texto
        // acotado) se recalculaba en cada onAppear
        // aunque la carpeta no hubiera cambiado.
        if carpeta != carpetaNube {
            carpetaNube = carpeta
            nombreCarpetaNubeSeguro = carpeta.map {
                textoSeguroAcotado(
                    URL(fileURLWithPath: $0).lastPathComponent,
                    maximo: 128) // r121 (06-1)
            }
        }
        let reelegir = carpeta == nil
            && !(UserDefaults.standard
                .data(forKey: "cloudSavesBookmark")?
                .isEmpty ?? true)
        if reelegir != nubePorReelegir {
            nubePorReelegir = reelegir
        }
    }

    /// ¿La carpeta elegida para la nube es la raíz
    /// visible de Peanuts o está dentro de ella
    /// (saves/, la viva, importadas/, packs/)? Se
    /// resuelven los enlaces antes de comparar y se
    /// casa por claveAPFS, como el resto del frente:
    /// un enlace externo apuntando a saves/ o la
    /// misma carpeta en otra caja/forma Unicode es
    /// la misma carpeta en APFS (r104, 06-2).
    private func esCarpetaPropiaNube(_ url: URL) -> Bool {
        // r125 (06-8, sospecha): sin raíz visible con la que
        // comparar se leía «no es la propia» y la elección
        // pasaba, como en CloudSaves.m. Cerrado.
        guard let visible = RutasJuego.visible else {
            return true
        }
        let accediendo = url
            .startAccessingSecurityScopedResource()
        defer {
            if accediendo {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let elegida = ModKits.claveAPFS(
            url.resolvingSymlinksInPath()
                .standardizedFileURL.path)
        let raiz = ModKits.claveAPFS(
            visible.resolvingSymlinksInPath()
                .standardizedFileURL.path)
        // r198 (06-4): raiz + «/» creaba el temporal
        // entero solo para el prefijo.
        return elegida == raiz
            || (elegida.hasPrefix(raiz)
                && elegida.dropFirst(raiz.count)
                    .first == "/")
    }

    /// Lanza la operación fuera del hilo principal con
    /// una foto del estado y aplica sus cambios de
    /// registro al volver, en el principal. Mismos
    /// topes, orden, textos y veredictos que cuando iba
    /// síncrona; solo cambia que la pantalla responde y
    /// enseña que está trabajando (r102, 06-1).
    private func ejecutarOperacion(
        _ operacion: @escaping (PartidasJuegoView,
                                inout TrabajoPartidas) -> String) {
        guard !Self.operacionEnCurso else {
            aviso = "Ya hay una operación con las partidas "
                + "en marcha; espera a que termine."
            return
        }
        Self.operacionEnCurso = true
        Self.juegoOperacionEnCursoID = juegoID
        operando = true
        // Foco al progreso (r268-08.3), solo si
        // seguía en un control de esta pantalla
        // (copia/importar/opciones de una copia;
        // con diálogo o selector de por medio el
        // origen se marca antes de llamar aquí).
        if focoVozPartidas != nil {
            focoVozPartidas = "operando-partidas"
        }
        // Que Usuarios se entere (r103, 06-1): borrar o
        // crear un usuario a mitad dejaba la previa
        // automática huérfana y un aviso sobre alguien
        // que ya no está.
        tienda.operacionPartidasEnCurso = true
        // Sin suspensión a mitad (r103, 06-2): tarea en
        // segundo plano mientras dura y pantalla
        // despierta, como construyendo/escaneando; al
        // aplicar se cierra y el autobloqueo vuelve a
        // lo que manda la app.
        let tareaFondo = TareaFondoOperacion()
        tareaFondo.empezar(nombre: "Partidas")
        UIApplication.shared.isIdleTimerDisabled = true
        var trabajo = TrabajoPartidas(
            usuarios: tienda.superficie.usuarios,
            copias: tienda.superficie.copiasPartida,
            nombreJuego: juego?.catalogo.nombre)
        let vista = self
        Task.detached(priority: .userInitiated) {
            let mensaje = operacion(vista, &trabajo)
            await MainActor.run {
                Self.operacionEnCurso = false
                Self.juegoOperacionEnCursoID = nil
                vista.operando = false
                vista.tienda.operacionPartidasEnCurso = false
                // Aplicar y guardar el estado ANTES de
                // cerrar la tarea en segundo plano
                // (r104, 06-8): aplicar muta la
                // superficie, cuyo didSet solo programa
                // el guardado con 400 ms de pausa en
                // una cola asíncrona, y si el jugador
                // salió de la app durante la operación
                // —justo el caso que la tarea protege—
                // iOS podía matar el proceso en esa
                // ventana con la restauración hecha y
                // la copia en importadas/ pero sin su
                // registro en el JSON al reabrir.
                let avisoFinal = vista.aplicar(
                    trabajo, mensaje: mensaje)
                vista.tienda.guardarEstadoAhora()
                tareaFondo.terminar()
                UIApplication.shared.isIdleTimerDisabled =
                    vista.tienda.ajustes
                        .pantallaEncendidaPreparando
                    && (vista.tienda.escaneando
                        || vista.tienda.biblioteca.contains(
                            where: { $0.estado == .construyendo }))
                    || ArranqueJuego.juegoEnMarchaID != nil
                vista.aviso = avisoFinal
            }
        }
    }

    /// Aplica en el hilo principal los cambios de
    /// registro recogidos fuera. No se vuelca la foto
    /// entera: lo que cambiara en pantalla mientras
    /// tanto (un usuario borrado en otra ventana) no se
    /// resucita, y una copia nueva de un usuario que ya
    /// no existe no se registra en ninguna lista (su
    /// archivo queda en importadas/, como los demás
    /// archivos de un usuario borrado) y se dice.
    // r205 (06-2): solo lo llama el MainActor.run de
    // ejecutarOperacion y toca Tienda/@State.
    @MainActor
    private func aplicar(_ trabajo: TrabajoPartidas,
                         mensaje: String) -> String {
        // r191 (06-2): cada borrado/alta/restaurada/
        // marcador publicaba la superficie entera y
        // rearmaba el guardado (hasta 100 altas y 64
        // marcadores por operacion, en el hilo
        // principal); se aplica en local y entra de una
        // vez, mismos registros y orden.
        var superficieLocal = tienda.superficie
        var huboCambio = false
        if let borrada = trabajo.borrada {
            // r189 (06-2): dos firstIndex sobre las hasta
            // 10.000 copias en el hilo principal (el segundo
            // entero si no habia exacto); una pasada que
            // guarda la primera reserva y para en el primer
            // exacto, que sigue mandando sobre la reserva.
            var indiceExacto: Int?
            var indiceReserva: Int?
            // r201 (06-4): id/juego/usuario de la
            // borrada se releian por copia recorrida
            // (hasta 10.000) en el hilo principal;
            // ligados una vez, misma reserva.
            let idBorrada = borrada.id
            let juegoBorrada = borrada.juegoID
            let usuarioBorrada = borrada.usuarioID
            for (i, copia) in superficieLocal.copiasPartida
                .enumerated()
            where copia.id == idBorrada {
                if copia == borrada {
                    indiceExacto = i
                    break
                }
                if indiceReserva == nil,
                   copia.juegoID == juegoBorrada,
                   copia.usuarioID == usuarioBorrada {
                    indiceReserva = i
                }
            }
            if let indice = indiceExacto ?? indiceReserva {
                superficieLocal.copiasPartida.remove(at: indice)
                huboCambio = true
            }
        }
        var sinRegistrar = 0
        // r148 (06-9): contains lineal por copia nueva
        // contra usuarios/biblioteca; conjuntos una vez,
        // mismo veredicto.
        // r170 (06-1): los conjuntos se construían (map+Set de
        // usuarios y biblioteca) también sin copias nuevas.
        // r178 (06-6): map copiaba los id a un array antes
        // del conjunto; lazy, mismo conjunto.
        // r182 (06-6): con pocas copias nuevas, busqueda
        // lineal; los conjuntos enteros solo pasado el umbral.
        // r194 (06-9): con el tope de copias lleno los
        // conjuntos de ids se construian igual para
        // rechazar todas las nuevas por el tope.
        // r201 (06-3): nuevas.count y
        // copiasPartida.count se releian en el
        // juicio de indexar, la reserva y la cuenta
        // inicial del tope; una vez cada cuenta
        // (la reserva no cambia la cuenta).
        let cuentaNuevas = trabajo.nuevas.count
        let cuentaCopiasInicial =
            superficieLocal.copiasPartida.count
        let indexarIDs = cuentaNuevas > 4
            && cuentaCopiasInicial < 10_000
        let idsUsuarios = indexarIDs
            ? Set(superficieLocal.usuarios.lazy.map(\.id))
            : Set<String>()
        let idsBiblioteca = indexarIDs
            ? Set(tienda.biblioteca.lazy.map(\.id))
            : Set<String>()
        // r196 (06-4): append recopaba las hasta 10.000
        // copias al crecer sin reserva para el lote.
        if cuentaNuevas > 0 { // r201 (06-3)
            superficieLocal.copiasPartida.reserveCapacity(
                min(10_000,
                    cuentaCopiasInicial + cuentaNuevas))
        }
        // r198 (06-3): copiasPartida.count se releia
        // por nueva (hasta 100) para el tope; cuenta
        // local que sube con cada alta, mismo tope.
        var cuentaCopias = cuentaCopiasInicial // r201 (06-3)
        for nueva in trabajo.nuevas {
            // Ni de un juego que ya no está en la
            // biblioteca (r104, 06-3): quitarlo durante
            // la operación ya se bloquea, pero si salió
            // por otra vía su copia nueva no resucita
            // en una lista que el aviso de quitar
            // prometió sin registro.
            // r195 (06-2): alcanzado el tope a mitad del
            // lote, cada nueva restante pagaba las dos
            // busquedas de id para rechazarse por el tope.
            if cuentaCopias < 10_000,
               (indexarIDs
                    ? idsUsuarios.contains(nueva.usuarioID)
                    : superficieLocal.usuarios.contains {
                        $0.id == nueva.usuarioID
                    }),
               (indexarIDs
                    ? idsBiblioteca.contains(nueva.juegoID)
                    : tienda.biblioteca.contains {
                        $0.id == nueva.juegoID
                    }) {
                superficieLocal.copiasPartida.append(nueva)
                cuentaCopias += 1
                huboCambio = true
            } else {
                sinRegistrar += 1
            }
        }
        if let restaurada = trabajo.restaurada {
            // r201 (06-5): id/juego/usuario de la
            // restaurada se releian por copia del
            // firstIndex (hasta 10.000) y su fecha dos
            // veces; ligados una vez, misma copia.
            let idRestaurada = restaurada.id
            let juegoRestaurada = restaurada.juegoID
            let usuarioRestaurada = restaurada.usuarioID
            let fechaRestaurada = restaurada.restauradaEl
            if let i = superficieLocal.copiasPartida
               .firstIndex(where: {
                   $0.id == idRestaurada
                       && $0.juegoID == juegoRestaurada
                       && $0.usuarioID == usuarioRestaurada
               }) {
            // r196 (06-3): asignar el mismo valor marcaba
            // huboCambio y republicaba/guardaba la
            // superficie entera sin cambio.
            if superficieLocal.copiasPartida[i]
                .restauradaEl != fechaRestaurada {
                superficieLocal.copiasPartida[i]
                    .restauradaEl = fechaRestaurada
                huboCambio = true
            }
            }
        }
        // r146 (06-1): cada marcador refrescado buscaba su
        // copia con firstIndex sobre hasta 10.000 copias:
        // decenas de marcadores por operación eran
        // O(marcadores x copias) comparando ids guardados
        // (sin acotar al decodificar) en el hilo principal.
        // Índice por id una vez; dentro de cada id se
        // conserva la primera coincidencia exacta, como
        // firstIndex.
        if !trabajo.marcadoresRefrescados.isEmpty {
            // r179 (06-2): se indexaban las hasta 10.000
            // copias aunque los marcadores refrescados
            // fueran un punado; solo sus ids, mismo orden.
            let idsRefrescados = Set(
                trabajo.marcadoresRefrescados.lazy.map(\.id))
            var indicesPorID: [String: [Int]] = [:]
            indicesPorID.reserveCapacity(
                min(idsRefrescados.count, 1024))
            for (i, copia) in superficieLocal.copiasPartida
                .enumerated()
            where idsRefrescados.contains(copia.id) {
                indicesPorID[copia.id, default: []].append(i)
            }
            for refrescada in trabajo.marcadoresRefrescados {
                // r201 (06-6): id/juego/usuario/
                // bookmark de la refrescada se releian
                // en el indice, por candidata y en el
                // juicio/asignacion; ligados una vez.
                let idRefrescada = refrescada.id
                let juegoRefrescada = refrescada.juegoID
                let usuarioRefrescada = refrescada.usuarioID
                let bookmarkRefrescada = refrescada.bookmark
                if let i = indicesPorID[idRefrescada]?
                    .first(where: { indice in
                        // r197 (06-5): copiasPartida[indice]
                        // se reindexaba dos veces por
                        // candidata; ligada una vez.
                        let candidata = superficieLocal
                            .copiasPartida[indice]
                        // r192 (06-1): el indice es de la
                        // lista local (tras borrados y
                        // altas de esta pasada) y el
                        // usuario se juzgaba en la
                        // publicada: otra copia, o fuera
                        // de rango si la local crecio.
                        return candidata.juegoID
                            == juegoRefrescada
                            && candidata.usuarioID
                                == usuarioRefrescada
                    }) {
                    if superficieLocal.copiasPartida[i]
                        .bookmark != bookmarkRefrescada {
                        superficieLocal.copiasPartida[i]
                            .bookmark = bookmarkRefrescada
                        huboCambio = true
                    }
                }
            }
        }
        if huboCambio {
            tienda.superficie = superficieLocal
        }
        guard sinRegistrar > 0 else { return mensaje }
        return mensaje + " "
            + textoCantidad(sinRegistrar, "copia", "copias")
            + (sinRegistrar == 1
               ? " no quedó registrada: su usuario o su "
               : " no quedaron registradas: su usuario o su ")
            + "juego ya no existe o se llegó al tope de "
            + "10.000 copias; el archivo queda en "
            + "importadas/."
    }

    /// Marcador de una copia, como Tienda.bookmark pero
    /// sin tocar Tienda (@MainActor) desde la operación.
    private static func marcador(de url: URL) -> Data? {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer {
            if accediendo {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try? url.bookmarkData(options: .minimalBookmark,
                                     includingResourceValuesForKeys: nil,
                                     relativeTo: nil)
    }

    /// Importar la selección del selector, fuera del
    /// hilo principal: mismo bucle, topes y aviso que
    /// cuando iba en el closure del fileImporter.
    private func importarPartidas(_ urls: [URL],
                                  usuario: Usuario,
                                  trabajo: inout TrabajoPartidas)
        -> String {
        var copiadas = 0
        // r181 (06-5): solo se ensenan los primeros 20
        // fallos y el conteo del resto; guardar solo
        // esos (sin ni construir el texto de los demas)
        // y contar aparte. Mismo aviso.
        var fallos: [String] = []
        var fallosTotal = 0
        // r201 (06-8): urls.count se releia en la
        // reserva de fallos, el lote y las omitidas
        // por importacion; una vez.
        let cuentaURLs = urls.count
        fallos.reserveCapacity(min(20, cuentaURLs))
        func anotaFallo(_ texto: @autoclosure () -> String) {
            fallosTotal += 1
            if fallos.count < 20 { fallos.append(texto()) }
        }
        // Tope por selección: miles de archivos se
        // copiaban sin decir nada.
        // r193 (06-3): carpetaImportadas (preparar carpetas
        // visibles + enlaces) se recalculaba por archivo
        // del lote (hasta 100) para el mismo usuario; una
        // vez, y abajo se rejudgan solo los enlaces por
        // archivo, como antes.
        // r201 (06-7): usuario.id se releia en la
        // carpeta, los nombres protegidos y cada
        // copia registrada del lote (hasta 100);
        // ligado una vez, mismo usuario.
        let idUsuarioImportar = usuario.id
        let carpetaBase = carpetaImportadas(
            usuarioID: idUsuarioImportar)
        if let carpeta = carpetaBase {
            do {
                try barrerHuerfanos(
                    en: carpeta, prefijo: ".parcial-",
                    proteger: nombresRegistrados(
                        usuarioID: idUsuarioImportar,
                        trabajo: trabajo))
            } catch {
                // r279 (06-1): el localizedDescription
                // crudo salia en ingles en medio del
                // aviso, contra motivoErrorArchivo.
                return "No se ha importado nada: "
                    + motivoErrorArchivo(error) + "."
            }
        }
        // r198 (06-2): min(urls.count, 100) se
        // recalculaba en reservas, bucle y aviso.
        let lote = min(cuentaURLs, 100) // r201 (06-8)
        let omitidas = max(0, cuentaURLs - 100)
        // r196 (06-5): createDirectory de la misma
        // carpeta en cada archivo del lote (hasta 100);
        // una vez creada, los enlaces se rejudgan por
        // archivo como antes (sinEnlaces arriba).
        var carpetaCreada = false
        // r197 (06-3): append de hasta 100 nuevas sobre
        // las hasta 10.000 copias sin reserva recopaba
        // la lista al crecer, y nuevas igual.
        // r201 (06-9): trabajo.copias.count se
        // releia en la reserva y en la guarda del
        // tope por archivo del lote; cuenta local
        // que sube con cada alta, mismo tope.
        var cuentaCopiasTrabajo = trabajo.copias.count
        trabajo.copias.reserveCapacity(min(
            10_000, cuentaCopiasTrabajo + lote))
        trabajo.nuevas.reserveCapacity(
            trabajo.nuevas.count + lote)
        for url in urls.prefix(lote) {
            // Tope del estado guardado (10.000 filas al
            // decodificar): importar más las enseñaba
            // hoy y al reabrir se perdían en silencio.
            guard cuentaCopiasTrabajo < 10_000 else {
                anotaFallo("ya hay 10.000 copias guardadas, "
                           + "el tope del estado")
                break
            }
            let accediendo = url.startAccessingSecurityScopedResource()
            // Copia real a Documents/Peanuts/importadas/<title ID>/
            // <usuario>/, fuera de DM_SAVE (saves/<title ID> es la
            // partida viva que monta el motor), sin pisar una
            // anterior del mismo nombre. Solo se registra lo que
            // se copió de verdad.
            // r188 (06-3): lastPathComponent tambien en el
            // catch y en el else por importada; una vez (en
            // todo camino se pedia), mismos textos.
            let nombreURL = url.lastPathComponent
            if let carpeta = carpetaBase,
               sinEnlaces(carpeta, niveles: 4) {
                do {
                    try validarImportada(url)
                    if !carpetaCreada {
                        try FileManager.default
                            .createDirectory(
                                at: carpeta,
                                withIntermediateDirectories: true)
                        carpetaCreada = true
                    }
                    let (destino, bytesCopia) = try copiarAtomico(
                        url, en: carpeta,
                        nombre: nombreURL)
                    copiadas += 1
                    // r121 (06-5): «.sav» sin extensión que
                    // quitar dejaba nombre vacío en lista y
                    // diálogos; el nombre entero si no queda.
                    let nombreImportada = esCarpeta(url)
                        ? nombreURL
                        : url.deletingPathExtension()
                            .lastPathComponent
                    let nueva = CopiaPartida(
                        juegoID: juegoID,
                        usuarioID: idUsuarioImportar, // r201 (06-7)
                        nombre: nombreImportada.isEmpty
                            ? nombreURL
                            : nombreImportada,
                        origen: "Importada",
                        nombreArchivo: destino.lastPathComponent,
                        bookmark: Self.marcador(de: destino),
                        tamanoBytes: bytesCopia)
                    trabajo.copias.append(nueva)
                    cuentaCopiasTrabajo += 1 // r201 (06-9)
                    trabajo.nuevas.append(nueva)
                } catch {
                    carpetaCreada = false // r196 (06-5)
                    // r122 (06-1): «, nil» tras el texto --
                    // Array.append no acepta un segundo
                    // argumento; no compilaba.
                    anotaFallo(textoSeguroAcotado(
                                   nombreURL,
                                   maximo: 128) // r119 (06-10)
                               + ": " + motivoErrorArchivo(error))
                }
            } else {
                anotaFallo(textoSeguroAcotado(
                               nombreURL, maximo: 128)
                           + ": sin carpeta de documentos")
            }
            if accediendo { url.stopAccessingSecurityScopedResource() }
        }
        // r125 (06-10): el juegoID entero, con controles si los
        // trae, en el aviso, como los nombres vecinos acotados.
        return (fallosTotal == 0
            ? "Partida importada a Archivos › Peanuts › importadas › "
                + "\(textoSeguroAcotado(juegoID, maximo: 128)), fuera de la carpeta viva, y registrada "
                + "con fecha de hoy. Para jugarla, Restaurar."
            : "Copiadas \(copiadas) de \(lote). "
                + "No se pudo copiar: "
                + fallos.joined(separator: "; ")
                + (fallosTotal > 20
                   ? "; y \(fallosTotal - 20) más" : "")
                + ". Lo no copiado no se ha registrado.")
            + (omitidas > 0
               ? " " + textoCantidad(omitidas,
                                      "archivo", "archivos")
                   + (omitidas == 1
                      ? " de la selección no se ha procesado"
                      : " de la selección no se han procesado")
                   + " (máximo 100 por vez); "
                   + "vuelve a elegirlos."
               : "")
    }

    private func filaCopia(_ copia: CopiaPartida,
                           hayOtroUsuario: Bool,
                           nombresUsuariosSeguros: [String])
        -> some View { // r190 (06-3), r191 (06-6)
        // r185 (06-1): el nombre seguro se calculaba dos veces
        // por fila y render (titulo y accesibilidad); una vez.
        let nombreSeguro = textoSeguroAcotado(copia.nombre, maximo: 128)
        // r201 (06-10): la lista de usuarios y el
        // usuario de la copia se releian por fila,
        // por otro usuario y render en el submenu;
        // ligados una vez en la fila (CoW).
        let usuariosFila = tienda.superficie.usuarios
        let idUsuarioCopia = copia.usuarioID
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nombreSeguro).font(.subheadline.bold())
                    Text(detalle(copia)).font(.caption)
                        .foregroundStyle(tema.texto2) // r265-08.1
                }
                Spacer()
                Menu {
                    Button("Restaurar") { confirmarRestaurar = copia }
                    // Sin otro usuario el submenú salía
                    // vacío y tocarlo no hacía nada
                    // (r94): solo sale si hay destino.
                    if hayOtroUsuario { // r190 (06-3)
                        Menu("Copiar a otro usuario") {
                            // r179 (06-3): filter+Array copiaba
                            // los usuarios por fila y render;
                            // indices, mismos botones y orden.
                            ForEach(usuariosFila.indices,
                                    id: \.self) { indiceOtro in
                                let otro =
                                    usuariosFila[indiceOtro]
                                if otro.id != idUsuarioCopia {
                                    Button(nombresUsuariosSeguros[indiceOtro]) { copiar(copia, a: otro) }
                                }
                            }
                        }
                    }
                    Button("Borrar", role: .destructive) {
                        confirmarBorrar = copia
                    }
                } label: {
                    // Objetivo 44 pt (r89): el icono
                    // solo medía ~20 en su fila.
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel(
                            "Opciones de la copia \(nombreSeguro)"
                            + (operando
                               ? ": espera a que "
                                   + "termine el "
                                   + "trabajo con las "
                                   + "partidas"
                               : "")) // r265-08.5
                }
                .disabled(operando)
                .accessibilityFocused(
                    $focoVozPartidas,
                    equals: "opciones-copia-"
                        + copia.id) // r268-08.3
            }
            if let restaurada = copia.restauradaEl {
                Label("Restaurada el \(fecha(restaurada))",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-08.1
            }
        }
        .padding(.vertical, 2)
    }

    private func detalle(_ copia: CopiaPartida) -> String {
        // r119 (06-10): origen/nombreArchivo come from a
        // stored record; whole, with controls, in the row,
        // where neighbours bound names to 128 (r117 06-6).
        // r184 (06-1): array de partes + joined por fila
        // en cada render; directo con reserva, mismo texto.
        // r262 (06-1): sin fecha es el centinela
        // distantPast, no el año 1 que pintaba el
        // formateador ni el 1970 de antes.
        var salida = copia.fecha == .distantPast
            ? "Sin fecha" : fecha(copia.fecha)
        // r191 (06-7): reserva de 320 por fila y render
        // tambien sin archivo ni tamano que pegar (la
        // fecha y el origen caben de sobra); solo cuando
        // algo mas se pega, mismo texto.
        // r197 (06-4): 320 fijos aunque las partes
        // seguras sumaran mucho menos; partes ligadas
        // una vez y reserva a su tamaño, mismo texto.
        let origenSeguro = textoSeguroAcotado(
            copia.origen, maximo: 128)
        let archivoSeguro = copia.nombreArchivo.map {
            textoSeguroAcotado($0, maximo: 128)
        }
        // r198 (06-1): tamanoBytes se desempaquetaba
        // dos veces por fila y render.
        let tamanoSeguro = copia.tamanoBytes.flatMap {
            $0 >= 0 ? textoTamanoArchivo(Int64($0)) : nil
        }
        salida.reserveCapacity(
            salida.count + 3 + origenSeguro.count
                + (archivoSeguro.map { 3 + $0.count } ?? 0)
                + (tamanoSeguro.map { 3 + $0.count } ?? 0))
        salida += " · "
        salida += origenSeguro
        if let archivoSeguro {
            salida += " · "
            salida += archivoSeguro
        }
        // r118 (06-10): a stored size can be negative
        // (tolerant decode of an old/touched record) and
        // the row showed "-5 bytes".
        if let tamanoSeguro { // r197 (06-4)
            // En español fijo, como la fecha vecina y el
            // resto de la UI (r57): ByteCountFormatter
            // seguía el idioma del teléfono y con el
            // iPhone en inglés salía «1.5 MB» aquí.
            salida += " · "
            salida += tamanoSeguro
        }
        return salida
    }

    // Formateadores una vez: crearlos por fila y render
    // con miles de copias congelaba la lista.
    // r198 (06-5): el conjunto de claves se
    // construia en el enumerador y otra vez por
    // entrada (hasta 100.000) al revisar el arbol.
    private static let clavesArbolPartida: Set<URLResourceKey> = [
        .isSymbolicLinkKey, .isRegularFileKey,
        .isDirectoryKey, .fileSizeKey]
    private static let formateadorFecha: DateFormatter = {
        let f = DateFormatter()
        // Gregoriano (r59): heredaba el del iPhone y con
        // el budista la copia salía del año 2569.
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "es_ES")
        // r195 (06-3): sin zona autoactualizable, viajar
        // dejaba las fechas de las copias en la zona de
        // cuando nacio el formateador compartido.
        f.timeZone = TimeZone.autoupdatingCurrent
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
    // r205 (06-3): fecha() tambien corre fuera del
    // principal (hacerCopiaSeguridad en la operacion
    // separada) y el formateador compartido se usaba
    // sin cerrojo, contra marcaFecha (r142).
    private static let cerrojoFecha = NSLock()
    private func fecha(_ fecha: Date) -> String {
        Self.cerrojoFecha.lock()
        defer { Self.cerrojoFecha.unlock() }
        return Self.formateadorFecha.string(from: fecha)
    }

    // MARK: Rutas y copia real de archivos

    /// importadas/<title ID>/<usuario>/ en Documents/Peanuts, fuera
    /// de DM_SAVE. Ahí viven copias e importadas.
    /// Un componente de ruta guardado (title ID, usuario,
    /// nombre de archivo de una copia): ni separadores ni
    /// «.»/«..» ni controles. Sin esto, un registro viejo o
    /// tocado con «../../» salía de importadas/ al localizar
    /// y al borrar (el prefijo léxico lo dejaba pasar).
    /// «^[A-Za-z]:» por bytes (r93).
    static func esLetraUnidad(_ nombre: String) -> Bool {
        // r170 (06-2): utf8.count recorría el nombre entero
        // para mirar dos bytes; prefijo acotado, mismo juicio.
        let b = nombre.utf8
        guard b.prefix(2).count == 2 else { return false }
        let primero = b[b.startIndex]
        let segundo = b[b.index(after: b.startIndex)]
        return segundo == 58
            && ((65...90).contains(primero)
                || (97...122).contains(primero))
    }

    static func componenteSeguro(_ texto: String) -> Bool {
        // Y que quepa como componente: 255 bytes en APFS.
        // Un id o nombre guardado más largo (o de 128
        // grafemas con marcas combinantes de sobra) no
        // puede existir en disco y cada operación fallaba
        // con el error genérico del sistema.
        // r159 (06-8): cuatro pasadas (cuenta UTF-8,
        // contains «/», contains «\\» y escalares de
        // control) sobre ids/nombres guardados, que
        // pueden ser de megas; una pasada por bytes.
        // ControlCharacters es Cc: U+0000-001F,
        // U+007F-009F (este último C2 80-9F en UTF-8).
        var cuenta = 0
        var soloPuntos = true
        var trasC2 = false
        for byte in texto.utf8 {
            cuenta += 1
            if cuenta > 255 { return false }
            if trasC2 {
                trasC2 = false
                if byte >= 0x80 && byte <= 0x9F {
                    return false
                }
            }
            if byte == 0xC2 { trasC2 = true }
            if byte == 0x2F || byte == 0x5C
                || byte < 0x20 || byte == 0x7F {
                return false
            }
            if byte != 0x2E { soloPuntos = false }
        }
        return cuenta > 0 && !(soloPuntos && cuenta <= 2)
    }

    private func carpetaImportadas(usuarioID: String) -> URL? {
        guard Self.componenteSeguro(juegoID),
              Self.componenteSeguro(usuarioID) else { return nil }
        RutasJuego.prepararCarpetasVisibles()
        guard let visible = RutasJuego.visible else { return nil }
        let carpeta = visible
            .appendingPathComponent("importadas", isDirectory: true)
            .appendingPathComponent(juegoID, isDirectory: true)
            .appendingPathComponent(usuarioID, isDirectory: true)
        // importadas/ es visible en Archivos: si ella o una
        // subcarpeta es un enlace a saves/, importar, copiar
        // y borrar la copia escribían/borraban en la partida
        // viva (el prefijo resuelto de borrarCopia pasaba,
        // porque carpeta y fuente resolvían al mismo sitio).
        guard sinEnlaces(carpeta, niveles: 4) else { return nil }
        return carpeta
    }

    /// Ni la carpeta ni sus ancestros dados son enlace: la
    /// raíz visible y saves/ también son visibles en
    /// Archivos, y un enlace ahí redirige igual que uno en
    /// la carpeta final (R3 cerró importadas/, no la viva).
    private func sinEnlaces(_ url: URL, niveles: Int) -> Bool {
        var actual = url
        for _ in 0..<niveles {
            if Self.esEnlace(actual) { return false }
            actual = actual.deletingLastPathComponent()
        }
        return true
    }

    /// ¿El nombre es el patrón de un escenificado propio
    /// («.parcial-<uuid>»/«.restaurar-<uuid>»)? Una partida
    /// importada puede llamarse así de verdad: registrarla
    /// con ese nombre hacía que el barrido de la siguiente
    /// operación la borrara como huérfana, con su registro
    /// apuntando a un archivo que ya no está (y restaurar
    /// creaba antes la previa, que barría su propia fuente).
    /// Patrón escenificado exacto «<prefijo><uuid>» juzgado
    /// por el sufijo (r123, 06-5): el prefijo se comprobaba
    /// plegado pero el UUID se extraía del nombre sin plegar
    /// con dropFirst(prefijo.count) -- una ligadura que pliega
    /// a dos letras del prefijo («.re\u{FB06}aurar-<uuid>»,
    /// \u{FB06} -> "st") acortaba el nombre un carácter, el
    /// corte comía el primer dígito del UUID y ni el barrido
    /// lo retiraba ni el nombre se reservaba al importar. El
    /// UUID final va exacto en ASCII, como lo crea la app, y
    /// lo de delante pliega al prefijo entero.
    private func esPatronHuerfano(_ nombre: String,
                                  prefijo: String) -> Bool {
        // r167 (06-5): count contaba los grafemas del
        // nombre entero (registrado, de megas) para
        // juzgar >36; los primeros 37 bastan.
        // r172 (06-1): sin cota superior, un nombre de
        // megas se copiaba en dropLast y se plegaba entero
        // para no casar; el plegado no borra escalares, así
        // que la cabeza no pasa del prefijo y el total no
        // pasa de prefijo + 36, mismo veredicto.
        // r184 (06-6): prefijo.utf8.count tres veces por
        // nombre juzgado en el barrido.
        let bytesPrefijo = prefijo.utf8.count
        // r185 (06-10): String(nombre.suffix(36)) copiaba la
        // cola y UUID la parseaba por nombre del barrido
        // (hasta 100.000); la forma UUID (8-4-4-4-12 hex con
        // guiones) se juzga por bytes sin copiar, mismo
        // veredicto: si los ultimos 36 caracteres casan esa
        // forma son ASCII y son los ultimos 36 bytes, y al
        // reves igual.
        // r193 (06-6): la cola UUID se juzgaba antes que
        // la longitud; en el barrido (hasta 100.000
        // nombres, casi todos cortos y sin patron) el
        // suffix+loop corria igual. Longitud primero,
        // mismo veredicto.
        guard nombre.prefix(37).count > 36,
              nombre.unicodeScalars
                  .prefix(bytesPrefijo + 37).count
                  <= bytesPrefijo + 36
        else { return false }
        var colaUUID = true
        var posCola = 0
        for byte in nombre.utf8.suffix(36) {
            let guion = posCola == 8 || posCola == 13
                || posCola == 18 || posCola == 23
            let hex = (48...57).contains(byte)
                || (65...70).contains(byte)
                || (97...102).contains(byte)
            if guion ? byte != 45 : !hex {
                colaUUID = false
                break
            }
            posCola += 1
        }
        guard colaUUID else { return false } // r193 (06-6)
        return ModKits.plegadoAPFS(
            String(nombre.dropLast(36))) == prefijo
    }

    private func esNombreReservadoCopia(_ nombre: String) -> Bool {
        // r185 (06-6): array literal por llamada; dos juicios
        // directos en el mismo orden, mismo veredicto.
        esPatronHuerfano(nombre, prefijo: ".parcial-")
            || esPatronHuerfano(nombre, prefijo: ".restaurar-")
    }

    /// Nombres registrados en importadas/ de este juego y
    /// usuario: el barrido no los toca aunque casen con el
    /// patrón reservado (copias de antes de renombrarlas).
    private func nombresRegistrados(usuarioID: String,
                                    trabajo: TrabajoPartidas)
        -> Set<String> {
        // r142 (06-1): una pasada, sin los arrays
        // intermedios de filter+compactMap sobre las
        // hasta 10.000 copias en cada operación.
        var nombres: Set<String> = []
        // r183 (06-10): sin reserva el conjunto rehasheaba
        // al crecer en cada operación; acotada, mismo conjunto.
        nombres.reserveCapacity(min(trabajo.copias.count, 1024))
        for copia in trabajo.copias
        where copia.juegoID == juegoID
            && copia.usuarioID == usuarioID {
            // Precompuesto: el nombre registrado
            // descompuesto y el de disco compuesto son
            // el mismo archivo en APFS y el barrido lo
            // borraba como huérfano «.parcial-<uuid>».
            // Resumida (r91): un nombreArchivo
            // guardado de megas se plegaba entero
            // y quedaba retenido en el conjunto
            // en cada operación.
            if let nombre = copia.nombreArchivo {
                nombres.insert(
                    ModKits.claveAPFSResumida(nombre))
            }
        }
        return nombres
    }

    /// Barre escenificados huérfanos «<prefijo><uuid>» de
    /// una operación cortada (app muerta a mitad de copiar
    /// o restaurar): nadie los barría y cada corte dejaba
    /// hasta 4 GiB en importadas/ o junto a la viva, en
    /// carpetas visibles que iOS no purga. Solo el patrón
    /// exacto que esta app crea; un «.antes-» no se toca
    /// (puede ser la viva apartada) y el contenido de un
    /// «.parcial-»/«.restaurar-» siempre tiene su fuente
    /// registrada. Se llama al empezar una operación:
    /// la guarda de una en curso (operacionEnCurso)
    /// asegura que no hay otra barriendo a la vez.
    /// `proteger` son los nombres de copias registradas de
    /// esa carpeta: una importada llamada como el patrón
    /// no es un huérfano.
    private func barrerHuerfanos(en carpeta: URL,
                                 prefijo: String,
                                 proteger: Set<String> = []) throws {
        // r124 (06-1): fallo() solo existía como función
        // local de revisarArbolPartida/validarImportada/
        // filasManifiesto -- aquí no resolvía y el archivo
        // no compilaba desde r121 (06-10). La misma forma
        // que las vecinas.
        func fallo(_ texto: String) -> NSError {
            NSError(domain: "Partidas", code: 14, userInfo: [
                NSLocalizedDescriptionKey: texto])
        }
        // r121 (06-10): enumeración y borrados se tragaban --
        // una carpeta ilegible no barría nada y un huérfano
        // de hasta 4 GiB que no se dejaba borrar quedaba
        // para siempre sin decirlo. Carpeta aún ausente no
        // es fallo (importar la crea después); presente e
        // ilegible, o huérfano que no se retira, sí.
        var esDirectorio: ObjCBool = false
        guard FileManager.default.fileExists(
                  atPath: carpeta.path,
                  isDirectory: &esDirectorio)
        else { return }
        // r122 (06-6): esDirectorio solo se usaba para la
        // existencia -- una carpeta enlace se enumeraba a
        // través de él y los huérfanos se borraban en la
        // carpeta apuntada; un archivo caía en el
        // enumerador nil. Presente y no carpeta real es
        // fallo, como ilegible.
        guard esDirectorio.boolValue, !Self.esEnlace(carpeta)
        else {
            throw fallo("no se pudo revisar «"
                        + textoSeguroAcotado(
                            carpeta.lastPathComponent,
                            maximo: 128)
                        + "» para retirar restos de una "
                        + "operación cortada")
        }
        var falloEnumeracion: Error?
        let enumerador = FileManager.default.enumerator(
            at: carpeta, includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, error in
                falloEnumeracion = error
                return false
            })
        // Recoger antes de borrar (r110, 06-1): borrar dentro
        // de la enumeración puede saltar hijos, como ya se
        // corrigió en el staging de mods (r105) y en la
        // limpieza de trucos (r106); un huérfano quedaba para
        // otra pasada sin decirlo.
        // Solo candidatos al patrón (r112, 06-8): recoger los
        // primeros 100.000 hijos dejaba un huérfano tras
        // 100.000 nombres ajenos sin barrer nunca, porque
        // cada pasada cortaba en el mismo sitio. Se recorre
        // todo y se retienen solo los que casan el patrón
        // (con el mismo tope de retenidos).
        var hijos: [(url: URL, nombre: String)] = [] // r170 (06-3)
        var examinadosBarrido = 0
        // r153 (06-2): la cota y el plegado entero del
        // nombre se pagaban por hijo examinado (hasta
        // 1.000.000 en cada operación) para mirar un
        // prefijo de 9-11 bytes. Cota una vez y
        // prefijoPlegadoAPFS, que solo pliega la cabeza
        // que puede formar el prefijo, con el mismo
        // veredicto que plegadoAPFS(nombre).hasPrefix.
        let maximoNombreHuerfano =
            4 * prefijo.utf8.count + 36
        while let hijo = enumerador?.nextObject() as? URL {
            enumerador?.skipDescendants()
            // r147 (06-8): la enumeración no tenía tope de
            // examinados (solo de retenidos): una carpeta
            // con millones de hijos se recorría entera en
            // cada operación. Pasado el tope se barre lo
            // encontrado y el resto queda para otra pasada,
            // como un huérfano tras el tope de retenidos.
            examinadosBarrido += 1
            if examinadosBarrido > 1_000_000 { break }
            let nombre = hijo.lastPathComponent
            // r186 (06-1): utf8.count recorría el
            // nombre entero por hijo del barrido
            // (hasta 1.000.000) para juzgar la cota;
            // prefijo acotado, mismo veredicto.
            guard nombre.utf8
                      .prefix(maximoNombreHuerfano + 1)
                      .count <= maximoNombreHuerfano,
                  ModKits.prefijoPlegadoAPFS(
                      nombre, prefijo)
            else { continue }
            hijos.append((hijo, nombre))
            if hijos.count >= 100_000 { break }
        }
        if enumerador == nil || falloEnumeracion != nil {
            throw fallo("no se pudo revisar «"
                        + textoSeguroAcotado(
                            carpeta.lastPathComponent,
                            maximo: 128)
                        + "» para retirar restos de una "
                        + "operación cortada")
        }
        var noRetirados = 0
        for (hijo, nombre) in hijos {
            // Prefiltro por bytes (r91): el patrón es
            // prefijo + UUID (36 ASCII) y se plegaban
            // los hasta 100.000 hijos enteros; más de
            // 4 bytes por escalar del prefijo más el
            // UUID nunca casa.
            // r170 (06-3): el tope de bytes ya se juzgó al
            // recoger (nombre guardado, sin recomputar
            // lastPathComponent ni recountar) y claveAPFS se
            // calculaba también sin nada que proteger.
            guard esPatronHuerfano(nombre, prefijo: prefijo),
                  proteger.isEmpty
                      || !proteger.contains(
                          ModKits.claveAPFS(nombre))
            else { continue }
            do {
                try FileManager.default.removeItem(at: hijo)
            } catch {
                noRetirados += 1
            }
        }
        if noRetirados > 0 {
            // r279 (06-2): El plural entre parentesis y el conteo crudo,
            // contra textoCantidad (sin «truco(s)», con
            // miles); el verbo concuerda con el numero.
            throw fallo((noRetirados == 1
                            ? "no se pudo retirar "
                            : "no se pudieron retirar ")
                        + textoCantidad(noRetirados,
                                        "resto", "restos")
                        + " de una "
                        + "operación cortada en «"
                        + textoSeguroAcotado(
                            carpeta.lastPathComponent,
                            maximo: 128) + "»")
        }
    }

    /// Reutiliza la misma recuperación que el arranque. Un error
    /// al recuperar impide crear o sustituir una partida encima.
    private func recuperarPartidas(_ usuario: Usuario, destino: URL,
                                   trabajo: TrabajoPartidas) -> Bool {
        // Diario de una restauración cortada primero
        // (r102, 06-2): completar o revertir antes de
        // copiar o restaurar encima de la mezcla.
        guard RutasJuego.recuperarDiariosRestauracion(
                  en: destino.deletingLastPathComponent(),
                  destinoPrincipal: destino.lastPathComponent),
              RutasJuego.recuperarApartada(destino)
        else { return false }
        if !esPrimero(usuario, trabajo: trabajo) { return true }
        guard let dispositivo = carpetaDispositivo() else { return false }
        return RutasJuego.recuperarApartada(dispositivo)
    }

    /// ¿Es un enlace simbólico (sin seguirlo)?
    static func esEnlace(_ url: URL) -> Bool {
        // r113 (06-9): resourceValues failing (permission, I/O)
        // read as «not a link», so sinEnlaces let a folder it could
        // not judge through. lstat, and only «not there» is not a
        // link; any other failure counts as one (fail closed).
        var st = Darwin.stat() // r128 (06-10): qualified type, as Darwin.statfs above
        if Darwin.lstat(url.path, &st) == 0 { // r127 (06-7): qualified, as Darwin.open below
            return (st.st_mode & S_IFMT) == S_IFLNK
        }
        return Darwin.errno != ENOENT
    }

    private func esCarpeta(_ url: URL) -> Bool {
        var carpeta: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path,
                                              isDirectory: &carpeta)
            && carpeta.boolValue
    }

    /// «main»/«device» en minúsculas o «» (r162, 06-1):
    /// los tres sitios que lo juzgaban contaban utf8 dos
    /// veces (4 y 6) y bajaban el nombre entero por hijo
    /// (hasta 100.000). Lo que baja a esas palabras ASCII
    /// con 4/6 bytes es ASCII en cualquier caja (r153);
    /// por bytes y devolviendo el literal, mismo «bajo»
    /// también en el aviso.
    static func bajoMainDevice(_ nombre: String) -> String {
        let n = nombre.utf8.prefix(7).count // r170 (06-2): solo 4/6 casan
        guard n == 4 || n == 6 else { return "" }
        let palabra = n == 4 ? "main" : "device"
        let casa = zip(nombre.utf8, palabra.utf8)
            .allSatisfy { ($0 | 32) == $1 }
        return casa ? palabra : ""
    }

    /// Nombre de carpeta de usuario (UUID o su hex de 32):
    /// en la raíz antigua, la de un usuario ya borrado no
    /// es partida del primero ni entra en su copia.
    static func esNombreUsuario(_ nombre: String) -> Bool {
        // UUID de verdad (8-4-4-4-12) o su hex de 32:
        // «----<32 hex>» contaba como usuario y una
        // carpeta de datos así se excluía de la raíz
        // antigua como si fuera de otro usuario (r48,
        // residual de r47).
        // Bytes primero (r91): Array(nombre)
        // copiaba en grafemas un id guardado de
        // megas; el válido es ASCII de 32/36 bytes.
        // r162 (06-2): utf8.count dos veces y Array en
        // grafemas por hijo; bytes una vez. Un byte no
        // ASCII no es hex ni guion, así que el conteo de
        // grafemas que se exigía sale del mismo juicio.
        // r170 (06-2): Array copiaba el nombre entero (megas
        // artesanales) antes de juzgar 32/36; prefijo de 37.
        // r198 (06-6): Array(prefix(37)) asignaba por
        // nombre juzgado (hasta 100.000 hijos); una
        // pasada por bytes con posicion, mismo juicio
        // (32 hex, o 36 con guiones en 8/13/18/23).
        var cuenta = 0
        var hex32 = true
        var uuid36 = true
        for b in nombre.utf8.prefix(37) {
            let esHex = (b >= 48 && b <= 57)
                || (b >= 65 && b <= 70)
                || (b >= 97 && b <= 102)
            if !esHex { hex32 = false }
            let guion = cuenta == 8 || cuenta == 13
                || cuenta == 18 || cuenta == 23
            if guion ? b != 45 : !esHex { uuid36 = false }
            cuenta += 1
        }
        return (cuenta == 32 && hex32)
            || (cuenta == 36 && uuid36)
    }

    /// La misma selección para detectar y para copiar la raíz antigua
    /// que usa prepararSaves al migrarla. Una carpeta con 32 dígitos
    /// hex puede ser un dato legítimo en una partida ya separada.
    // r167 (06-1): el id de cada usuario se plegaba
    // por hijo examinado (hasta 100.000); el conjunto
    // plegado se construye una vez por barrido, con
    // la misma cota de escalares (r91: el plegado no
    // borra escalares y el nombre de disco tiene
    // ≤255; un id con más nunca casa).
    private func idsUsuariosPlegados(
        _ trabajo: TrabajoPartidas) -> Set<String> {
        var ids: Set<String> = []
        ids.reserveCapacity(min(trabajo.usuarios.count, 1024)) // r180 (06-5): solo cortos distintos
        for usuario in trabajo.usuarios
        where usuario.id.unicodeScalars.prefix(256).count
            <= 255 {
            ids.insert(ModKits.plegadoAPFS(usuario.id))
        }
        return ids
    }

    private func excluirDeRaizAntigua(
        _ hijo: URL, idsPlegados: Set<String>,
        maximoIDPlegado: Int) -> Bool {
        let nombre = hijo.lastPathComponent
        // Plegado APFS: «importadaſ» ES importadas/ en
        // disco y contaba como dato de la raíz antigua
        // (se copiaba a la viva al migrar, r55).
        // r172 (06-2): se plegaba el nombre entero por hijo
        // (hasta 100.000) para dos prefijos y dos igualdades;
        // prefijo por la cabeza y plegado entero solo si
        // puede casar (el plegado no borra escalares: más
        // de 4 bytes por byte plegado nunca casa), mismo
        // veredicto.
        if ModKits.prefijoPlegadoAPFS(nombre, ".antes-")
            || ModKits.prefijoPlegadoAPFS(
                nombre, ".restaurar-") {
            return true
        }
        let limite = max(40, 4 * maximoIDPlegado)
        if nombre.utf8.prefix(limite + 1).count <= limite {
            let minusculas = ModKits.plegadoAPFS(nombre)
            if minusculas == "importadas"
                || idsPlegados.contains(minusculas) {
                return true
            }
        }
        return Self.esNombreUsuario(nombre) && esCarpeta(hijo)
    }

    private func tieneArchivos(_ url: URL,
                               trabajo: TrabajoPartidas) -> Bool {
        guard esCarpeta(url) else {
            return FileManager.default.fileExists(atPath: url.path)
        }
        // La raíz antigua puede traer importadas/ y las subcarpetas
        // de los usuarios: eso solo no es una partida.
        // Enumeración superficial acotada: contentsOfDirectory
        // asignaba todos los hijos antes de mirar el primero.
        let esRaiz = RutasJuego.saves(titleID: juegoID)?.path == url.path
        // Lectura incompleta o pasada del tope no es
        // «vacía»: tratarla así dejaba la viva fuera de la
        // copia y sin previa al restaurar encima. Lo no
        // sabido cuenta como que hay archivos; quien copia
        // o restaura ya revisa el árbol entero y falla ahí.
        var lecturaIncompleta = false
        let idsRaiz = esRaiz
            ? idsUsuariosPlegados(trabajo) : [] // r167 (06-1)
        let maximoIDRaiz = idsRaiz.reduce(0) {
            max($0, $1.utf8.count) // r172 (06-2)
        }
        let enumerador = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: nil,
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            })
        // r122 (06-5): enumerador nil (carpeta ilegible) no
        // entraba en el bucle y lecturaIncompleta quedaba
        // false: «vacía» sin haberla leído, contra el
        // comentario de arriba. Nil es lectura incompleta.
        if enumerador == nil { lecturaIncompleta = true }
        var vistos = 0
        while let hijo = enumerador?.nextObject() as? URL {
            enumerador?.skipDescendants()
            vistos += 1
            // Tope de trabajo total (el de árbol de partida):
            // pasado él, lo no sabido cuenta como que hay
            // archivos, como la lectura incompleta.
            if vistos > 100_000 { return true }
            // r116 (06-10): la exclusión de la raíz antigua va
            // antes del tope: con más de 4096 hijos excluidos
            // (importadas/, carpetas de usuarios, .antes-) y
            // ninguna partida, el tope devolvía «hay archivos»
            // y se creaba previa e intentaba copiar una viva
            // que al saltar los excluidos quedaba vacía.
            if esRaiz, excluirDeRaizAntigua(
                hijo, idsPlegados: idsRaiz,
                maximoIDPlegado: maximoIDRaiz) { continue }
            return true
        }
        return lecturaIncompleta
    }

    /// Presupuesto de una partida en carpeta, como el zip
    /// (100k entradas) y con bytes amplios pero finitos:
    /// elegir por error una carpeta enorme la enumeraba y
    /// la copiaba entera (varias veces al restaurar) en el
    /// hilo principal hasta llenar el disco. Valida de paso
    /// enlaces/especiales y cuenta archivos de verdad.
    static func revisarArbolPartida(
        _ url: URL, saltar: Set<String> = []
    ) throws -> (archivos: Int, bytes: Int, entradas: Int) {
        func fallo(_ texto: String) -> NSError {
            NSError(domain: "Partidas", code: 11, userInfo: [
                NSLocalizedDescriptionKey: texto])
        }
        var entradas = 0
        var archivos = 0
        var bytes = 0
        var lecturaIncompleta = false
        // r113 (06-10): the root itself was not judged -- the
        // enumerator follows it, so a linked folder passed as a
        // partida tree and the copy read through the link; and a
        // regular file whose size came back nil counted 0 bytes
        // against the 4 GiB cap (below).
        guard !esEnlace(url) else {
            throw fallo("eso es un enlace simbólico, no una "
                        + "partida: elige la carpeta de verdad")
        }
        guard let enumerador = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys:
                Array(clavesArbolPartida),
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            }) else { throw fallo("no se pudo leer la carpeta de partida") }
        // r155 (06-1): url.path + «/» se reconstruía y su
        // utf8.count se recontaba por hijo (100.000), y el
        // relativo entero se copiaba a String solo para
        // mirar su primer componente. Prefijo una vez y
        // primer componente por bytes, sin copiar el resto.
        let prefijoArbol = url.path + "/"
        let bytesPrefijoArbol = prefijoArbol.utf8.count
        while let hijo = enumerador.nextObject() as? URL {
            if !saltar.isEmpty {
                let rutaHijo = hijo.path
                let primero: String
                if rutaHijo.hasPrefix(prefijoArbol) {
                    let resto = rutaHijo.utf8
                        .dropFirst(bytesPrefijoArbol)
                    let finPrimero = resto.firstIndex(of: 0x2F)
                        ?? resto.endIndex
                    primero = String(
                        decoding: resto[..<finPrimero],
                        as: UTF8.self)
                } else {
                    primero = hijo.lastPathComponent
                }
                if saltar.contains(primero) {
                    enumerador.skipDescendants()
                    continue
                }
            }
            entradas += 1
            guard entradas <= 100_000 else {
                throw fallo("esa carpeta trae más de 100.000 "
                            + "entradas: no es una partida")
            }
            let v = try? hijo.resourceValues(
                forKeys: clavesArbolPartida)
            // r188 (06-2): isRegularFile se releia en el guard
            // y otra vez abajo por entrada (100.000); una vez.
            let esRegular = v?.isRegularFile == true
            guard v?.isSymbolicLink != true,
                  esRegular
                      || v?.isDirectory == true else {
                // r122 (06-7): el nombre entero, con
                // controles/salto si los trae, en el aviso.
                throw fallo("la carpeta trae un enlace o un "
                            + "archivo especial ("
                            + textoSeguroAcotado(
                                hijo.lastPathComponent,
                                maximo: 128)
                            + "): no es una partida de consola")
            }
            if esRegular {
                archivos += 1
                // Sin recortar el tamaño de cada archivo al
                // tope: uno sparse de 100 GiB contaba como
                // 4 GiB, pasaba la revisión y la copia lo
                // materializaba entero hasta llenar el disco.
                // Saturar solo la suma, que ya se rechaza.
                guard let tamanoCrudo = v?.fileSize else {
                    throw fallo("no se pudo leer la partida completa")
                }
                let tamano = max(tamanoCrudo, 0)
                bytes = tamano > (4 << 30) - bytes
                    ? (4 << 30) + 1 : bytes + tamano
                guard bytes <= 4 << 30 else {
                    throw fallo("esa carpeta pasa de 4 GiB: "
                                + "no es una partida")
                }
            }
        }
        guard !lecturaIncompleta else {
            throw fallo("no se pudo leer la partida completa")
        }
        return (archivos, bytes, entradas) // r251 (06-2)
    }

    /// Algún archivo regular de verdad dentro (una carpeta
    /// con solo subcarpetas vacías no es una partida).
    private func tieneArchivosReales(_ url: URL) -> Bool {
        if !esCarpeta(url) {
            return FileManager.default.fileExists(atPath: url.path)
        }
        // Igual que tieneArchivos: incompleta o pasada del
        // tope no es «sin archivos» (descartaba device/ y
        // rechazaba copias buenas); la revisión del árbol
        // entero es quien falla con aviso.
        var lecturaIncompleta = false
        let enumerador = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            })
        if enumerador == nil { lecturaIncompleta = true } // r122 (06-5)
        var examinados = 0
        while let hijo = enumerador?.nextObject() as? URL {
            examinados += 1
            if examinados > 100_000 { return true }
            if (try? hijo.resourceValues(
                forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return true
            }
        }
        return lecturaIncompleta
    }

    /// La carpeta viva de un usuario si ya existe:
    /// saves/<title ID>_user_<uid>. Solo para el primer
    /// usuario se acepta además la raíz saves/<title ID> antigua, de
    /// antes de separar por usuario y aún sin migrar al arrancar.
    private func carpetaVivaExistente(_ usuario: Usuario,
                                      trabajo: TrabajoPartidas) -> URL? {
        guard let propia = RutasJuego.saves(titleID: juegoID,
                                            usuarioID: usuario.id)
        else { return nil }
        // La viva como enlace (o saves/ o la raíz visible):
        // copiarla seguía el enlace y, apuntando a la raíz
        // visible, la copia se copiaba a sí misma dentro de
        // importadas/ hasta llenar el disco.
        let propiaValida = sinEnlaces(propia, niveles: 3)
        // r187 (06-3): esCarpeta(propia) (stat) se juzgaba
        // aquí y otra vez en el retorno final; una vez y
        // solo si propiaValida, mismo veredicto.
        let propiaEsCarpeta = propiaValida && esCarpeta(propia)
        if propiaEsCarpeta,
           tieneArchivos(propia, trabajo: trabajo) || FileManager.default.fileExists(
               atPath: propia.path + ".migracion-ok") {
            return propia
        }
        let esPrimero = trabajo.usuarios.first?.id == usuario.id
        if esPrimero,
           let raiz = RutasJuego.saves(titleID: juegoID),
           sinEnlaces(raiz, niveles: 3),
           esCarpeta(raiz), tieneArchivos(raiz, trabajo: trabajo) {
            return raiz
        }
        return propiaEsCarpeta ? propia : nil
    }

    /// Dónde se restaura: saves/<title ID>_user_<uid>, que es
    /// lo que el arranque monta para ese usuario.
    private func carpetaVivaDestino(_ usuario: Usuario) -> URL? {
        // Exigir una cuenta identificable antes de restaurar.
        guard Self.esNombreUsuario(usuario.id),
              let destino = RutasJuego.saves(
                titleID: juegoID, usuarioID: usuario.id),
              sinEnlaces(destino, niveles: 3) else { return nil }
        return destino
    }

    /// La de dispositivo, común a todos los usuarios
    /// (`<DM_SAVE>_device`, hle_fs.c): solo entra en la copia
    /// del primer usuario y solo se restaura para él, como
    /// SaveStore (la de otro usuario es solo su cuenta).
    private func carpetaDispositivo() -> URL? {
        guard let carpeta = RutasJuego.saves(titleID: juegoID).map({
            URL(fileURLWithPath: $0.path + "_device", isDirectory: true)
        }), sinEnlaces(carpeta, niveles: 3) else { return nil }
        return carpeta
    }

    private func esPrimero(_ usuario: Usuario,
                           trabajo: TrabajoPartidas) -> Bool {
        trabajo.usuarios.first?.id == usuario.id
    }

    /// Antes de registrar una importada: carpeta con archivos,
    /// archivo no vacío o zip legible y no vacío. Una vacía o
    /// ilegible registrada solo fallaba al restaurar.
    private func validarImportada(_ url: URL) throws {
        func fallo(_ texto: String) -> NSError {
            NSError(domain: "Partidas", code: 3, userInfo: [
                NSLocalizedDescriptionKey: texto])
        }
        // Ni enlace ni archivo especial (FIFO y demás): un
        // enlace se copiaba como enlace y la copia registrada
        // apuntaba fuera de importadas/ (al restaurar se
        // rechazaba, o peor, leía la partida viva u otra), y
        // copiar un FIFO bloquea la app para siempre.
        guard !Self.esEnlace(url) else {
            throw fallo("eso es un enlace simbólico, no una "
                        + "partida: elige la carpeta o archivo "
                        + "de verdad")
        }
        if esCarpeta(url) {
            // Archivos de verdad, no solo subcarpetas vacías,
            // y con presupuesto de entradas/bytes: una
            // carpeta de envoltorios sin nada se registraba
            // y solo fallaba al restaurar, y una enorme se
            // copiaba entera sin decir nada.
            let revision = try Self.revisarArbolPartida(url)
            guard revision.archivos > 0 else {
                throw fallo("esa carpeta está vacía: no es una partida")
            }
            return
        }
        // r189 (06-10): dos resourceValues seguidos sobre
        // el mismo archivo; uno con ambas claves, mismos
        // juicios y mismos avisos en el mismo orden.
        let valoresArchivo = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey])
        guard valoresArchivo?.isRegularFile == true else {
            throw fallo("eso no es un archivo de partida")
        }
        // r121 (06-6): tamaño nil no es 0 -- se decía «vacío»
        // de un archivo cuyo tamaño no se pudo leer, como
        // copiarAtomico ya distingue (r114 06-8).
        guard let tamano = valoresArchivo?.fileSize else {
            throw fallo("no se pudo leer el tamaño de ese "
                        + "archivo: no es una partida")
        }
        guard tamano > 0 else {
            throw fallo("ese archivo está vacío: no es una partida")
        }
        guard tamano <= 4 << 30 else {
            throw fallo("ese archivo pasa de 4 GiB: no es una partida")
        }
        if ModsYTrucosAplicados.esExtensionZip(url) {
            // Solo el directorio central, leído por trozos:
            // cargar y descomprimir un zip de gigas para
            // validarlo mataba la app en LiveContainer.
            guard tamano <= 512 << 20 else {
                throw fallo("ese zip pesa más de 512 MiB: "
                            + "impórtalo descomprimido como carpeta")
            }
            guard Self.zipConArchivos(url)
            else {
                throw fallo("ese zip no es una partida legible, está "
                            + "vacío o supera 512 MiB al descomprimir")
            }
        }
    }

    /// Claves APFS de los ancestros de una ruta, en orden,
    /// construidas por prefijo: unir y plegar cada prefijo
    /// entero era cuadrático en la profundidad (64 partes
    /// de 1 carácter: 63 claveAPFS sobre prefijos crecientes
    /// por entrada, y el central admite ~97.000 así; validar
    /// o restaurar ese zip congelaba la app, r64). Plegar
    /// por componente da la misma clave: «/» no compone ni
    /// cambia el plegado de lo que lo rodea (la sigma final
    /// ya la normaliza plegadoAPFS).
    /// Huellas de los ancestros y de la ruta
    /// entera, por componentes plegados como
    /// ancestrosClave (r95): las cadenas
    /// prefijo se retenían todas en
    /// rutasCarpeta —con un central de 16 MiB
    /// de nombres de 1 KiB y 64 componentes
    /// son ~1.000.000 de prefijos distintos,
    /// ~500 MB retenidos al validar, y otro
    /// tanto al restaurar—. La huella es el
    /// SHA-256 truncado a 64 bits de la misma
    /// clave por componentes: dos rutas
    /// distintas solo casan por colisión de
    /// ese truncado, y al restaurar el
    /// sistema de archivos sigue siendo el
    /// juez exacto al escribir en temporal.
    private static func huellasRutaClave(
        _ sinBarra: String
    ) -> (ancestros: [UInt64], ruta: UInt64) {
        // r174 (06-1): el split materializaba el array
        // de componentes por entrada del zip (100.000,
        // al validar y al restaurar) solo para
        // recorrerlos aquí; corte a corte sobre la
        // ruta ya juzgada, mismas huellas.
        var contexto = SHA256()
        var barra: UInt8 = 0x2F // r170 (06-5): sin Data por entrada
        var ancestros: [UInt64] = []
        ancestros.reserveCapacity(8)
        var resto = sinBarra[...]
        var i = 0
        while true {
            let corte = resto.firstIndex(of: "/")
            let parte = corte.map { resto[..<$0] }
                ?? resto[...]
            if i > 0 {
                withUnsafeBytes(of: &barra) {
                    contexto.update(bufferPointer: $0)
                }
            }
            // r158 (06-5): la clave plegada se copiaba a
            // Data por componente y entrada del zip
            // (100.000 x hasta 64); update por puntero
            // sobre sus bytes, como r154 (06-9).
            var clave = ModKits.claveAPFS(String(parte))
            clave.withUTF8 { bytes in
                contexto.update(
                    bufferPointer: UnsafeRawBufferPointer(bytes))
            }
            var copia = contexto
            var huella: UInt64 = 0
            for byte in copia.finalize().prefix(8) {
                huella = huella << 8 | UInt64(byte)
            }
            guard let corte else {
                return (ancestros, huella)
            }
            ancestros.append(huella)
            resto = resto[resto.index(after: corte)...]
            i += 1
        }
    }

    /// ¿El zip trae algún archivo? Lee la cola (fin del
    /// directorio) y el directorio central con topes, sin
    /// cargar el zip ni descomprimir nada.
    static func zipConArchivos(_ url: URL) -> Bool {
        guard let lector = ModKits.lectorRegular(url),
              let tamano = try? lector.seekToEnd(), tamano >= 22
        else { return false }
        defer { try? lector.close() }
        // Data tal cual (r95), como en ModKits:
        // el central de hasta 16 MiB se
        // duplicaba a [UInt8] al validar.
        func leer(_ desde: UInt64, _ cuanto: Int) -> Data? {
            guard cuanto >= 0, cuanto <= 16 << 20,
                  (try? lector.seek(toOffset: desde)) != nil,
                  let datos = try? lector.read(upToCount: cuanto),
                  datos.count == cuanto else { return nil }
            return datos
        }
        // r200 (06-3): b.startIndex se pedia dos/
        // cuatro veces por u16/u32 del zip juzgado.
        func u16(_ b: Data, _ en: Int) -> Int {
            let inicio = b.startIndex + en
            return Int(b[inicio])
                | Int(b[inicio + 1]) << 8
        }
        func u32(_ b: Data, _ en: Int) -> Int {
            let inicio = b.startIndex + en
            return Int(b[inicio])
                | Int(b[inicio + 1]) << 8
                | Int(b[inicio + 2]) << 16
                | Int(b[inicio + 3]) << 24
        }
        let cola = Int(min(tamano, UInt64(22 + 65535)))
        guard let fin = leer(tamano - UInt64(cola), cola) else {
            return false
        }
        var eocd: Int?
        var cursor = cola - 22
        while cursor >= 0 {
            // El fin de verdad cierra el archivo: una firma
            // dentro del comentario del zip no es el fin y
            // sus campos basura rechazaban un zip válido.
            if u32(fin, cursor) == 0x0605_4B50,
               cursor + 22 + u16(fin, cursor + 20) == cola {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd else { return false }
        let entradas = u16(fin, eocd + 10)
        let centralBytes = u32(fin, eocd + 12)
        let centralEn = u32(fin, eocd + 16)
        guard entradas > 0, entradas <= 100_000,
              centralBytes <= 16 << 20,
              UInt64(centralEn + centralBytes) <= tamano,
              let central = leer(UInt64(centralEn), centralBytes)
        else { return false }
        var en = 0
        var archivos = 0
        var vistas: Set<String> = []
        var rutasArchivo: Set<UInt64> = []
        var rutasCarpeta: Set<UInt64> = []
        // Para cotejar después con las cabeceras locales, que
        // son las que restaurar sigue: un central que declara
        // una cosa y unas locales que traen otra se registraba
        // como partida válida y solo fallaba (o traía otra
        // cosa) al restaurar.
        var totalDescomprimido = 0
        var centrales: [(nombre: String, banderas: Int,
                          metodo: Int, crc: Int, comprimido: Int,
                          descomprimido: Int,
                          desplazamiento: Int)] = []
        // r136 (06-2): un registro central ocupa al menos 46
        // bytes; la reserva acotada por el central real evita
        // duplicar hasta 100.000 tuplas y conjuntos al crecer.
        let reservaCentral = min(entradas,
                                 centralBytes / 46 + 1)
        // r178 (06-5): cuatro reservas de hasta 100.000
        // antes de validar la primera entrada (rutasArchivo
        // y rutasCarpeta son subconjuntos disjuntos); acotadas.
        let reservaInicial = min(reservaCentral, 8192)
        centrales.reserveCapacity(reservaInicial)
        vistas.reserveCapacity(reservaInicial)
        rutasArchivo.reserveCapacity(reservaInicial)
        rutasCarpeta.reserveCapacity(reservaInicial)
        // r204 (06-1): central.count/startIndex se
        // releian en las guardas y el corte del nombre
        // por entrada del zip (100.000); una vez.
        let cuentaCentral = central.count
        let inicioCentral = central.startIndex
        for _ in 0..<entradas {
            // r203 (06-1): en + 46 y el inicio del
            // nombre se recalculaban en las guardas
            // y los dos extremos del corte, por
            // entrada del zip (100.000); una vez.
            let trasCentral = en + 46
            guard trasCentral <= cuentaCentral, // r204 (06-1)
                  u32(central, en) == 0x0201_4B50 else { return false }
            // r187 (06-1): método/banderas/comprimido/
            // descomprimido se releían de los bytes hasta
            // cinco/cuatro veces por entrada (100.000);
            // una vez tras la cota de 46, mismos juicios.
            let metodoCentral = u16(central, en + 10)
            let banderasCentral = u16(central, en + 8)
            let comprimidoCentral = u32(central, en + 20)
            let descomprimidoCentral = u32(central, en + 24)
            let nombreLargo = u16(central, en + 28)
            let extraLargo = u16(central, en + 30)
            let comentarioLargo = u16(central, en + 32)
            let inicioNombreCentral =
                inicioCentral + trasCentral // r203 (06-1), r204 (06-1)
            guard trasCentral + nombreLargo <= cuentaCentral,
                  // Método que el lector no lee (solo stored
                  // y deflate) o entrada cifrada: se
                  // registraba como partida válida y solo
                  // fallaba al restaurar. Y nombre que no es
                  // UTF-8: al restaurar salía con caracteres
                  // de reemplazo, otro archivo para el juego.
                  (metodoCentral == 0 || metodoCentral == 8), // r170 (06-4): sin array por entrada
                  banderasCentral & 0x01 == 0,
                  let nombre = String(
                      bytes: central[
                          inicioNombreCentral
                          ..<(inicioNombreCentral
                              + nombreLargo)],
                      encoding: .utf8)
            else { return false }
            // Las mismas rutas que restaurar rechaza: un zip
            // con «../» o duplicadas se registraba como
            // partida y solo fallaba al restaurarla.
            // r125 (06-3): dropLast() por grafemas se llevaba
            // «a\u{200D}/» entero y una carpeta válida se
            // rechazaba; la barra es un byte ASCII.
            // r160 (06-8): hasSuffix("/") se pedía tres/cuatro
            // veces por entrada zip (100.000, gemelos de
            // validar y extraer); el último byte manda
            // (la barra ASCII no es parte de un multibyte).
            let esDirectorio = nombre.utf8.last == 0x2F
            let sinBarra = esDirectorio
                ? String(decoding: nombre.utf8.dropLast(),
                         as: UTF8.self) : nombre
            // r154 (06-1): el split materializaba los componentes
            // antes de la cota de 1.024 bytes (un nombre de
            // 64 KiB se partía entero para rechazarse) y tres
            // pasadas más re-recorrían partes y escalares por
            // entrada. Una pasada por bytes con los mismos
            // veredictos (componentes de sinBarra sin vacíos
            // ni «.»/«..», <=64 y <=255, sin barra inicial ni
            // invertida, controles U+0000-001F/U+007F-009F por
            // su UTF-8); el split solo queda para la ruta ya
            // válida que huellasRutaClave necesita.
            let rutaValida: Bool = {
                if Self.esLetraUnidad(nombre) { return false }
                var total = esDirectorio ? 1 : 0
                var componentes = 1
                var largo = 0
                var puntos = 0
                var anterior: UInt8 = 0
                for byte in sinBarra.utf8 {
                    total += 1
                    if total > 1024 { return false }
                    if byte < 0x20 || byte == 0x7F || byte == 0x5C
                        || (anterior == 0xC2
                            && (0x80...0x9F).contains(byte)) {
                        return false
                    }
                    if byte == 0x2F {
                        if largo == 0 || largo > 255
                            || (largo <= 2 && puntos == largo) {
                            return false
                        }
                        componentes += 1
                        if componentes > 64 { return false }
                        largo = 0
                        puntos = 0
                    } else {
                        largo += 1
                        if byte == 0x2E { puntos += 1 }
                    }
                    anterior = byte
                }
                return largo > 0 && largo <= 255
                    && !(largo <= 2 && puntos == largo)
            }()
            guard rutaValida else { return false }
            // Conflicto archivo/carpeta y carpeta con
            // datos, como al restaurar: «a» + «a/b» (también
            // por caja o forma Unicode) y «a/» con bytes se
            // registraban válidos y solo fallaban después.
            // La clave, una vez: se plegaba dos veces por
            // entrada (vistas y claveRuta, r64).
            let claveRuta = ModKits.claveAPFS(sinBarra)
            guard vistas.insert(claveRuta).inserted
            else { return false }
            let huellas = huellasRutaClave(sinBarra) // r174 (06-1)
            guard !huellas.ancestros.contains(where: {
                      rutasArchivo.contains($0) }),
                  esDirectorio
                      || !rutasCarpeta.contains(huellas.ruta),
                  !esDirectorio || descomprimidoCentral == 0
            else { return false }
            // Atributos externos Unix (r114, 06-9): una
            // entrada enlace/FIFO/especial se registraba como
            // archivo y al restaurar salía como archivo con
            // el destino del enlace por contenido, no la
            // partida; y una carpeta con bytes comprimidos
            // (descomprimido 0 ya se juzgaba) igual. Solo
            // cuando el creador es Unix (byte alto de
            // «version made by» = 3) el modo significa algo.
            if central[central.startIndex + en + 5] == 3 {
                let modo = u32(central, en + 38) >> 16
                let tipo = modo & 0o170000
                guard tipo == 0 || tipo == 0o100000
                          || tipo == 0o040000,
                      tipo == 0
                          || (tipo == 0o040000) == esDirectorio
                else { return false }
            }
            guard !esDirectorio
                      || comprimidoCentral == 0
            else { return false }
            rutasCarpeta.formUnion(huellas.ancestros)
            if esDirectorio {
                rutasCarpeta.insert(huellas.ruta)
            } else {
                rutasArchivo.insert(huellas.ruta)
            }
            // Como al restaurar (r110, 06-5): almacenado con
            // tamaños distintos y entrada de otro disco se
            // registraban válidos y solo fallaban al
            // restaurarlos (extraerEnFlujo los rechaza).
            guard u16(central, en + 34) == 0,
                  metodoCentral != 0
                      || comprimidoCentral
                          == descomprimidoCentral,
                  // Deflate sin bytes (r111, 06-4): ni el
                  // flujo vacío cabe en menos de 2, y se
                  // registraba válido para fallar al
                  // restaurar inflándolo.
                  metodoCentral != 8
                      || comprimidoCentral >= 2
            else { return false }
            totalDescomprimido += descomprimidoCentral
            guard totalDescomprimido <= 512 << 20 else { return false }
            if !esDirectorio { archivos += 1 }
            centrales.append((nombre, banderasCentral,
                              metodoCentral,
                              u32(central, en + 16),
                              comprimidoCentral,
                              descomprimidoCentral,
                              u32(central, en + 42)))
            en += 46 + nombreLargo + extraLargo + comentarioLargo
        }
        guard archivos > 0, en == centralBytes,
              u16(fin, eocd + 4) == 0, u16(fin, eocd + 6) == 0,
              u16(fin, eocd + 8) == entradas,
              // Sin registros ZIP64 entre el central y el fin:
              // el lector no los lee y restaurar lo rechazaría.
              UInt64(centralEn + centralBytes)
                  == tamano - UInt64(cola) + UInt64(eocd)
        else { return false }
        var cursorLocal = 0 // r170 (06-4)
        // En sitio, sin copia ordenada (r95):
        // hasta 100.000 tuplas con su nombre.
        // r170 (06-4): el directorio central ya viene en orden
        // de desplazamiento en un zip normal; sort era
        // O(n log n) sobre hasta 100.000 entradas igual.
        var yaOrdenadas = true
        for i in centrales.indices.dropFirst()
        where centrales[i].desplazamiento
            < centrales[i - 1].desplazamiento {
            yaOrdenadas = false
            break
        }
        if !yaOrdenadas {
            centrales.sort {
                $0.desplazamiento < $1.desplazamiento
            }
        }
        for central in centrales {
            // r202 (06-1): cursorLocal + 30 se calculaba
            // en la guarda, el inicio de datos y la
            // lectura del nombre, por entrada del zip
            // (100.000); una vez, misma cabecera.
            let trasCabecera = cursorLocal + 30
            guard cursorLocal == central.desplazamiento,
                  trasCabecera <= centralEn,
                  let cabecera = leer(UInt64(cursorLocal), 30)
            else { return false }
            // r187 (06-2): las banderas locales se releían
            // dos veces por entrada (100.000); una vez tras
            // leer la cabecera, mismos juicios y orden.
            let banderasLocales = u16(cabecera, 6)
            guard u32(cabecera, 0) == 0x0403_4B50,
                  (banderasLocales & 0x08)
                      == (central.banderas & 0x08),
                  banderasLocales & 0x01 == 0,
                  u16(cabecera, 8) == central.metodo
            else { return false }
            let nombreLargo = u16(cabecera, 26)
            let extraLargo = u16(cabecera, 28)
            let inicioDatos = trasCabecera + nombreLargo + extraLargo // r202 (06-1)
            // Largo primero (r95): un nombre
            // local de 64 KiB se leía y copiaba
            // entero por entrada para compararlo
            // con uno central de ≤1.024 bytes.
            guard inicioDatos <= centralEn,
                  nombreLargo
                      == central.nombre.utf8.count,
                  let nombreLocal = leer(
                      UInt64(trasCabecera), nombreLargo), // r202 (06-1)
                  nombreLocal.elementsEqual(
                      central.nombre.utf8)
            else { return false }
            // r199 (06-1): crc/comprimido/descomprimido
            // centrales en cabecera, cursor y
            // descriptor, por entrada del zip.
            let crcCentral = central.crc
            let comprimidoCentral = central.comprimido
            let descomprimidoCentral = central.descomprimido
            // r204 (06-2): central.banderas se releia
            // en los dos juicios de descriptor por
            // entrada del zip; una vez.
            let banderasLocal = central.banderas
            if banderasLocal & 0x08 == 0 {
                guard u32(cabecera, 14) == crcCentral,
                      u32(cabecera, 18) == comprimidoCentral,
                      u32(cabecera, 22) == descomprimidoCentral
                else { return false }
            }
            cursorLocal = inicioDatos + comprimidoCentral
            guard cursorLocal <= centralEn else { return false }
            if banderasLocal & 0x08 != 0 { // r204 (06-2)
                if cursorLocal + 4 <= centralEn,
                   let firma = leer(UInt64(cursorLocal), 4),
                   u32(firma, 0) == 0x0807_4B50 {
                    cursorLocal += 4
                }
                guard cursorLocal + 12 <= centralEn,
                      let descriptor = leer(UInt64(cursorLocal), 12),
                      u32(descriptor, 0) == crcCentral,
                      u32(descriptor, 4) == comprimidoCentral,
                      u32(descriptor, 8) == descomprimidoCentral
                else { return false }
                cursorLocal += 12
            }
        }
        return cursorLocal == centralEn
    }

    /// Borra la copia guardada en importadas/ y su registro.
    /// Si el archivo ya no está, el registro se va igual y se
    /// dice; el original del jugador nunca se toca.
    private func borrarCopia(_ copia: CopiaPartida) {
        ejecutarOperacion { vista, trabajo in
            vista.borrarCopia(copia, trabajo: &trabajo)
        }
    }

    private func borrarCopia(_ copia: CopiaPartida,
                             trabajo: inout TrabajoPartidas)
        -> String {
        var borrado = false
        var manifiestoQueda = false
        // r220 (06-1): si retirar el archivo (o su manifiesto)
        // fallaba, el registro se borraba igual y ya no había
        // desde dónde reintentar: el archivo quedaba huérfano
        // en importadas/ para siempre. Con un fallo reintentable
        // el registro se queda y borrar se repite entero.
        var reintentable = false
        if let fuente = localizar(copia, trabajo: &trabajo) {
            // Las dos carpetas donde una copia vive de verdad:
            // la de hoy y la vieja dentro de saves/<title ID>/.
            // Solo se miraba la de hoy: una copia vieja se
            // localizaba y se restauraba, pero al borrarla el
            // prefijo no casaba, el archivo quedaba huérfano
            // dentro de la zona viva y el aviso decía que ya
            // no estaba.
            var carpetas: [URL] = []
            carpetas.reserveCapacity(2) // r140 (06-1): hoy y la vieja
            // r199 (06-2): usuario de la copia tres
            // veces (carpeta, juicio y ruta vieja).
            let usuarioCopia = copia.usuarioID
            if let carpeta = carpetaImportadas(
                usuarioID: usuarioCopia) {
                carpetas.append(carpeta)
            }
            if Self.componenteSeguro(juegoID),
               Self.componenteSeguro(usuarioCopia),
               let saves = RutasJuego.saves(titleID: juegoID) {
                carpetas.append(saves
                    .appendingPathComponent("importadas",
                                            isDirectory: true)
                    .appendingPathComponent(usuarioCopia,
                                            isDirectory: true))
            }
            // Resuelto, no solo estandarizado: un enlace
            // simbólico en importadas/ apuntando a saves/
            // pasaba el prefijo léxico y borrar la copia
            // borraba la partida viva.
            let fuenteResuelta = fuente.resolvingSymlinksInPath()
                .standardizedFileURL.path
            // O la ruta de esta copia con el id de antes
            // de migrar (importadas/SINID-…/<usuario>/…):
            // se localizaba y restauraba por el marcador,
            // pero al borrarla el prefijo de hoy no casaba
            // y el archivo quedaba huérfano diciendo que
            // ya no estaba.
            // Otro registro de este juego y usuario con el
            // mismo archivo (datos viejos duplicados): el
            // archivo es también suyo y borrarlo dejaba
            // ese registro apuntando a nada, sin forma de
            // restaurarlo. Se va solo este registro.
            // Contando, no «otra distinta»: dos registros
            // viejos idénticos en todo son gemelos, el
            // «otra != copia» no veía al segundo, el
            // archivo se borraba y ese registro quedaba
            // apuntando a nada (hueco de r41). Una sola
            // coincidencia solo es esta copia si ella
            // sigue en la lista; si ya no está, la que
            // coincide es de otro registro y se protege.
            // Clave de esta copia una vez y resumida
            // (r91): se plegaba su nombreArchivo
            // —posible de megas— por cada registro.
            let claveCopia = copia.nombreArchivo.map(
                ModKits.claveAPFSResumida)
            // r142 (06-2): contar y saber si esta copia
            // sigue en la lista en la misma pasada, sin
            // copiar las coincidentes (filter) ni
            // reescanear con contains; con dos
            // coincidencias ya es compartida y se corta.
            var coincidencias = 0
            var presente = false
            // r204 (06-3): copia.bookmark se releia por
            // copia comparada (hasta 10.000) y
            // otra.bookmark dos veces en su juicio.
            let bookmarkCopia = copia.bookmark
            for otra in trabajo.copias {
                // r150 (06-4): id primero, como en aplicar: el ==
                // entero comparaba el bookmark contra cada copia.
                if otra.id == copia.id, otra == copia {
                    presente = true
                }
                let bookmarkOtra = otra.bookmark // r204 (06-3)
                guard otra.juegoID == copia.juegoID,
                      otra.usuarioID == copia.usuarioID,
                      // Precompuesto: dos registros que
                      // solo difieren en la forma Unicode
                      // del nombre comparten archivo en
                      // APFS; sin esto, borrar uno
                      // borraba el archivo del otro.
                      // r197 (06-6): sin nombreArchivo en
                      // esta copia la clave de cada otra
                      // (hasta 10.000) se plegaba igual
                      // para compararla con nil.
                      (claveCopia != nil
                       && otra.nombreArchivo.map(
                           ModKits.claveAPFSResumida)
                          == claveCopia)
                      || (bookmarkOtra != nil
                          && bookmarkOtra
                              == bookmarkCopia) // r204 (06-3)
                else { continue }
                coincidencias += 1
                if coincidencias > 1 { break }
            }
            let compartida = coincidencias > 1
                || (coincidencias == 1 && !presente)
            if !compartida,
               esRutaCopiaPropia(fuente, copia: copia)
                || carpetas.contains(where: {
                fuenteResuelta.hasPrefix(
                    $0.resolvingSymlinksInPath()
                        .standardizedFileURL.path + "/")
            }) {
                borrado = (try? FileManager.default.removeItem(
                    at: fuente)) != nil
                if !borrado,
                   FileManager.default.fileExists(
                       atPath: fuente.path)
                       || Self.esEnlace(fuente) {
                    reintentable = true // r220 (06-1)
                }
            }
            // Su manifiesto hermano se va con ella
            // (r104, 06-1): huérfano en importadas/
            // ocupaba el nombre de la siguiente copia
            // y parecía el par de una copia que ya no
            // está. Solo si la carpeta se borró de
            // verdad —compartida, el manifiesto es
            // también del otro registro— y solo el
            // archivo o el enlace con ese nombre: una
            // carpeta «.manifest.tsv» no se borra
            // recursiva.
            if borrado, esCopiaPropia(copia) {
                let manifiesto = manifiestoHermano(
                    de: fuente)
                // r188 (06-4): esEnlace(manifiesto) (lstat) en
                // la condicion y otra vez dentro; perezoso
                // cacheado, mismo veredicto.
                var manifiestoEsEnlace: Bool?
                func esEnlaceManifiesto() -> Bool {
                    if let manifiestoEsEnlace {
                        return manifiestoEsEnlace
                    }
                    let valor = Self.esEnlace(manifiesto)
                    manifiestoEsEnlace = valor
                    return valor
                }
                if FileManager.default.fileExists(
                       atPath: manifiesto.path)
                    || esEnlaceManifiesto() {
                    if esCarpeta(manifiesto),
                       !esEnlaceManifiesto() {
                        manifiestoQueda = true
                    } else if (try? FileManager.default
                                   .removeItem(
                                       at: manifiesto))
                                  == nil {
                        manifiestoQueda = true
                        // r220 (06-1): archivo/enlace que no se
                        // pudo retirar (una carpeta con ese
                        // nombre no se reintenta: se quita en
                        // Archivos y el registro se va como
                        // antes). El reintento entra por la
                        // rama del huérfano y lo retira.
                        reintentable = true
                    }
                }
            }
        } else if esCopiaPropia(copia),
                  let nombreArchivo = copia.nombreArchivo,
                  Self.componenteSeguro(nombreArchivo),
                  let carpeta = carpetaImportadas(
                      usuarioID: copia.usuarioID) {
            // r206 (06-2): borrado cortado tras retirar la
            // carpeta y antes del manifiesto/registro: al
            // relanzar el registro seguía, la carpeta ya no
            // se localizaba y volver a borrar no retiraba
            // el manifiesto huérfano, que ocupaba el nombre
            // de la siguiente copia para siempre. Si la
            // carpeta esperada no está y ningún otro
            // registro comparte el nombre, su manifiesto
            // hermano se retira aquí (solo archivo o
            // enlace, como arriba).
            let claveNombre = ModKits.claveAPFSResumida(
                nombreArchivo)
            var coincidencias = 0
            var presente = false
            for otra in trabajo.copias
            where otra.juegoID == copia.juegoID
                && otra.usuarioID == copia.usuarioID {
                if otra == copia { presente = true }
                if otra.nombreArchivo.map(
                       ModKits.claveAPFSResumida)
                    == claveNombre {
                    coincidencias += 1
                }
            }
            let compartida = coincidencias > 1
                || (coincidencias == 1 && !presente)
            let esperada = carpeta.appendingPathComponent(
                nombreArchivo)
            if !compartida,
               !FileManager.default.fileExists(
                   atPath: esperada.path),
               !Self.esEnlace(esperada) {
                let manifiesto = manifiestoHermano(
                    de: esperada)
                if (FileManager.default.fileExists(
                        atPath: manifiesto.path)
                    || Self.esEnlace(manifiesto)),
                   !esCarpeta(manifiesto)
                       || Self.esEnlace(manifiesto) {
                    borrado = (try? FileManager.default
                        .removeItem(at: manifiesto)) != nil
                    manifiestoQueda = !borrado
                    if manifiestoQueda { reintentable = true } // r220 (06-1)
                }
            }
        }
        if reintentable {
            return borrado
                ? "La copia se borró de importadas/, pero su "
                    + "manifiesto no se pudo borrar: sigue en "
                    + "la lista para reintentar el borrado."
                : "No se pudo borrar «"
                    + textoSeguroAcotado(copia.nombre, maximo: 128)
                    + "» de importadas/: sigue en la lista, "
                    + "vuelve a intentarlo."
        }
        // Una sola fila: con un id repetido en datos
        // viejos, removeAll borraba también el registro
        // de la otra copia y su archivo quedaba huérfano
        // sin forma de restaurarla desde la lista.
        // r189 (06-1): firstIndex(of:) comparaba la fila
        // entera (bookmark incluido) contra las hasta
        // 10.000 copias y, sin exacto, la reserva las
        // reescaneaba; una pasada con el id primero, como
        // en aplicar. El primer exacto manda sobre la
        // primera reserva, igual que antes.
        var indiceExacto: Int?
        var indiceReserva: Int?
        for (i, otra) in trabajo.copias.enumerated()
        where otra.id == copia.id {
            if otra == copia {
                indiceExacto = i
                break
            }
            if indiceReserva == nil,
               otra.juegoID == copia.juegoID,
               otra.usuarioID == copia.usuarioID {
                indiceReserva = i
            }
        }
        if let indice = indiceExacto ?? indiceReserva {
            trabajo.copias.remove(at: indice)
        }
        trabajo.borrada = copia
        return borrado
            ? "Copia borrada de importadas/ y de la lista."
                + (manifiestoQueda
                   ? " Su manifiesto no se pudo borrar y "
                       + "queda en importadas/."
                   : "")
            : "Registro borrado. El archivo se queda en "
                + "importadas/ (lo comparte otra copia de la "
                + "lista, ya no estaba o no se pudo borrar)."
    }

    private func destinoLibre(en carpeta: URL, nombre: String,
                              desde: Int = 2) throws -> URL {
        try destinoLibreNumero(en: carpeta, nombre: nombre,
                               desde: desde).url
    }

    // r170 (06-6): destinoLibreConManifiesto probaba desde
    // n=2,3,4... y cada llamada reescaneaba los sufijos
    // ocupados hasta el mismo candidato: cuadrático en stat
    // con el manifiesto ocupado. Devolver el número probado
    // permite seguir desde el siguiente, mismo destino.
    private func destinoLibreNumero(
        en carpeta: URL, nombre: String,
        desde: Int = 2) throws -> (url: URL, numero: Int?) {
        // Un enlace roto también ocupa el nombre:
        // fileExists lo sigue y lo daba por libre, y el
        // moveItem de la copia fallaba entero (r62).
        func ocupado(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
                || Self.esEnlace(url)
        }
        var candidato = carpeta.appendingPathComponent(nombre)
        // r125 (06-4): con `desde` se buscan sufijos desde ahí;
        // el nombre a secas ya se probó (su manifiesto estaba
        // ocupado) y devolverlo otra vez giraba el bucle.
        if desde <= 2 {
            guard ocupado(candidato) else {
                return (candidato, 1)
            }
        }
        let base = (nombre as NSString).deletingPathExtension
        let ext = (nombre as NSString).pathExtension
        // El sufijo tiene que caber en los 255 bytes del
        // componente: importar otra vez un archivo con el
        // nombre al límite construía un destino imposible
        // y la copia fallaba entera. Se recorta la base
        // por escalares, sin partir un carácter.
        func conSufijo(_ sufijo: String) -> URL {
            // Una extensión que ya ocupa casi todo el
            // componente no deja sitio al sufijo: se queda
            // el sufijo, que es lo que distingue la copia.
            // r167 (06-6): cola copiaba la extensión
            // entera (un nombre guardado de megas) por
            // candidato para juzgar >240 y su count se
            // pagaba dos veces. La extensión se mide
            // acotada y la cola solo se construye si
            // cabe; mismo veredicto y mismos bytes.
            let bytesSufijo = sufijo.utf8.count
            let bytesExt = ext.utf8.prefix(241).count
            let bytesColaEntera = bytesSufijo
                + (ext.isEmpty ? 0 : 1 + bytesExt)
            let cola = bytesColaEntera > 240
                ? sufijo
                : sufijo + (ext.isEmpty ? "" : ".\(ext)")
            let bytesCola = bytesColaEntera > 240
                ? bytesSufijo : bytesColaEntera
            var recortada = ""
            var bytes = 0
            for escalar in base.unicodeScalars {
                // r200 (06-4): escalar.value se releia
                // en los tres cortes por escalar.
                let valorEscalar = escalar.value
                let n = valorEscalar < 0x80 ? 1
                    : valorEscalar < 0x800 ? 2
                    : valorEscalar < 0x10000 ? 3 : 4
                if bytes + n + bytesCola > 255 { break }
                recortada.unicodeScalars.append(escalar)
                bytes += n
            }
            if recortada.isEmpty { recortada = "copia" }
            return carpeta.appendingPathComponent(recortada + cola)
        }
        var n = max(2, desde)
        // Con miles de copias del mismo nombre, probar
        // desde el 2 en cada importación era miles de
        // stat por archivo; pasado esto, un sufijo único.
        while n <= 1000 {
            candidato = conSufijo(" (\(n))")
            if !ocupado(candidato) {
                return (candidato, n)
            }
            n += 1
        }
        // El sufijo único también se comprueba: una colisión
        // plantada con ese nombre perdía la copia entera.
        for _ in 0..<100 {
            candidato = conSufijo(" (\(UUID().uuidString.prefix(8)))")
            if !ocupado(candidato) {
                return (candidato, nil)
            }
        }
        // r115 (06-8): el último candidato también se
        // comprueba; antes volvía sin pasar por ocupado y una
        // colisión (o el truncado a 255 bytes haciendo
        // coincidir dos UUID) hacía fallar el moveItem de la
        // copia entera. Si ni con UUID entero hay sitio, se
        // falla aquí, antes de copiar, con el motivo.
        for _ in 0..<100 {
            candidato = conSufijo(" (\(UUID().uuidString))")
            if !ocupado(candidato) {
                return (candidato, nil)
            }
        }
        throw NSError(domain: "Partidas", code: 14, userInfo: [
            NSLocalizedDescriptionKey:
                "no hay un nombre libre para esa copia en "
                + textoSeguroAcotado(carpeta.lastPathComponent,
                                     maximo: 128)]) // r121 (06-1)
    }

    /// Espacio libre antes de materializar bytes nuevos en
    /// `carpeta`: importar una partida de hasta 4 GiB (o
    /// descomprimir su zip al restaurar) llenaba el disco a
    /// mitad de copia. Sin dato del sistema no se bloquea.
    /// Si el origen ya vive en el mismo volumen APFS, la
    /// copia clona y no se exige el tamaño entero otra
    /// vez; mismo volumen sin APFS no clona (r102,
    /// sospecha 06-8: un proveedor de archivos o el
    /// contenedor anfitrión podían llenar el disco a
    /// mitad pese al preflight) y se exige como siempre,
    /// con el mismo aviso.
    private func comprobarEspacio(bytes: Int, entradas: Int = 0,
                                  en carpeta: URL,
                                  origen: URL? = nil) throws {
        // r251 (06-2): el total de contenido no es el
        // total en disco: hasta 100.000 entradas
        // pequeñas ocupan su bloque/metadatos además de sus
        // bytes y el margen fijo de 16 MiB pasaba el
        // preflight para llenar el disco a mitad, como
        // ya cuentan el companion (r110) y la nube
        // (save_sync: total + 16 MiB + entradas*4096).
        let bytesMetadatos = Int64(entradas) * 4096
        var ancestro = carpeta
        // r190 (06-7): pathComponents materializaba el
        // array entero por ancestro examinado; la cuenta
        // baja de uno en uno, mismo ancestro elegido.
        var componentes = ancestro.pathComponents.count
        while componentes > 1,
              !FileManager.default.fileExists(
                atPath: ancestro.path) {
            ancestro = ancestro.deletingLastPathComponent()
            componentes -= 1
        }
        if let origen,
           let volumenOrigen = (try? origen.resourceValues(
               forKeys: [.volumeIdentifierKey]))?.volumeIdentifier,
           let volumenDestino = (try? ancestro.resourceValues(
               forKeys: [.volumeIdentifierKey]))?.volumeIdentifier,
           volumenOrigen.isEqual(volumenDestino),
           Self.esVolumenAPFS(ancestro) {
            // r116 (06-5, sospecha): mismo volumen APFS no
            // garantiza clon (proveedor de archivos, placeholder
            // materializándose, contenido que se expande): no se
            // exige el tamaño entero, pero sí el margen que el
            // resto del preflight deja, para no llenar el disco
            // a mitad de una copia que no clone. Sin dato del
            // sistema no se bloquea, como abajo.
            if let libre = (try? ancestro.resourceValues(
                    forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage,
               libre < bytesMetadatos + (16 << 20) { // r251 (06-2)
                throw NSError(domain: "Partidas", code: 12, userInfo: [
                    NSLocalizedDescriptionKey:
                        "no hay espacio libre para esa partida; "
                        + "libera espacio y vuelve a intentarlo"])
            }
            return
        }
        if let libre = (try? ancestro.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage,
           libre < Int64(bytes) + bytesMetadatos + (16 << 20) { // r251 (06-2)
            throw NSError(domain: "Partidas", code: 12, userInfo: [
                NSLocalizedDescriptionKey:
                    "no hay espacio libre para esa partida "
                    + "(necesita unos \(numeroEspanol(Int((Int64(bytes) + bytesMetadatos) / (1 << 20)))) MiB); " // r251 (06-2)
                    + "libera espacio y vuelve a intentarlo"])
        }
    }

    /// ¿El volumen de `url` es APFS (donde copiar clona)?
    /// statfs f_fstypename; si el sistema no lo dice, no
    /// se supone clon y comprobarEspacio exige espacio.
    private static func esVolumenAPFS(_ url: URL) -> Bool {
        var info = Darwin.statfs()
        guard Darwin.statfs(url.path, &info) == 0 else { return false }
        let bytes = withUnsafeBytes(of: info.f_fstypename) {
            Array($0)
        }
        let nombre = String(
            decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        return nombre == "apfs"
    }

    /// Copia a un escenificado «.parcial-<uuid>» en la misma
    /// carpeta y renombra al destino libre solo al completar:
    /// un corte o un disco lleno no deja una copia a medias
    /// con nombre bueno que luego se restaura como entera.
    /// Devuelve el destino y los bytes revisados del
    /// origen: el tamaño registrado salía de re-enumerar
    /// la copia entera otra vez (hasta 100.000 archivos)
    /// solo para enseñarlo en la lista.
    private func copiarAtomico(_ origen: URL, en carpeta: URL,
                               nombre: String) throws
        -> (destino: URL, bytes: Int) {
        // «/», «..» o vacío como nombre (elegir la raíz en
        // el selector) escribía fuera de la carpeta o
        // encima de ella al renombrar el parcial.
        guard Self.componenteSeguro(nombre) else {
            throw NSError(domain: "Partidas", code: 8, userInfo: [
                NSLocalizedDescriptionKey:
                    "ese nombre no se puede guardar como copia"])
        }
        // El origen tampoco puede ser enlace ni especial,
        // venga de donde venga (importar, copiar a otro
        // usuario): copiar el enlace dejaba la copia
        // apuntando a la viva o fuera, y un FIFO bloquea.
        // r185 (06-7): esCarpeta(origen) tres veces seguidas
        // (fileExists+path por llamada) antes de copiar; una
        // vez, mismo juicio (las de despues de copiar quedan).
        let origenEsCarpeta = esCarpeta(origen)
        guard !Self.esEnlace(origen),
              origenEsCarpeta
                  || (try? origen.resourceValues(
                      forKeys: [.isRegularFileKey]))?
                      .isRegularFile == true else {
            throw NSError(domain: "Partidas", code: 10, userInfo: [
                NSLocalizedDescriptionKey:
                    "eso es un enlace o un archivo especial: "
                    + "no se copia como partida"])
        }
        // El propio contenedor de importadas/ se puede elegir en
        // Archivos. No iniciar una copia recursiva dentro del origen.
        if origenEsCarpeta {
            let base = origen.resolvingSymlinksInPath().standardizedFileURL.path
            let salida = carpeta.resolvingSymlinksInPath().standardizedFileURL.path
            if salida == base || salida.hasPrefix(base + "/") {
                throw NSError(domain: "Partidas", code: 10, userInfo: [
                    NSLocalizedDescriptionKey:
                        "elige la partida, no una carpeta que contenga "
                        + "el destino de la copia"])
            }
        }
        // Y dentro de la carpeta tampoco: copiar a otro
        // usuario solo miraba la raíz y copyItem se llevaba
        // el enlace interior tal cual (la copia nueva
        // apuntaba fuera) o se colgaba con un FIFO.
        let bytesOrigen: Int
        var entradasOrigen = 1 // r251 (06-2)
        if origenEsCarpeta {
            let revisionOrigen =
                try Self.revisarArbolPartida(origen)
            bytesOrigen = revisionOrigen.bytes
            entradasOrigen = revisionOrigen.entradas
        } else {
            // Tamaño nil no es 0 (r114, 06-8): pasaba el tope
            // y el preflight de espacio como archivo vacío y
            // la copia materializaba lo que hubiera, como el
            // árbol de r113 (06-10).
            guard let tamano = (try? origen.resourceValues(
                      forKeys: [.fileSizeKey]))?.fileSize,
                  tamano >= 0, tamano <= 4 << 30 else {
                throw NSError(domain: "Partidas", code: 11,
                              userInfo: [
                    NSLocalizedDescriptionKey:
                        "ese archivo pasa de 4 GiB: no se copia "
                        + "como partida"])
            }
            bytesOrigen = max(tamano, 0)
        }
        try comprobarEspacio(bytes: bytesOrigen,
                             entradas: entradasOrigen,
                             en: carpeta, origen: origen) // r251 (06-2)
        let fm = FileManager.default
        let parcial = carpeta.appendingPathComponent(
            ".parcial-\(UUID().uuidString)")
        // Nombre reservado de escenificado: se guarda como
        // «copia-parcial-<uuid>», no con el patrón que el
        // barrido borra. En archivo suelto, destino !=
        // nombre ya envuelve en main/<nombre original>, así
        // que el juego sigue viendo su nombre al restaurar;
        // en carpeta el nombre de fuera no es de la partida.
        let nombreDestino = esNombreReservadoCopia(nombre)
            ? "copia-" + String(nombre.dropFirst()) : nombre
        // r123 (06-7): el catch borraba lo aparecido en el
        // path del parcial tras moverlo dentro del envoltorio
        // (el patrón r122 06-4, en el otro sitio).
        var parcialMovido = false
        do {
            var destino = try destinoLibre(
                en: carpeta, nombre: nombreDestino)
            // Una segunda importación de «datos.sav» puede quedar
            // guardada como «datos (2).sav». El juego necesita el
            // nombre original, también al copiarla a otra cuenta.
            if !esCarpeta(origen), !ModsYTrucosAplicados.esExtensionZip(origen),
               destino.lastPathComponent != nombre {
                let main = parcial.appendingPathComponent(
                    "main", isDirectory: true)
                try fm.createDirectory(at: main, withIntermediateDirectories: true)
                try fm.copyItem(at: origen, to: main.appendingPathComponent(nombre))
            } else {
                try fm.copyItem(at: origen, to: parcial)
            }
            // r117 (06-8): el destino se eligió antes de
            // copiar y la copia puede tardar; si ese nombre
            // apareció en Archivos mientras tanto, el move
            // fallaba y se tiraba la copia entera ya hecha.
            // Se reelige destino libre (envolviendo en
            // main/<nombre> si el nuevo nombre lo exige y el
            // parcial aún es el archivo suelto) en vez de
            // perderla o pisar lo aparecido.
            if fm.fileExists(atPath: destino.path)
                || Self.esEnlace(destino) {
                destino = try destinoLibre(
                    en: carpeta, nombre: nombreDestino)
                if !esCarpeta(origen),
                   !ModsYTrucosAplicados.esExtensionZip(origen),
                   destino.lastPathComponent != nombre,
                   !esCarpeta(parcial) {
                    let envoltorio = carpeta.appendingPathComponent(
                        ".parcial-\(UUID().uuidString)")
                    // r122 (06-4): el defer borraba lo que
                    // hubiera aparecido en el path del
                    // escenificado tras moverlo a destino.
                    var envoltorioMovido = false
                    defer {
                        if !envoltorioMovido {
                            try? fm.removeItem(at: envoltorio)
                        }
                    }
                    let main = envoltorio.appendingPathComponent(
                        "main", isDirectory: true)
                    try fm.createDirectory(
                        at: main, withIntermediateDirectories: true)
                    try fm.moveItem(
                        at: parcial,
                        to: main.appendingPathComponent(nombre))
                    parcialMovido = true
                    try fm.moveItem(at: envoltorio, to: destino)
                    envoltorioMovido = true
                    return (destino, bytesOrigen)
                }
            }
            try fm.moveItem(at: parcial, to: destino)
            parcialMovido = true
            return (destino, bytesOrigen)
        } catch {
            if !parcialMovido {
                try? fm.removeItem(at: parcial)
            }
            throw error
        }
    }

    /// Una lectura fallida o truncada no es una carpeta vacía.
    private func hijosPartida(_ carpeta: URL) throws -> [URL] {
        guard let lista = hijosSuperficiales(carpeta, maximo: 100_000),
              !lista.truncado else {
            throw NSError(domain: "Partidas", code: 11, userInfo: [
                NSLocalizedDescriptionKey:
                    "no se pudo leer la carpeta completa de la partida"])
        }
        return lista.hijos
    }

    /// Copia recursiva de una carpeta a otra nueva, saltando los
    /// nombres dados. De la raíz antigua se saltan importadas/ y las
    /// subcarpetas de los usuarios: copiarlas sería copiar las
    /// copias (y las partidas ajenas) dentro de la copia.
    @discardableResult
    private func copiarCarpeta(_ origen: URL, a destino: URL,
                               saltar: Set<String> = []) throws -> Int {
        // Presupuesto y enlaces/especiales en una pasada
        // antes de copiar: sin esto, restaurar una carpeta
        // enorme la copiaba a temporal y otra vez junto al
        // destino hasta llenar el disco, y un enlace dentro
        // quedaba en la viva apuntando fuera (el motor lo
        // sigue). Una partida de consola no trae enlaces.
        let revisionCopia = try Self.revisarArbolPartida(
            origen, saltar: saltar) // r251 (06-2)
        let bytes = revisionCopia.bytes
        // Espacio antes de copiar, como en zip/archivo:
        // una carpeta externa de hasta 4 GiB restaurada
        // sin sitio llenaba el disco a mitad (r71). En
        // el mismo volumen comprobarEspacio no exige
        // nada (clon APFS), así que la copia de la
        // viva y el escenificado no cambian.
        try comprobarEspacio(
            bytes: bytes, entradas: revisionCopia.entradas,
            en: destino.deletingLastPathComponent(),
            origen: origen) // r251 (06-2)
        try FileManager.default.createDirectory(
            at: destino, withIntermediateDirectories: true)
        let hijos = try hijosPartida(origen)
        for hijo in hijos {
            // r155 (06-2): lastPathComponent dos veces por
            // hijo (hasta 100.000); nombre una vez.
            let nombreHijo = hijo.lastPathComponent
            if saltar.contains(nombreHijo) {
                continue
            }
            try FileManager.default.copyItem(
                at: hijo,
                to: destino.appendingPathComponent(nombreHijo))
        }
        return bytes
    }

    // r142 (06-10): formateador una vez con cerrojo,
    // como el de AmiiboBase: se creaba por copia y
    // hacerCopiaSeguridad corre fuera del hilo
    // principal, así que compartirlo sin cerrojo
    // no sería seguro entre hilos.
    private static let cerrojoMarcaFecha = NSLock()
    private static let formateadorMarcaFecha: DateFormatter = {
        let f = DateFormatter()
        // Gregoriano (r59): la carpeta copia-<fecha>
        // nacía con año budista/japonés según el iPhone.
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        // r207 (06-1): sin zona autoactualizable, como
        // formateadorFecha antes de r195, viajar o
        // cambiar la zona con la app viva dejaba la
        // marca copia-<fecha> en la zona de cuando
        // nació este formateador compartido.
        f.timeZone = TimeZone.autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    private func marcaFecha(_ fecha: Date) -> String {
        Self.cerrojoMarcaFecha.lock()
        defer { Self.cerrojoMarcaFecha.unlock() }
        return Self.formateadorMarcaFecha.string(from: fecha)
    }

    /// Copia de seguridad real de la viva a
    /// importadas/<title ID>/<usuario>/copia-<fecha> y su registro.
    /// Devuelve la copia registrada o el motivo de no hacerla.
    private func hacerCopiaSeguridad(usuario: Usuario, origen: String,
                                     trabajo: inout TrabajoPartidas)
        -> (copia: CopiaPartida?, error: String?,
            nota: String?) {
        guard trabajo.copias.count < 10_000 else {
            return (nil, "Ya hay 10.000 copias guardadas, el tope "
                + "del estado: borra alguna antes de copiar.", nil)
        }
        // Con el juego preparado en este proceso el motor
        // escribe la viva cuando quiere: copiarla ahora da
        // una foto a medias (archivos de dos momentos) que
        // luego se restaura como entera.
        guard ArranqueJuego.juegoEnMarchaID != juegoID else {
            return (nil, "«\(textoSeguroAcotado(trabajo.nombreJuego ?? "Este juego", maximo: 128))» "
                + "está en marcha en este proceso y su partida "
                + "puede estar escribiéndose: cierra Peanuts, "
                + "ábrelo de nuevo y haz la copia antes de jugar.", nil)
        }
        guard let destinoVivo = carpetaVivaDestino(usuario),
              recuperarPartidas(usuario, destino: destinoVivo,
                                trabajo: trabajo) else {
            return (nil, "No se pudo recuperar la partida previa. "
                    + "Revisa las carpetas de partidas en Archivos.", nil)
        }
        let viva = carpetaVivaExistente(usuario, trabajo: trabajo)
        let dispositivoPrevio = esPrimero(usuario, trabajo: trabajo)
            ? carpetaDispositivo() : nil
        let hayDispositivo = dispositivoPrevio.map {
            esCarpeta($0) && tieneArchivosReales($0)
        } ?? false
        // Una cuenta nueva puede no tener main/ y sí la
        // partida de dispositivo común: el original la
        // respalda igual (parts() lleva device/ aunque
        // main/ esté vacío). Exigir main/ hacía imposible
        // respaldarla y, al restaurar, la previa nunca se
        // creaba y device/ quedaba bloqueado para siempre.
        guard (viva.map { tieneArchivos($0, trabajo: trabajo) } ?? false)
                || hayDispositivo
        else {
            return (nil, "Todavía no hay partida viva de "
                + "«\(textoSeguroAcotado(trabajo.nombreJuego ?? "este juego", maximo: 128))» para "
                + "\(textoSeguroAcotado(usuario.nombre, maximo: 128)) en este iPhone: juega una vez o "
                + "importa tu partida y restaura.", nil)
        }
        guard let carpeta = carpetaImportadas(usuarioID: usuario.id) else {
            return (nil, "Sin carpeta de documentos: no se pudo copiar.", nil)
        }
        let ahora = Date()
        do {
            try FileManager.default.createDirectory(
                at: carpeta, withIntermediateDirectories: true)
            try barrerHuerfanos(
                en: carpeta, prefijo: ".parcial-",
                proteger: nombresRegistrados(
                    usuarioID: usuario.id, trabajo: trabajo))
            let parcial = carpeta.appendingPathComponent(
                ".parcial-\(UUID().uuidString)", isDirectory: true)
            // Si algo falla a mitad, el parcial se tira: no
            // queda una copia incompleta con nombre bueno.
            // r122 (06-4): tras moverlo a destino, el defer
            // borraba lo aparecido después en su path.
            var parcialMovido = false
            defer {
                if !parcialMovido {
                    try? FileManager.default.removeItem(at: parcial)
                }
            }
            // Con su manifiesto hermano libre (r104,
            // 06-1): la copia propia nace con el
            // manifiesto del original, para exportarla
            // tal cual y verificarla al restaurar.
            var destino = try destinoLibreConManifiesto(
                en: carpeta, nombre: "copia-\(marcaFecha(ahora))")
            let esRaiz = viva.map {
                RutasJuego.saves(titleID: juegoID)?.path == $0.path
            } ?? false
            // También las carpetas de usuarios ya borrados:
            // solo se saltaban los de la lista y la partida
            // de un usuario borrado entraba en la copia del
            // primero (y al restaurarla, en su viva).
            var saltar: Set<String> = []
            if esRaiz, let viva {
                let hijosViva = try hijosPartida(viva)
                // r176 (06-9): reserva por todos los hijos
                // (hasta 100.000) para los pocos excluidos.
                saltar.reserveCapacity(min(hijosViva.count, 1024))
                let idsRaiz = idsUsuariosPlegados(trabajo) // r167 (06-1)
                // r176 (06-1): faltaba maximoIDPlegado
                // (r172): no compilaba.
                let maximoIDRaiz = idsRaiz.reduce(0) {
                    max($0, $1.utf8.count)
                }
                for hijo in hijosViva
                where excluirDeRaizAntigua(
                    hijo, idsPlegados: idsRaiz,
                    maximoIDPlegado: maximoIDRaiz) {
                    saltar.insert(hijo.lastPathComponent)
                }
            }
            // Incluso sin device/, mantener la raíz de la cuenta en
            // main/. Si el juego solo guardó datos en una subcarpeta,
            // desenvolver() la confundiría con un envoltorio.
            let dispositivo = dispositivoPrevio
            let main = parcial.appendingPathComponent(
                "main", isDirectory: true)
            var bytesCopia = 0
            if let viva, esCarpeta(viva) {
                bytesCopia = try copiarCarpeta(
                    viva, a: main, saltar: saltar)
            } else {
                try FileManager.default.createDirectory(
                    at: main, withIntermediateDirectories: true)
            }
            guard tieneArchivosReales(main) || hayDispositivo else {
                return (nil, "La partida no contiene archivos que copiar.", nil)
            }
            if let dispositivo, esCarpeta(dispositivo),
               tieneArchivos(dispositivo, trabajo: trabajo) {
                bytesCopia += try copiarCarpeta(
                    dispositivo,
                    a: parcial.appendingPathComponent(
                        "device", isDirectory: true))
            }
            // main/ y device/ se restauran juntos. Aunque cada árbol
            // quepa por separado, la copia completa también tiene
            // que cumplir los límites de entradas y bytes.
            _ = try Self.revisarArbolPartida(parcial)
            // El manifiesto se calcula sobre el parcial,
            // antes de mover: si no se puede ni leer lo
            // copiado, no queda copia con nombre bueno.
            // Nil es ruta que el formato no representa
            // (ver filasManifiesto): la copia queda sin
            // manifiesto, como las de antes, y se
            // restaura igual.
            let manifiesto = try textoManifiesto(
                carpeta: parcial)
            // r117 (06-8): como en copiarAtomico, si el
            // destino (o su manifiesto) apareció mientras se
            // copiaba y se calculaba el manifiesto, se
            // reelige destino libre con manifiesto libre en
            // vez de tirar la copia ya hecha o pisar lo
            // aparecido.
            if FileManager.default.fileExists(atPath: destino.path)
                || Self.esEnlace(destino)
                || !manifiestoLibre(destino) {
                destino = try destinoLibreConManifiesto(
                    en: carpeta, nombre: "copia-\(marcaFecha(ahora))")
            }
            // r206 (06-3): el manifiesto hermano va ANTES
            // de mover el parcial a su nombre bueno. Al
            // revés, morir entre el movimiento y el
            // manifiesto dejaba una copia completa sin
            // manifiesto ni registro, indistinguible de
            // una de antes de los manifiestos y ocupando
            // su nombre para siempre. Así, si el destino
            // existe su manifiesto ya estaba; un corte
            // antes deja solo el manifiesto (pequeño, y el
            // nombre se salta con sufijo) y el parcial, que
            // el barrido retira en la próxima operación.
            var manifiestoPuesto = false
            if let manifiesto {
                try ponerManifiestoHermano(
                    carpeta: destino, texto: manifiesto)
                manifiestoPuesto = true
            }
            do {
                try FileManager.default.moveItem(at: parcial, to: destino)
            } catch {
                // Sin destino no queda manifiesto nuestro
                // ocupando el nombre: solo se retira el que
                // puso esta copia (sin pisar al ponerlo).
                if manifiestoPuesto {
                    let hermano = manifiestoHermano(de: destino)
                    if !esCarpeta(hermano)
                        || Self.esEnlace(hermano) {
                        try? FileManager.default.removeItem(
                            at: hermano)
                    }
                }
                throw error
            }
            parcialMovido = true
            let copia = CopiaPartida(
                juegoID: juegoID, usuarioID: usuario.id, fecha: ahora,
                nombre: "Copia \(fecha(ahora))", origen: origen,
                nombreArchivo: destino.lastPathComponent,
                bookmark: Self.marcador(de: destino),
                tamanoBytes: bytesCopia)
            trabajo.copias.append(copia)
            trabajo.nuevas.append(copia)
            // Sin manifiesto se dice (r109, 06-7):
            // la copia se registraba como propia y
            // al restaurar no se verificaba contra
            // nada, sin que nadie lo supiera.
            return (copia, nil, manifiesto == nil
                ? "Quedó sin manifiesto (algún nombre "
                    + "no cabe en su formato), así que "
                    + "al restaurarla no se verificará "
                    + "contra su huella."
                : nil)
        } catch {
            // r122 (06-3): faltaba el tercer elemento
            // (nota) de la tupla de retorno; no compilaba.
            return (nil, "No se pudo copiar la partida: "
                + motivoErrorArchivo(error), nil)
        }
    }

    private func crearCopiaSeguridad() {
        guard let usuario else {
            aviso = "No hay usuario activo para este juego."
            return
        }
        ejecutarOperacion { vista, trabajo in
            let resultado = vista.hacerCopiaSeguridad(
                usuario: usuario, origen: "Copia de seguridad",
                trabajo: &trabajo)
            return resultado.error
                ?? ("Copia guardada en importadas/\(vista.juegoID), "
                    + "fuera de la carpeta viva, y registrada "
                    + "con fecha de hoy."
                    + (resultado.nota.map { " " + $0 } ?? ""))
        }
    }

    /// ¿La ruta es la de ESTA copia: importadas/<juego>/
    /// <su usuario>/…/<su archivo> o el importadas/ viejo
    /// dentro de saves/<juego>/ con el mismo usuario y
    /// archivo? El <juego> puede ser el id de antes de la
    /// migración (SINID-…): el registro pasó al title ID
    /// pero el archivo quedó en la carpeta vieja, y sin
    /// esto esa copia no se localizaba ni se borraba. Lo
    /// que no vale es otro usuario u otro archivo: el
    /// marcador solo exigía estar bajo importadas/, y un
    /// registro viejo o tocado restauraba la copia de
    /// otro usuario (o de otro juego) como si fuera esta.
    private func esRutaCopiaPropia(_ url: URL,
                                   copia: CopiaPartida) -> Bool {
        guard let visible = RutasJuego.visible else {
            return false
        }
        let ruta = url.standardizedFileURL.path
        let raiz = visible.standardizedFileURL.path
        guard ruta.hasPrefix(raiz + "/") else { return false }
        // r148 (06-7): relativo por bytes UTF-8, como
        // filasManifiesto (r125); dropFirst de grafemas se
        // comía parte del relativo si la raíz acababa en
        // un grafema compuesto.
        // r155 (06-8): split+map materializaba todos los
        // componentes de una ruta artesanal profunda y
        // Array(dropFirst) copiaba el resto, cuando solo
        // mandan los cinco primeros y que no haya más
        // (resto ha de ser exactamente 2). maxSplits deja
        // el sexto trozo como «hay más»; mismos veredictos.
        // r173 (06-9): el relativo se copiaba entero
        // a String y map copiaba cada componente por
        // copia localizada; trozos de la propia ruta
        // (el corte por bytes de r148, vía el índice
        // utf8) y copia solo al plegar, mismos
        // veredictos.
        let indiceRelativo = ruta.utf8.index(
            ruta.utf8.startIndex,
            offsetBy: raiz.utf8.count + 1)
        let partes = ruta[indiceRelativo...]
            .split(separator: "/", maxSplits: 5)
        // En la carpeta de hoy (este juego y su usuario)
        // vale también renombrada en Archivos; con carpeta
        // de otro id solo vale el de antes de migrar
        // (SINID-…) y se exige el archivo registrado
        // como hijo directo. Aceptar cualquier otro
        // title ID con el mismo nombre de archivo (las
        // copias se llaman copia-<fecha> en todos los
        // juegos) hacía que el marcador a la copia de
        // otro juego del mismo usuario se restaurara
        // como esta, y al borrarla se borraba aquella;
        // y sin nombre registrado no hay nada que la
        // distinga de cualquier copia de ese usuario.
        let usuarioYArchivo: (Substring, [Substring]) -> Bool = {
            juego, resto in
            // Hijo directo siempre: una ruta anidada dentro
            // de otra copia (usuario/otra/main/…) también
            // pasaba en la carpeta de hoy y su marcador se
            // restauraba como esta o se borraba al borrar
            // esta, aunque renombrada sigue siendo directa.
            // Usuario plegado como el juego (r105, 06-8):
            // renombrar su carpeta solo en caja en
            // Archivos es la misma carpeta en APFS y el
            // marcador se rechazaba como de otro usuario.
            guard resto.count == 2,
                  ModKits.claveAPFSResumida(String(resto[0]))
                      == ModKits.claveAPFSResumida(
                          copia.usuarioID) else { return false }
            // Plegados una vez y juegoID acotado
            // (r91): se plegaba el juego de la ruta
            // dos veces y un juegoID guardado de
            // megas entero, por copia localizada; el
            // componente de la ruta tiene ≤255 bytes
            // y el plegado no borra escalares.
            let juegoPlegado = ModKits.plegadoAPFS(String(juego))
            if juegoID.unicodeScalars.prefix(512).count
                   <= 511,
               juegoPlegado
                   == ModKits.plegadoAPFS(juegoID) {
                return true
            }
            guard juegoPlegado.hasPrefix("sinid-"),
                  let nombre = copia.nombreArchivo
            else { return false }
            // Plegado como la carpeta de hoy (r103,
            // 06-8): el nombre registrado compuesto y
            // el de disco descompuesto son el mismo
            // archivo en APFS y la copia SINID no se
            // reconocía. Resumida: un nombre guardado
            // de megas no se pliega entero.
            return ModKits.claveAPFSResumida(String(resto[1]))
                == ModKits.claveAPFSResumida(nombre)
        }
        // «importadaſ»/«ſaves» en la ruta del marcador
        // son la misma carpeta en APFS (r55).
        // r188 (06-6): el primer componente se copiaba y
        // plegaba para «importadas» y otra vez para «saves»;
        // una vez y solo con 4+ partes, mismo veredicto.
        // r200 (06-5): partes.count se releia en
        // los tres juicios de forma de la ruta.
        let cuentaPartes = partes.count
        let primeroPlegado = cuentaPartes >= 4
            ? ModKits.plegadoAPFS(String(partes[0])) : nil
        if cuentaPartes >= 4,
           primeroPlegado == "importadas" {
            return usuarioYArchivo(
                partes[1], Array(partes.dropFirst(2))) // r155 (06-8): a lo sumo 4 trozos ya
        }
        if cuentaPartes >= 5,
           primeroPlegado == "saves",
           ModKits.plegadoAPFS(String(partes[2])) == "importadas" {
            return usuarioYArchivo(
                partes[1], Array(partes.dropFirst(3)))
        }
        return false
    }

    /// El archivo/carpeta de una copia registrada: primero donde la
    /// app la deja hoy, luego donde la dejaban versiones anteriores
    /// (saves/<title ID>/importadas/<usuario>/, dentro de DM_SAVE) y
    /// por último su bookmark.
    private func localizar(_ copia: CopiaPartida,
                           trabajo: inout TrabajoPartidas) -> URL? {
        var candidataVacia: URL?
        if let nombre = copia.nombreArchivo,
           Self.componenteSeguro(nombre) {
            var candidatas: [URL] = []
            candidatas.reserveCapacity(2) // r140 (06-1): hoy y la vieja
            // r200 (06-6): copia.usuarioID se releia
            // en carpeta, juicio y ruta vieja al
            // localizar la copia.
            let usuarioCopia = copia.usuarioID
            if let carpeta = carpetaImportadas(usuarioID: usuarioCopia) {
                candidatas.append(carpeta.appendingPathComponent(nombre))
            }
            if Self.componenteSeguro(usuarioCopia),
               let saves = RutasJuego.saves(titleID: juegoID) {
                candidatas.append(saves
                    .appendingPathComponent("importadas",
                                            isDirectory: true)
                    .appendingPathComponent(usuarioCopia,
                                            isDirectory: true)
                    .appendingPathComponent(nombre))
            }
            // Una candidata vacía no tapa el marcador
            // (r107, 06-8): una carpeta vacía plantada
            // en Archivos con el nombre registrado (o
            // el resto de una copia borrada a medias)
            // se devolvía tal cual, restaurar fallaba
            // por «no trae archivos» y borrar borraba
            // esa carpeta, sin probar el bookmark a
            // la copia de verdad movida/renombrada.
            // Se siguen probando candidatas y luego
            // el marcador; la vacía solo vuelve si
            // nada más resuelve.
            // r186 (06-10): pathComponents de la
            // raíz visible se materializaba por
            // candidata; su cuenta, una vez.
            let componentesVisible =
                RutasJuego.visible?.pathComponents.count ?? 0
            for candidata in candidatas {
                // r188 (06-7): candidata.path en el where y
                // otra vez en el lstat; una vez por candidata.
                let rutaCandidata = candidata.path
                guard FileManager.default.fileExists(
                    atPath: rutaCandidata) else { continue }
                // La candidata vieja (saves/<title ID>/
                // importadas/…) no pasaba por el guarda de
                // enlaces de carpetaImportadas: un enlace en
                // ese camino hacía restaurar/borrar lo
                // apuntado. Niveles hasta la raíz visible.
                let niveles = candidata.pathComponents.count
                    - componentesVisible
                    + 1
                if niveles >= 1,
                   sinEnlaces(candidata, niveles: niveles) {
                    if esCarpeta(candidata),
                       !tieneArchivosReales(candidata) {
                        if candidataVacia == nil {
                            candidataVacia = candidata
                        }
                        continue
                    }
                    // r115 (06-5): lo mismo con un archivo de
                    // 0 bytes o un especial plantado con el
                    // nombre registrado: se devolvía tal cual,
                    // restaurar fallaba (o borrar lo borraba)
                    // sin probar el bookmark a la copia movida
                    // de verdad. Último recurso, como la
                    // carpeta vacía. lstat: sinEnlaces ya juzgó
                    // que no es enlace.
                    var estado = Darwin.stat() // r128 (06-10): qualified type, as Darwin.statfs above
                    // r199 (06-3): tipo (st_mode & S_IFMT)
                    // tres veces por candidata localizada.
                    let tipoCandidata = Darwin.lstat(
                        rutaCandidata, &estado) == 0
                        ? estado.st_mode & S_IFMT : nil
                    if tipoCandidata == nil
                        || (tipoCandidata != S_IFREG
                            && tipoCandidata != S_IFDIR)
                        || (tipoCandidata == S_IFREG
                            && estado.st_size == 0) {
                        if candidataVacia == nil {
                            candidataVacia = candidata
                        }
                        continue
                    }
                    return candidata
                }
            }
        }
        if let bookmark = copia.bookmark {
            var caducado = false
            if let url = try? URL(resolvingBookmarkData: bookmark,
                                  options: [.withoutUI], relativeTo: nil,
                                  bookmarkDataIsStale: &caducado),
               let visible = RutasJuego.visible {
                // Solo la ruta de esta copia (su usuario y
                // su archivo, en importadas/ o en el
                // importadas/ viejo; el juego puede ser el
                // id de antes de migrar), y sin enlace en el
                // camino: bastaba estar bajo importadas/ y
                // un marcador a la copia de otro usuario o
                // de otro juego se restauraba como esta.
                let ruta = url.standardizedFileURL.path
                let raiz = visible.standardizedFileURL.path
                // r157 (06-8): split materializaba todos
                // los componentes para contarlos; tramos
                // sin «/» por bytes, mismo conteo (r148).
                let niveles = {
                    var componentes = 0
                    var enComponente = false
                    for byte in ruta.utf8
                        .dropFirst(raiz.utf8.count) {
                        if byte == 47 {
                            enComponente = false
                        } else if !enComponente {
                            componentes += 1
                            enComponente = true
                        }
                    }
                    return componentes
                }() + 1
                if esRutaCopiaPropia(url, copia: copia),
                   sinEnlaces(url, niveles: niveles),
                   FileManager.default.fileExists(atPath: url.path) {
                    // Caducado se refresca en el registro:
                    // si no, la copia movida en Archivos se
                    // localiza hoy y un día ya no.
                    if caducado,
                       let nuevo = Self.marcador(de: url),
                       trabajo.copias.contains(where: {
                           $0.id == copia.id
                               && $0.juegoID == copia.juegoID
                               && $0.usuarioID == copia.usuarioID
                       }) {
                        var refrescada = copia
                        refrescada.bookmark = nuevo
                        trabajo.marcadoresRefrescados.append(refrescada) // r117 (06-9)
                    }
                    return url
                }
            }
        }
        return candidataVacia
    }

    /// Restauración real: copia previa automática de la viva y
    /// sustitución de su contenido por el de la copia (carpeta tal
    /// cual; zip descomprimido; archivo suelto dentro de la viva).
    /// Si algo falla a mitad, la viva anterior sigue en su copia
    /// automática y se dice.
    private func restaurar(_ copia: CopiaPartida) {
        ejecutarOperacion { vista, trabajo in
            vista.restaurar(copia, trabajo: &trabajo)
        }
    }

    private func restaurar(_ copia: CopiaPartida,
                           trabajo: inout TrabajoPartidas)
        -> String {
        guard let usuario = trabajo.usuarios
            .first(where: { $0.id == copia.usuarioID }) else {
            return "Esa copia es de un usuario que ya no existe."
        }
        guard let fuente = localizar(copia, trabajo: &trabajo) else {
            return "No se encuentra el archivo de «\(textoSeguroAcotado(copia.nombre, maximo: 128))» "
                + "en importadas/ ni por su marcador: no se ha tocado "
                + "la partida viva."
        }
        // La copia guardada es un enlace: restaurar seguiría
        // el enlace y metería en la viva lo que haya al otro
        // lado (otra partida, otra carpeta), no la copia.
        guard !Self.esEnlace(fuente) else {
            return "«\(textoSeguroAcotado(copia.nombre, maximo: 128))» en importadas/ es un "
                + "enlace simbólico, no la copia: no se ha tocado "
                + "la partida viva."
        }
        let accediendo = fuente.startAccessingSecurityScopedResource()
        defer { if accediendo { fuente.stopAccessingSecurityScopedResource() } }
        guard let destino = carpetaVivaDestino(usuario) else {
            return "Sin carpeta de documentos, o la carpeta de la "
                + "partida viva es un enlace simbólico: no se "
                + "pudo restaurar."
        }
        // Restaurar sobre la viva del juego en marcha: el
        // motor la tiene montada y al guardar pisa lo
        // restaurado (o lee la carpeta cambiada a mitad).
        guard ArranqueJuego.juegoEnMarchaID != juegoID else {
            return "«\(textoSeguroAcotado(trabajo.nombreJuego ?? "Este juego", maximo: 128))» "
                + "está en marcha en este proceso: no se ha "
                + "restaurado nada. Cierra Peanuts, ábrelo de "
                + "nuevo y restaura antes de jugar."
        }
        guard recuperarPartidas(usuario, destino: destino,
                                trabajo: trabajo) else {
            return "No se pudo recuperar la partida previa. "
                + "Revisa las carpetas de partidas en Archivos."
        }
        // Escenificados de una restauración cortada junto
        // a la viva: su fuente sigue registrada, no son la
        // partida. Dentro de la viva NO se barre: un
        // archivo del juego llamado «.parcial-<uuid>» se
        // borraba antes de crear la copia previa, y si la
        // restauración fallaba después ya no estaba ni en
        // la viva ni en la previa. El parcial de una
        // migración cortada sale con la viva apartada al
        // intercambiar, sin tocarlo antes.
        do {
            try barrerHuerfanos(
                en: destino.deletingLastPathComponent(),
                prefijo: ".restaurar-")
        } catch {
            // r279 (06-1): idem, gemelo del de importar.
            return "No se ha tocado la partida viva: "
                + motivoErrorArchivo(error) + "."
        }
        var previa: CopiaPartida?
        var notaPrevia = ""
        do {
            // Primero a temporal: si la fuente vive dentro de
            // la viva (importadas/ viejo) o el zip está mal, la
            // viva aún no se ha tocado. Después intercambio por
            // renombrado en la misma carpeta (viva -> .old,
            // nueva -> viva) con vuelta atrás si algo falla:
            // nunca queda la viva a medias como al borrar y
            // copiar encima.
            let temporal = FileManager.default.temporaryDirectory
                .appendingPathComponent("restaurar-\(UUID().uuidString)",
                                        isDirectory: true)
            defer { try? FileManager.default.removeItem(at: temporal) }
            // Los únicos dos orígenes que hacerCopiaSeguridad
            // recibe en esta vista, y su copia a otro
            // usuario con la marca que copiar() conserva;
            // el resto es importada. Sin la marca, una
            // copia propia antigua sin main/ copiada a otro
            // usuario se desenvolvía como importada y su
            // única subcarpeta subía a la raíz.
            let propia = esCopiaPropia(copia)
            // Su manifiesto hermano, si lo tiene, manda
            // también en una copia propia (r104, 06-1):
            // manipulada o truncada en Archivos, se
            // restauraba sin la comprobación que una
            // importada del original sí pasa. Sin
            // manifiesto —las copias de antes— se
            // restaura como hasta ahora.
            var manifiestoPropio: URL?
            if propia, esCarpeta(fuente) {
                let hermano = manifiestoHermano(de: fuente)
                if FileManager.default.fileExists(
                       atPath: hermano.path)
                    || Self.esEnlace(hermano) {
                    manifiestoPropio = hermano
                }
            }
            try prepararContenido(
                fuente: fuente, en: temporal,
                propia: propia,
                manifiestoHermano: manifiestoPropio,
                trabajo: trabajo)
            let fm = FileManager.default
            var partes: [(nueva: URL, destino: URL)] = []
            partes.reserveCapacity(2) // r139 (06-3): main y device
            let hijosTemporal = try hijosPartida(temporal)
            // r152 (06-2): hasta 100.000 hijos y el nombre se
            // bajaba cuatro veces por hijo (main, device,
            // layout y el Set de duplicados) y esCarpeta
            // repetía el stat. Una pasada: bajos y carpetas
            // una vez, mismos veredictos.
            // «Main»/«DEVICE» también es el layout: en el
            // sistema de archivos no se distingue y tratarlo
            // como partida normal metía las carpetas dentro.
            var bajosTemporal: [String] = []
            // r177 (06-2): reservaba para los 100.000 hijos y
            // solo se usa si todo es layout (2 carpetas).
            bajosTemporal.reserveCapacity(
                min(hijosTemporal.count, 1024))
            var mainTemporal: URL?
            var deviceTemporal: URL?
            var todoLayout = !hijosTemporal.isEmpty
            for hijo in hijosTemporal {
                // r157 (06-7): bajosTemporal solo se usa si
                // todo es layout; roto eso, cada nombre se
                // seguía bajando entero (100.000 hijos) y
                // reteniendo. Roto el layout, main/device
                // solo puede salir de 4/6 bytes (r153).
                let nombreHijo = hijo.lastPathComponent
                // r190 (06-6): lowercased() entero por hijo
                // mientras el layout vivia, y esCarpeta
                // (stat) tambien si el nombre no podia ser
                // main/device. bajoMainDevice da el mismo
                // «bajo» en todo lo que puede ser layout
                // (lo que baja a main/device es ASCII), y
                // el stat solo si el nombre casa.
                let bajo = Self.bajoMainDevice(nombreHijo)
                if todoLayout {
                    bajosTemporal.append(bajo)
                }
                if bajo == "main", mainTemporal == nil {
                    mainTemporal = hijo
                }
                if bajo == "device", deviceTemporal == nil {
                    deviceTemporal = hijo
                }
                if todoLayout,
                   !((bajo == "main" || bajo == "device")
                     && esCarpeta(hijo)) {
                    todoLayout = false
                    bajosTemporal.removeAll() // r177 (06-2): sin retener la reserva
                }
            }
            let mainParte = mainTemporal
                ?? temporal.appendingPathComponent(
                    "main", isDirectory: true)
            let deviceParte = deviceTemporal
                ?? temporal.appendingPathComponent(
                    "device", isDirectory: true)
            // Solo device/ también es layout (una copia
            // de solo partida de dispositivo): exigir
            // main/ metía device/ dentro de la viva.
            // r187 (06-4): esCarpeta(main/device) (stat) se
            // rejuzgaba dentro de esLayout; una vez cada
            // una (device solo si todoLayout, que es cuando
            // su veredicto se usa), mismo layout.
            let mainEsCarpeta = esCarpeta(mainParte)
            let deviceEsCarpeta = todoLayout
                && esCarpeta(deviceParte)
            let esLayout = (mainEsCarpeta || deviceEsCarpeta)
                && todoLayout
            // Dos carpetas que solo difieren en caja
            // («Main» y «main» de una carpeta importada o
            // de un manifiesto layout ≥2: en el zip ya se
            // rechazan por claveAPFS) son dos candidatas
            // a la misma parte: quedarse con la primera
            // que enumera restauraba media copia diciendo
            // «restaurada» y la otra se perdía. Ambiguo,
            // como las dos carpetas de un manifiesto.
            if esLayout,
               Set(bajosTemporal).count != hijosTemporal.count {
                throw NSError(domain: "Partidas", code: 7, userInfo: [
                    NSLocalizedDescriptionKey:
                        "esa copia trae dos carpetas main/ o "
                        + "device/ que solo difieren en "
                        + "mayúsculas: deja una sola y no se "
                        + "ha restaurado nada"])
            }
            var notaDevice = ""
            var deviceEntra = false
            if esLayout {
                if mainEsCarpeta {
                    partes.append((mainParte, destino))
                }
                // device/ vacío (un zip con la carpeta sin
                // archivos) no es una partida de dispositivo:
                // entraba como parte y la comprobación de
                // «nada vacío» de abajo rechazaba la copia
                // entera aunque main/ fuera válido. Se queda
                // la de ahora y se dice.
                if deviceEsCarpeta,
                   tieneArchivosReales(deviceParte) {
                    if esPrimero(usuario, trabajo: trabajo),
                       let dispositivo = carpetaDispositivo() {
                        partes.append((deviceParte, dispositivo))
                        deviceEntra = true
                    } else {
                        notaDevice = " Su partida de dispositivo "
                            + "no se ha restaurado: es común a "
                            + "todos los usuarios y solo entra con "
                            + "la copia del primer usuario."
                    }
                } else if esPrimero(usuario, trabajo: trabajo),
                          let dispositivo = carpetaDispositivo(),
                          esCarpeta(dispositivo),
                          tieneArchivos(dispositivo, trabajo: trabajo) {
                    notaDevice = " La copia no trae partida de "
                        + "dispositivo: la de ahora se queda."
                }
            } else {
                partes.append((temporal, destino))
            }
            // Solo device/ y no entra (no es el primer
            // usuario): sin partes no hay nada que
            // restaurar y no se dice «restaurada».
            guard !partes.isEmpty else {
                throw NSError(domain: "Partidas", code: 7, userInfo: [
                    NSLocalizedDescriptionKey:
                        "esa copia solo trae la partida de "
                        + "dispositivo, común a todos los "
                        + "usuarios: solo entra con la copia "
                        + "del primer usuario y no se ha "
                        + "restaurado nada"])
            }
            // Nada vacío sustituye a la viva: una copia sin
            // archivos (carpeta vacía, envoltorio sin nada)
            // dejaba la partida en blanco diciendo «restaurada».
            // La única excepción es el layout del original
            // con main/ vacío y device/ con archivos: esa
            // copia sí trae partida, la de dispositivo.
            for parte in partes where !tieneArchivosReales(parte.nueva)
                && !(deviceEntra
                     && parte.nueva.path == mainParte.path) {
                throw NSError(domain: "Partidas", code: 7, userInfo: [
                    NSLocalizedDescriptionKey:
                        "esa copia no trae archivos de partida: "
                        + "no se ha tocado la viva"])
            }
            // Destinos y marca ANTES de la copia automática:
            // revisarlos después creaba una previa nueva en
            // cada intento que abortaba aquí, contra la
            // intención de validar antes de respaldar.
            // r188 (06-10): la ruta de la marca se construia
            // para la URL y otra vez con .path; una vez.
            let rutaMarca = destino.path + ".migracion-ok"
            let marcaMigracion = URL(
                fileURLWithPath: rutaMarca)
            if fm.fileExists(atPath: rutaMarca),
               Self.esEnlace(marcaMigracion)
                || (try? marcaMigracion.resourceValues(
                        forKeys: [.isRegularFileKey]))?
                    .isRegularFile != true {
                return "La marca de migración de la partida "
                    + "no es un archivo regular: no se ha "
                    + "restaurado nada. Revisa las carpetas "
                    + "de partidas en Archivos."
            }
            var hayDestinoConArchivos = false
            for parte in partes {
                // Un enlace roto también ocupa el destino
                // (r111, 06-3): fileExists lo sigue y lo daba
                // por ausente, el intercambio moría al mover
                // la escena encima con el error genérico.
                // r186 (06-4): esEnlace (lstat) y
                // destino.path se repetían entre el
                // where, el guard y el juicio de raíz;
                // una vez, mismo veredicto y orden.
                let rutaDestino = parte.destino.path
                let destinoEsEnlace =
                    Self.esEnlace(parte.destino)
                guard fm.fileExists(atPath: rutaDestino)
                        || destinoEsEnlace
                else { continue }
                guard esCarpeta(parte.destino),
                      !destinoEsEnlace else {
                    return "Hay un archivo o un enlace donde "
                        + "debería estar la carpeta de partida. "
                        + "No se ha sustituido."
                }
                // En la raíz antigua, importadas/, las
                // carpetas de otros usuarios y los apartados
                // no son la partida del primero ni se pierden
                // (se conservan al escenificar): contarlos
                // como partida sin respaldar bloqueaba
                // restaurar sobre una raíz sin partida real,
                // y un enlace dentro de ellos abortaba tras
                // crear la previa.
                var saltar: Set<String> = []
                if rutaDestino
                    == RutasJuego.saves(titleID: juegoID)?.path {
                    let hijosDestino = try hijosPartida(parte.destino)
                    // r176 (06-9): como arriba.
                    saltar.reserveCapacity(
                        min(hijosDestino.count, 1024))
                    let idsRaiz = idsUsuariosPlegados(trabajo) // r167 (06-1)
                    let maximoIDRaiz = idsRaiz.reduce(0) { // r176 (06-1)
                        max($0, $1.utf8.count)
                    }
                    for hijo in hijosDestino
                    where excluirDeRaizAntigua(
                        hijo, idsPlegados: idsRaiz,
                        maximoIDPlegado: maximoIDRaiz) {
                        saltar.insert(hijo.lastPathComponent)
                    }
                }
                if try Self.revisarArbolPartida(
                        parte.destino, saltar: saltar).archivos > 0 {
                    hayDestinoConArchivos = true
                }
            }
            // Comprobar la fuente y los destinos ANTES de
            // crear la copia automática. Una importación
            // ilegible no debe añadir una copia cada vez
            // que se intenta restaurar. La previa se crea
            // si alguna parte que se sustituye tiene
            // archivos: también device/ sin main/, que
            // antes nunca la disparaba y quedaba bloqueado.
            if hayDestinoConArchivos {
                // Si la última previa automática ya es
                // esta viva, es la previa (r104, 06-7):
                // reintentar tras un fallo posterior a
                // crearla dejaba otra idéntica cada vez.
                if let identica = previaAutomaticaIdentica(
                    usuario: usuario, trabajo: &trabajo) {
                    previa = identica
                } else {
                    let resultado = hacerCopiaSeguridad(
                        usuario: usuario,
                        origen: "Automática antes de restaurar",
                        trabajo: &trabajo)
                    if let error = resultado.error {
                        return "No se restauró: la copia previa de la viva "
                            + "falló. " + error
                    }
                    previa = resultado.copia
                    if let nota = resultado.nota {
                        notaPrevia = " La copia previa " + nota
                    }
                }
                guard previa != nil else {
                    return "La partida actual no quedó respaldada. "
                        + "No se ha sustituido ningún archivo."
                }
            }
            // Escenificar cada parte junto a su destino (misma
            // carpeta, renombrado atómico) antes de tocar nada.
            var escenificadas: [(nueva: URL, destino: URL)] = []
            escenificadas.reserveCapacity(partes.count) // r139 (06-3)
            // r122 (06-4): tras el intercambio, las escenas
            // ya son el destino; el defer borraba lo que
            // hubiera aparecido en sus paths.
            var intercambioHecho = false
            defer {
                if !intercambioHecho {
                    for parte in escenificadas {
                        try? fm.removeItem(at: parte.nueva)
                    }
                }
            }
            for parte in partes {
                // r204 (06-4): parte.destino se releia
                // en el padre, la escena, el juicio de
                // raiz y esCarpeta por parte; una vez.
                let destinoParte = parte.destino
                // r187 (06-9): el padre del destino se
                // reconstruía para crear y para la escena;
                // una vez por parte, misma escena.
                let padreParte = destinoParte
                    .deletingLastPathComponent()
                try fm.createDirectory(
                    at: padreParte,
                    withIntermediateDirectories: true)
                let escena = padreParte
                    .appendingPathComponent(
                        ".restaurar-\(UUID().uuidString)",
                        isDirectory: true)
                escenificadas.append((escena, destinoParte)) // r204 (06-4)
                try copiarCarpeta(parte.nueva, a: escena)
                // El UID fijo guarda en la raíz antigua. Sus carpetas
                // de importación y de otras cuentas no forman parte
                // de la copia que se restaura. Conservarlas al cambiar
                // la carpeta completa o abortar antes del intercambio.
                if destinoParte.path == RutasJuego.saves(titleID: juegoID)?.path,
                   esCarpeta(destinoParte) { // r204 (06-4)
                    let idsRaiz = idsUsuariosPlegados(trabajo) // r167 (06-1)
                    let maximoIDRaiz = idsRaiz.reduce(0) { // r176 (06-1)
                        max($0, $1.utf8.count)
                    }
                    for hijo in try hijosPartida(parte.destino)
                    where excluirDeRaizAntigua(
                        hijo, idsPlegados: idsRaiz,
                        maximoIDPlegado: maximoIDRaiz) {
                        // Su tipo no se juzgaba (r110, 06-6):
                        // la revisión del destino salta los
                        // excluidos y copiar un FIFO/socket/
                        // dispositivo con nombre excluido
                        // podía bloquear la restauración o
                        // fallar con el error genérico. Un
                        // enlace se conserva como hasta ahora.
                        let valores = try? hijo.resourceValues(
                            forKeys: [.isSymbolicLinkKey,
                                      .isRegularFileKey,
                                      .isDirectoryKey])
                        guard valores?.isSymbolicLink == true
                                || valores?.isRegularFile == true
                                || valores?.isDirectory == true
                        else {
                            throw NSError(
                                domain: "Partidas", code: 13,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "«\(textoSeguroAcotado(hijo.lastPathComponent, maximo: 128))» " // r121 (06-1)
                                        + "de la raíz antigua no es "
                                        + "un archivo ni una carpeta: "
                                        + "no se ha restaurado nada."])
                        }
                        // Si la copia ya trae ese nombre
                        // (importadas/ dentro de la
                        // partida), manda lo vivo excluido:
                        // se retira lo de la copia en la
                        // escena y no se falla con el
                        // error genérico (r109, 06-8).
                        let destinoExcluido = escena
                            .appendingPathComponent(
                                hijo.lastPathComponent)
                        if fm.fileExists(
                               atPath: destinoExcluido.path)
                            || Self.esEnlace(destinoExcluido) {
                            try fm.removeItem(
                                at: destinoExcluido)
                        }
                        try fm.copyItem(at: hijo,
                                        to: destinoExcluido)
                    }
                }
            }
            // Diario antes de mover nada (r102, 06-2):
            // nombres de apartada decididos ya y escritos
            // en el diario, para que si la app muere entre
            // main/ y device/ la recuperación complete o
            // revierta el intercambio entero en vez de
            // dejar la partida mezclada.
            let marca = URL(fileURLWithPath: destino.path + ".migracion-ok")
            let plan: [(nueva: URL, destino: URL, vieja: URL,
                        habiaDestino: Bool)] =
                escenificadas.map { parte in
                    // r200 (06-7): parte.destino se
                    // releia cinco veces por parte del
                    // plan de restauracion.
                    let destinoParte = parte.destino
                    return (nueva: parte.nueva, destino: destinoParte,
                     vieja: destinoParte
                         .deletingLastPathComponent()
                         .appendingPathComponent(
                             ".antes-"
                                 + destinoParte
                                     .lastPathComponent
                                 + "-\(UUID().uuidString)",
                             isDirectory: true),
                     habiaDestino: fm.fileExists(
                         atPath: destinoParte.path)
                         || Self.esEnlace(destinoParte))
                }
            let diario = try RutasJuego
                .escribirDiarioRestauracion(
                    destinoPrincipal: destino, marca: marca,
                    partes: plan)
            var apartadas: [(vieja: URL, destino: URL)] = []
            // r242 (06-1): marcador de pull que no se dejó
            // retirar tras el intercambio (abajo).
            var marcadorPullQueda = false
            apartadas.reserveCapacity(plan.count) // r139 (06-3)
            // Destinos donde lo nuevo entró de verdad: si
            // apartar la viva fallaba, su destino seguía
            // siendo la viva y la vuelta atrás anterior lo
            // borraba creyendo que era lo nuevo.
            var entraron: [URL] = []
            entraron.reserveCapacity(plan.count) // r139 (06-3)
            do {
                for parte in plan {
                    // r204 (06-5): destino/vieja/nueva de
                    // la parte se releian en los traslados
                    // y en entraron por parte; una vez.
                    let destinoPlan = parte.destino
                    let viejaPlan = parte.vieja
                    let nuevaPlan = parte.nueva
                    if parte.habiaDestino {
                        // Con su destino en el nombre: si
                        // la app muere aquí, la recuperación
                        // sabe de qué viva es sin adoptar
                        // la de otro usuario o juego.
                        try fm.moveItem(at: destinoPlan,
                                        to: viejaPlan)
                        apartadas.append((viejaPlan,
                                          destinoPlan))
                    }
                    try fm.moveItem(at: nuevaPlan,
                                    to: destinoPlan)
                    entraron.append(destinoPlan) // r204 (06-5)
                }
                // prepararSaves debe respetar lo restaurado incluso
                // antes del primer arranque: sin la marca mezclaría
                // los archivos ausentes de la raíz antigua con esta
                // partida. Si la marca falla, revertir el intercambio.
                if !fm.fileExists(atPath: marca.path) {
                    try Data().write(to: marca, options: .atomic)
                }
                intercambioHecho = true
                // r241 (06-10): restaurar es la decisión
                // explícita del jugador sobre la viva y
                // supersede un pull de nube cortado a
                // medias (save_sync.c r239 deja el
                // marcador <DM_SAVE>.sync-pull y el
                // próximo mount baja la nube entera): sin
                // retirar el marcador aquí, jugar tras
                // restaurar pisaba lo restaurado con la
                // nube (con respaldo, pero contra lo que
                // el jugador acababa de pedir). Solo la
                // partida que sincroniza (la raíz
                // saves/<titleID>, DM_SAVE); la de otro
                // usuario no toca el marcador. La base
                // .sync queda: ss_decide empuja lo
                // restaurado si la nube no cambió.
                if destino.path
                    == RutasJuego.saves(
                        titleID: juegoID)?.path {
                    let marcadorPull = URL(
                        fileURLWithPath:
                            destino.path + ".sync-pull")
                    // Solo el marcador (archivo o enlace,
                    // que removeItem retira sin seguir):
                    // una carpeta con ese nombre en
                    // saves/ no se borra recursiva.
                    let valoresMarcador = try?
                        marcadorPull.resourceValues(
                            forKeys: [.isRegularFileKey,
                                      .isSymbolicLinkKey])
                    if valoresMarcador?.isRegularFile
                        == true
                        || valoresMarcador?
                            .isSymbolicLink == true {
                        try? fm.removeItem(
                            at: marcadorPull)
                        // r242 (06-1): si no se dejó retirar,
                        // no se finge supersedido: el diario
                        // se queda (limpieza incompleta) para
                        // que la recuperación lo reintente
                        // antes de jugar, y se dice.
                        marcadorPullQueda =
                            fm.fileExists(
                                atPath: marcadorPull.path)
                            || Self.esEnlace(marcadorPull)
                    }
                }
            } catch {
                // Diario a «revirtiendo» antes de la vuelta
                // atrás: morir a mitad de la vuelta no debe
                // completar hacia delante al reabrir. Si ni
                // eso se pudo escribir, fuera el diario y
                // la vuelta sigue como antes de r102.
                if !RutasJuego.marcarDiarioRevirtiendo(diario) {
                    try? fm.removeItem(at: diario)
                }
                // Vuelta atrás: fuera solo lo nuevo que entró
                // y de vuelta cada viva apartada.
                var vueltaCompleta = true
                for destino in entraron {
                    if (try? fm.removeItem(at: destino)) == nil {
                        vueltaCompleta = false
                    }
                }
                for apartada in apartadas {
                    if (try? fm.moveItem(
                            at: apartada.vieja,
                            to: apartada.destino)) == nil {
                        vueltaCompleta = false
                    }
                }
                // Solo con la vuelta entera se tira el
                // diario; si quedó a medias, la
                // recuperación lo termina al reabrir.
                if vueltaCompleta {
                    try? fm.removeItem(at: diario)
                }
                throw error
            }
            var limpiezaCompleta = !marcadorPullQueda
            for apartada in apartadas {
                if (try? fm.removeItem(at: apartada.vieja)) == nil {
                    limpiezaCompleta = false
                }
            }
            // El diario se tira el último: si la limpieza
            // no acabó, la recuperación la termina (y si
            // la app muere aquí, el diario dice que el
            // intercambio ya entró entero).
            if limpiezaCompleta {
                try? fm.removeItem(at: diario)
            }
            if trabajo.copias.contains(where: {
                $0.id == copia.id
                    && $0.juegoID == copia.juegoID
                    && $0.usuarioID == copia.usuarioID
            }) {
                var restaurada = copia
                restaurada.restauradaEl = Date()
                trabajo.restaurada = restaurada
            }
            return "«\(textoSeguroAcotado(copia.nombre, maximo: 128))» restaurada sobre la partida de "
                + "\(textoSeguroAcotado(usuario.nombre, maximo: 128))."
                + (previa == nil ? ""
                   : " La anterior quedó en su copia automática.")
                + notaPrevia + notaDevice
                + (marcadorPullQueda
                   ? " El marcador de la sincronización de "
                       + "nube no se pudo retirar: se "
                       + "reintenta antes de jugar y, si "
                       + "sigue ahí, la nube puede pisar lo "
                       + "restaurado."
                   : "")
        } catch {
            return "No se pudo restaurar: \(motivoErrorArchivo(error))"
                + (previa == nil ? ""
                   : " La partida anterior está en su copia automática "
                     + "de la lista.")
        }
    }

    /// Deja en `temporal` el contenido a restaurar: la carpeta
    /// tal cual, el zip descomprimido o el archivo suelto.
    /// Envoltorios que se deshacen, como SaveZip/EmulatorSave
    /// del original: main/ (+device/) de una copia, save/ de un
    /// paquete de sincronización, la única carpeta raíz, y el
    /// árbol de un emulador (…/<usuario>/<title ID>/) buscando
    /// la carpeta de este juego hasta 6 niveles; un árbol con
    /// partidas de otros juegos y ninguna de este se rechaza
    /// en vez de restaurar carpetas ajenas en la viva.
    private func prepararContenido(fuente: URL, en temporal: URL,
                                    propia: Bool,
                                    manifiestoHermano: URL? = nil,
                                    trabajo: TrabajoPartidas) throws {
        try FileManager.default.createDirectory(
            at: temporal, withIntermediateDirectories: true)
        if esCarpeta(fuente) {
            try copiarCarpeta(fuente, a: temporal)
            if let manifiestoHermano {
                // Copia propia con manifiesto (r104,
                // 06-1): se verifica lo que va a entrar
                // —la copia en temporal, no la fuente
                // que Archivos puede tocar a mitad— y
                // su layout manda, como en el par
                // importado del original. Un manifiesto
                // que es enlace o no es archivo no
                // verifica nada: copia dañada.
                guard !Self.esEnlace(manifiestoHermano),
                      (try? manifiestoHermano.resourceValues(
                          forKeys: [.isRegularFileKey]))?
                          .isRegularFile == true
                else {
                    throw NSError(
                        domain: "Partidas", code: 14,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "el manifiesto de esa copia "
                                + "es un enlace o no es un "
                                + "archivo: está dañada y no "
                                + "se ha restaurado nada"])
                }
                let layout = try verificarManifiesto(
                    carpeta: temporal,
                    manifiesto: manifiestoHermano)
                try aplicarLayoutManifiesto(
                    temporal, layout: layout)
                return
            }
            try desenvolver(temporal, propia: propia,
                            trabajo: trabajo)
            return
        }
        if ModsYTrucosAplicados.esExtensionZip(fuente) {
            // En flujo entrada a entrada (r103, 06-4):
            // antes el zip entero, su copia a bytes y
            // todas las entradas descomprimidas vivían
            // en memoria a la vez (~1,5 GiB en el tope
            // de 512 MiB) y restaurar moría por jetsam
            // sin aviso. Mismos topes y rechazos.
            let tamanoZip = (try? fuente.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? Int.max
            guard tamanoZip <= 512 << 20 else {
                throw NSError(domain: "Partidas", code: 6, userInfo: [
                    NSLocalizedDescriptionKey:
                        "ese zip pesa más de 512 MiB: impórtalo "
                        + "descomprimido como carpeta"])
            }
            // importadas/ se puede modificar desde Archivos después
            // de registrarla. Revalidar las dos tablas del zip aquí.
            guard (try? fuente.resourceValues(
                      forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  Self.zipConArchivos(fuente) else {
                throw NSError(domain: "Partidas", code: 6, userInfo: [
                    NSLocalizedDescriptionKey:
                        "ese zip no se pudo leer o pesa más de "
                        + "512 MiB: impórtalo descomprimido como carpeta"])
            }
            // Zip slip como SaveZip.safeName: nada absoluto, con
            // «..», «.», componentes vacíos, barra invertida ni
            // unidad; duplicados (también por mayúsculas, el
            // sistema de archivos no las distingue) fuera.
            var vistas: Set<String> = []
            var rutasArchivo: Set<UInt64> = []
            var rutasCarpeta: Set<UInt64> = []
            var archivos = 0
            var bytes = 0
            var bytesNombres = 0
            var carpetasCreadas: Set<String> = []
            do {
                try ZipPnc.extraerEnFlujo(
                    fuente, maximoTotal: 512 << 20,
                    maximoEntradas: 100_000,
                    antesDeEscribir: { total, entradasZip in
                        // Total descomprimido según el
                        // central, antes de escribir la
                        // primera entrada: si no, el disco
                        // se llenaba a mitad de restaurar.
                        // Con sus entradas (r251, 06-2).
                        try comprobarEspacio(
                            bytes: total, entradas: entradasZip,
                            en: temporal)
                    },
                    entrada: { nombre, descomprimido, escribir in
                        // r168 (06-5): utf8.count recorría
                        // el nombre entero (64 KiB) por
                        // entrada (100.000) para la suma
                        // con tope; prefijo hasta pasar el
                        // tope, mismo veredicto.
                        bytesNombres += nombre.utf8.prefix(
                            (32 << 20) - bytesNombres + 1).count
                        guard bytesNombres <= 32 << 20 else {
                            throw NSError(
                                domain: "Partidas", code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el zip trae nombres que suman demasiado "
                                        + "para una partida"])
                        }
                        // r160 (06-8): hasSuffix("/") se pedía tres/cuatro
                        // veces por entrada zip (100.000, gemelos de
                        // validar y extraer); el último byte manda
                        // (la barra ASCII no es parte de un multibyte).
                        let esDirectorio = nombre.utf8.last == 0x2F
                        let sinBarra = esDirectorio // r125 (06-3)
                            ? String(decoding: nombre.utf8.dropLast(),
                                     as: UTF8.self) : nombre
                        // r154 (06-2): el split materializaba los componentes
                        // antes de la cota de 1.024 bytes (un nombre de
                        // 64 KiB se partía entero para rechazarse) y tres
                        // pasadas más re-recorrían partes y escalares por
                        // entrada. Una pasada por bytes con los mismos
                        // veredictos (componentes de sinBarra sin vacíos
                        // ni «.»/«..», <=64 y <=255, sin barra inicial ni
                        // invertida, controles U+0000-001F/U+007F-009F por
                        // su UTF-8); el split solo queda para la ruta ya
                        // válida que huellasRutaClave necesita.
                        let rutaValida: Bool = {
                            if Self.esLetraUnidad(nombre) { return false }
                            var total = esDirectorio ? 1 : 0
                            var componentes = 1
                            var largo = 0
                            var puntos = 0
                            var anterior: UInt8 = 0
                            for byte in sinBarra.utf8 {
                                total += 1
                                if total > 1024 { return false }
                                if byte < 0x20 || byte == 0x7F || byte == 0x5C
                                    || (anterior == 0xC2
                                        && (0x80...0x9F).contains(byte)) {
                                    return false
                                }
                                if byte == 0x2F {
                                    if largo == 0 || largo > 255
                                        || (largo <= 2 && puntos == largo) {
                                        return false
                                    }
                                    componentes += 1
                                    if componentes > 64 { return false }
                                    largo = 0
                                    puntos = 0
                                } else {
                                    largo += 1
                                    if byte == 0x2E { puntos += 1 }
                                }
                                anterior = byte
                            }
                            return largo > 0 && largo <= 255
                                && !(largo <= 2 && puntos == largo)
                        }()
                        guard rutaValida else {
                            throw NSError(
                                domain: "Partidas", code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el zip trae una ruta insegura o "
                                        + "repetida: "
                                        + textoSeguroAcotado(
                                            nombre, maximo: 128)])
                        }
                        // «a» archivo y «a/b» no pueden convivir: al
                        // escribir, uno pisaba o rompía al otro.
                        // Clave una vez y ancestros por prefijo,
                        // como al validar (r64).
                        let claveRuta = ModKits.claveAPFS(sinBarra)
                        guard vistas.insert(claveRuta).inserted
                        else {
                            throw NSError(
                                domain: "Partidas", code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el zip trae una ruta insegura o "
                                        + "repetida: "
                                        + textoSeguroAcotado(
                                            nombre, maximo: 128)])
                        }
                        let huellas = Self.huellasRutaClave(
                            sinBarra) // r174 (06-1)
                        // Con el conjunto de carpetas implícitas:
                        // buscar un descendiente recorriendo todos
                        // los archivos era cuadrático con 100k.
                        guard !huellas.ancestros.contains(where: {
                                  rutasArchivo.contains($0)
                              }),
                              esDirectorio
                                  || !rutasCarpeta.contains(
                                      huellas.ruta)
                        else {
                            throw NSError(
                                domain: "Partidas", code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el zip trae una ruta que es archivo y "
                                        + "carpeta a la vez: "
                                        + textoSeguroAcotado(
                                            nombre, maximo: 128)]) // r117 (06-6)
                        }
                        rutasCarpeta.formUnion(huellas.ancestros)
                        // r149 (06-3): salida construida una
                        // vez, no appendingPathComponent por
                        // componente, como en el escenificado
                        // (r148, 06-4) y la extracción
                        // companion (r149, 05-5). sinBarra ya
                        // está juzgada: sin barra inicial, sin
                        // componentes vacíos ni «.»/«..», sin
                        // invertida ni controles. Equivalencia
                        // de la URL sin verificar en
                        // dispositivo, como allí.
                        let salida = URL(fileURLWithPath:
                            temporal.path + "/" + sinBarra)
                        if esDirectorio {
                            // El manifiesto de una copia también enumera
                            // directorios vacíos. No descartarlos al extraer.
                            guard descomprimido == 0 else {
                                throw NSError(
                                    domain: "Partidas", code: 1,
                                    userInfo: [
                                        NSLocalizedDescriptionKey:
                                            "el zip declara datos en una carpeta"])
                            }
                            rutasCarpeta.insert(huellas.ruta)
                            if carpetasCreadas.insert(
                                salida.path).inserted {
                                try FileManager.default
                                    .createDirectory(
                                        at: salida,
                                        withIntermediateDirectories: true)
                            }
                            return
                        }
                        rutasArchivo.insert(huellas.ruta)
                        archivos += 1
                        bytes += descomprimido
                        guard archivos <= 100_000,
                              bytes <= 4 << 30 else {
                            throw NSError(
                                domain: "Partidas", code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el zip trae demasiados archivos o "
                                        + "pesa demasiado para una partida"])
                        }
                        // Carpetas ya creadas en conjunto
                        // (r95), como al escenificar:
                        // createDirectory por archivo
                        // recorría la cadena 100.000 veces.
                        let carpetaSalida = salida
                            .deletingLastPathComponent()
                        if carpetasCreadas.insert(
                            carpetaSalida.path).inserted {
                            try FileManager.default
                                .createDirectory(
                                    at: carpetaSalida,
                                    withIntermediateDirectories: true)
                        }
                        try escribir(salida)
                    })
            } catch let error as NSError
                where error.domain == "Partidas" {
                throw error
            } catch FormatoPncV2.ErrorPnc.demasiadoGrande(_) {
                throw NSError(domain: "Partidas", code: 6, userInfo: [
                    NSLocalizedDescriptionKey:
                        "ese zip descomprime más de 512 MiB o no "
                        + "se puede comprobar: impórtalo "
                        + "descomprimido como carpeta"])
            } catch {
                throw NSError(domain: "Partidas", code: 2, userInfo: [
                    NSLocalizedDescriptionKey:
                        "ese zip no se puede leer como partida "
                        + "(¿demasiados archivos o método no soportado?)"])
            }
            guard archivos > 0 else {
                throw NSError(domain: "Partidas", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "ese zip está vacío"])
            }
            // Como la rama de carpeta: una copia propia en
            // zip sin main/ ya es la raíz viva y su única
            // subcarpeta no es un envoltorio.
            try desenvolver(temporal, propia: propia,
                            trabajo: trabajo)
            return
        }
        // Archivo suelto regular de verdad: la copia guardada
        // en importadas/ (visible) sustituida por un FIFO
        // colgaba restaurar en copyItem para siempre.
        let valoresFuente = try? fuente.resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey])
        guard valoresFuente?.isRegularFile == true else {
            throw NSError(domain: "Partidas", code: 11, userInfo: [
                NSLocalizedDescriptionKey:
                    "esa copia no es un archivo de partida: "
                    + "no se ha tocado la viva"])
        }
        // El tope de importar también aquí: la copia en
        // importadas/ (visible) sustituida por un sparse de
        // 100 GiB se materializaba entera al restaurar.
        let tamanoFuente = valoresFuente?.fileSize ?? Int.max
        guard tamanoFuente > 0, tamanoFuente <= 4 << 30 else {
            throw NSError(domain: "Partidas", code: 11, userInfo: [
                NSLocalizedDescriptionKey:
                    "esa copia está vacía o pasa de 4 GiB: no es una partida "
                    + "y no se ha tocado la viva"])
        }
        try comprobarEspacio(bytes: max(tamanoFuente, 0),
                             en: temporal, origen: fuente)
        try FileManager.default.copyItem(
            at: fuente,
            to: temporal.appendingPathComponent(fuente.lastPathComponent))
    }

    /// ¿Copia propia (manual, automática o copiada a
    /// otro usuario conservando la marca)? Los únicos
    /// orígenes que hacerCopiaSeguridad y copiar()
    /// registran para una copia de la viva.
    private func esCopiaPropia(_ copia: CopiaPartida) -> Bool {
        copia.origen == "Copia de seguridad"
            || copia.origen == "Automática antes de restaurar"
            || copia.origen
                == "Copiada de otro usuario (copia de seguridad)"
    }

    /// El manifiesto hermano de una copia en carpeta:
    /// «copia-<fecha>.manifest.tsv» junto a
    /// «copia-<fecha>/», como el par del original.
    private func manifiestoHermano(de carpeta: URL) -> URL {
        URL(fileURLWithPath: carpeta.path + ".manifest.tsv")
    }

    /// Filas del manifiesto de un árbol, en el formato
    /// exacto que verificarManifiesto exige (r104,
    /// 06-1): «d\t<ruta>» por carpeta y
    /// «f\t<sha256>\t<bytes>\t<ruta>» por archivo, ruta
    /// relativa con «/». Con `prefijo`, las rutas van
    /// bajo él (la viva virtual main/ + device/ de la
    /// deduplicación de previas); `saltar` deja fuera
    /// hijos directos dados (la raíz antigua). Nil si
    /// alguna ruta no cabe en ese formato —tabulador,
    /// salto de línea o barra invertida en un nombre,
    /// o más de 1024 bytes: el lector la rechazaría
    /// como dañada y escribirlo así convertiría una
    /// copia buena en irrestaurable; esa copia queda
    /// sin manifiesto, como las de antes—. Un enlace,
    /// un especial o una lectura incompleta lanzan,
    /// como al verificar.
    private func filasManifiesto(
        carpeta: URL, prefijo: String?,
        saltar: Set<String> = []
    ) throws -> [(ruta: String, cabecera: String)]? {
        func fallo(_ texto: String) -> NSError {
            NSError(domain: "Partidas", code: 14, userInfo: [
                NSLocalizedDescriptionKey: texto])
        }
        // r176 (06-2): la fila guardaba la ruta otra vez
        // dentro de su texto (100.000 rutas de hasta
        // 1024 bytes, dos veces); solo la cabecera.
        var filas: [(ruta: String, cabecera: String)] = []
        // r161 (06-6): el prefijo se medía y juzgaba
        // dentro de cada fila; una vez aquí.
        let prefijoBytes = prefijo.map { $0.utf8.count + 1 } ?? 0
        let prefijoMalo = prefijo?.utf8.contains(where: {
            $0 == 0x09 || $0 == 0x0A || $0 == 0x0D || $0 == 0x5C
        }) ?? false
        var bytesTotales = 0
        var lecturaIncompleta = false
        guard let enumerador = FileManager.default.enumerator(
            at: carpeta, includingPropertiesForKeys: [
                .isSymbolicLinkKey, .isRegularFileKey,
                .isDirectoryKey],
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            }) else {
            throw fallo("no se pudo leer la carpeta de la copia")
        }
        // r125 (06-2): por bytes, no por grafemas -- una carpeta
        // cuyo nombre acaba en ZWJ/combinante («copia\u{200D}»)
        // fundía el grafema con la «/» del hijo y el relativo
        // salía comido («ain/…»): manifiesto que no casa o
        // copia buena rechazada dañada. Idem verificarManifiesto.
        // r155 (06-3): carpeta.path dos veces para la base.
        let rutaCarpeta = carpeta.path
        let base = rutaCarpeta.utf8.count
            + (rutaCarpeta.hasSuffix("/") ? 0 : 1)
        while let hijo = enumerador.nextObject() as? URL {
            let relativo = String(
                decoding: hijo.path.utf8.dropFirst(base),
                as: UTF8.self)
            // r161 (06-6): contains("/") del relativo y
            // utf8.count+contains de la ruta recorrían
            // el relativo tres veces por fila (100.000);
            // una pasada por bytes da barra, cuenta y
            // controles (ASCII: byte si y solo si
            // carácter, r155 06-3). Mismo veredicto y
            // mismo salto antes del juicio.
            var bytesRelativo = 0
            var conBarra = false
            var conControl = false
            for byte in relativo.utf8 {
                bytesRelativo += 1
                if byte == 0x2F { conBarra = true }
                if byte == 0x09 || byte == 0x0A
                    || byte == 0x0D || byte == 0x5C {
                    conControl = true
                }
            }
            if !conBarra, saltar.contains(relativo) {
                enumerador.skipDescendants()
                continue
            }
            // r170 (06-7): ruta se construía (copia del
            // relativo, prefijo incluido) antes de la guarda
            // de 1024 que la tiraba; guarda primero.
            guard prefijoBytes + bytesRelativo <= 1024,
                  !prefijoMalo, !conControl
            else { return nil }
            let ruta = prefijo.map { $0 + "/" + relativo }
                ?? relativo
            let v = try? hijo.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isRegularFileKey,
                .isDirectoryKey])
            guard v?.isSymbolicLink != true else {
                throw fallo(textoSeguroAcotado( // r117 (06-6)
                    relativo, maximo: 128) + " es un enlace")
            }
            if v?.isDirectory == true {
                filas.append((ruta, "d\t"))
            } else if v?.isRegularFile == true {
                guard let lector = ModKits.lectorRegular(
                    hijo) else {
                    throw fallo(textoSeguroAcotado( // r117 (06-6)
                        relativo, maximo: 128) + " no se puede leer")
                }
                var huella = SHA256()
                var bytes = 0
                do {
                    while let trozo = try lector.read(
                        upToCount: 1 << 16), !trozo.isEmpty {
                        huella.update(data: trozo)
                        bytes += trozo.count
                        // Tope de partida (r112, 06-6): sin
                        // él, hashear una previa tocada con
                        // un archivo enorme leía gigas en
                        // cada restauración. Sin manifiesto,
                        // como una ruta que no cabe.
                        if bytes > (4 << 30) - bytesTotales {
                            try? lector.close()
                            return nil
                        }
                    }
                } catch {
                    try? lector.close()
                    throw fallo(textoSeguroAcotado( // r117 (06-6)
                        relativo, maximo: 128) + " no se puede leer")
                }
                bytesTotales += bytes
                try? lector.close()
                let sha = ModKits.hexMinusculas(
                    huella.finalize())
                filas.append(
                    (ruta, "f\t\(sha)\t\(bytes)\t"))
            } else {
                throw fallo(textoSeguroAcotado( // r117 (06-6)
                    relativo, maximo: 128)
                    + " no es archivo ni carpeta")
            }
            guard filas.count <= 100_000 else { return nil }
        }
        guard !lecturaIncompleta else {
            throw fallo("no se pudo leer la copia completa")
        }
        return filas
    }

    /// El manifiesto entero de una copia propia
    /// (main/ + device/): cabecera y layout 2, que es
    /// lo que el lector exige, y las filas ordenadas
    /// por ruta. Nil si no cabe en el formato (ver
    /// filasManifiesto) o pasa del tope que el lector
    /// acepta (100.000 filas, 32 MiB).
    // r182 (06-4): inout; los llamantes no reusan filas y
    // ordenar en el sitio evita la copia COW entera.
    private func textoManifiesto(
        filas: inout [(ruta: String, cabecera: String)])
        -> String? {
        guard filas.count <= 100_000 else { return nil }
        // r121 (06-7): el tope se juzgaba tras construir el
        // texto entero -- 100.000 filas de ~1 KiB son ~110 MB
        // retenidos para devolver nil. Sumar antes.
        // r149 (06-2): y antes de ordenar -- se ordenaban
        // 100.000 rutas con prefijo común largo (comparaciones
        // caras) para devolver nil por un total que ya se
        // sabía sin ordenar. Dentro del tope, ordenar esas
        // rutas sigue pudiendo ser caro: residual declarado.
        var total = 34
        for fila in filas {
            total += fila.cabecera.utf8.count
                + fila.ruta.utf8.count + 1 // r176 (06-2)
            guard total <= 32 << 20 else { return nil }
        }
        // r161 (06-7): sorted copiaba el array entero
        // (100.000 filas) antes de ordenar; var+sort
        // ordena en el sitio si el array es único
        // (COW), mismo orden estable y mismos bytes.
        filas.sort {
            $0.ruta.utf8.lexicographicallyPrecedes(
                $1.ruta.utf8)
        }
        var texto = "# nxnative save backup 1\nlayout\t2\n"
        texto.reserveCapacity(total)
        for fila in filas {
            // r155 (06-4): fila + «\n» asignaba una cadena
            // temporal por fila (100.000) antes de anexar;
            // anexar en dos pasos, mismos bytes.
            texto += fila.cabecera
            texto += fila.ruta
            texto += "\n"
        }
        return texto
    }

    private func textoManifiesto(carpeta: URL) throws
        -> String? {
        guard var filas = try filasManifiesto(
            carpeta: carpeta, prefijo: nil)
        else { return nil }
        return textoManifiesto(filas: &filas)
    }

    /// Datos de un archivo regular sin seguir enlaces y con
    /// tope, en un solo fd (r125, 06-7): datosSiNoPasaDe sigue
    /// el enlace, y un manifiesto cambiado por un enlace en
    /// Archivos entre el juicio y la lectura se leía de fuera
    /// (en desenvolver ni se juzgaba el enlace del par).
    private func datosSinEnlaceAcotado(_ url: URL,
                                       maximo: Int) -> Data? {
        let fd = Darwin.open(url.path,
                             O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var estado = Darwin.stat() // r128 (06-10): qualified type, as Darwin.statfs above
        guard Darwin.fstat(fd, &estado) == 0,
              (estado.st_mode & S_IFMT) == S_IFREG
        else { return nil }
        // r199 (06-4): st_size en dos juicios y en
        // la reserva, por manifiesto leido.
        let tamanoEstado = estado.st_size
        guard tamanoEstado >= 0,
              // r126 (06-1): st_size is Int64 (off_t) and
              // maximo is Int -- Swift has no heterogeneous
              // integer comparison, this did not compile.
              tamanoEstado <= Int64(maximo) else { return nil }
        // r132 (06-6): capacidad del tamaño ya juzgado (append
        // duplicaba y copiaba hasta 32 MiB) y trozo sin poner a
        // cero (read rellena lo que se añade, por cuenta).
        var datos = Data()
        datos.reserveCapacity(Int(tamanoEstado))
        var trozo = [UInt8](
            unsafeUninitializedCapacity: 1 << 16
        ) { _, inicializados in
            inicializados = 1 << 16
        }
        while datos.count <= maximo {
            let leidos = trozo.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress,
                            min($0.count, maximo + 1 - datos.count))
            }
            if leidos < 0 {
                if Darwin.errno == EINTR { continue }
                return nil
            }
            if leidos == 0 { return datos }
            datos.append(trozo, count: leidos)
        }
        return nil
    }

    /// El manifiesto que la viva de ahora tendría como
    /// copia propia (main/ de la viva, con los saltos
    /// de la raíz antigua, y device/ solo para el
    /// primer usuario si entra en su copia, igual que
    /// hacerCopiaSeguridad la construye): para no
    /// crear otra previa automática idéntica a la
    /// última (r104, 06-7).
    private func textoManifiestoViva(
        usuario: Usuario, trabajo: TrabajoPartidas)
        throws -> String? {
        var filas: [(ruta: String, cabecera: String)] =
            [("main", "d\t")]
        let viva = carpetaVivaExistente(
            usuario, trabajo: trabajo)
        if let viva, esCarpeta(viva) {
            var saltar: Set<String> = []
            if RutasJuego.saves(titleID: juegoID)?.path
                   == viva.path {
                let hijosViva = try hijosPartida(viva)
                // r176 (06-9): como arriba.
                saltar.reserveCapacity(min(hijosViva.count, 1024))
                let idsRaiz = idsUsuariosPlegados(trabajo) // r167 (06-1)
                let maximoIDRaiz = idsRaiz.reduce(0) { // r176 (06-1)
                    max($0, $1.utf8.count)
                }
                for hijo in hijosViva
                where excluirDeRaizAntigua(
                    hijo, idsPlegados: idsRaiz,
                    maximoIDPlegado: maximoIDRaiz) {
                    saltar.insert(hijo.lastPathComponent)
                }
            }
            guard let deMain = try filasManifiesto(
                carpeta: viva, prefijo: "main",
                saltar: saltar) else { return nil }
            // r139 (06-5): sin duplicar el array al anexar.
            filas.reserveCapacity(filas.count + deMain.count)
            filas += deMain
        }
        if esPrimero(usuario, trabajo: trabajo),
           let dispositivo = carpetaDispositivo(),
           esCarpeta(dispositivo),
           tieneArchivos(dispositivo, trabajo: trabajo) {
            filas.append(("device", "d\t"))
            guard let deDevice = try filasManifiesto(
                carpeta: dispositivo, prefijo: "device")
            else { return nil }
            filas.reserveCapacity(filas.count + deDevice.count) // r139 (06-5)
            filas += deDevice
        }
        return textoManifiesto(filas: &filas)
    }

    /// La última previa automática de este juego y
    /// usuario si ya casa con la viva de ahora: su
    /// manifiesto (o el de su árbol, en una previa de
    /// antes de escribirlos) es el que la viva
    /// tendría. Reintentar una restauración que
    /// falló tras crear la previa dejaba otra previa
    /// idéntica cada vez, sin poda ni deduplicación
    /// (r104, 06-7). Solo la última, como se propuso;
    /// las automáticas viejas no se podan: si el
    /// original las conserva todas, podar sería
    /// inventar gestión que no consta.
    private func previaAutomaticaIdentica(
        usuario: Usuario,
        trabajo: inout TrabajoPartidas) -> CopiaPartida? {
        // Todas las previas, de la más nueva a la más
        // vieja (r105, 06-9): solo se probaba la última
        // y si esa era de otra partida, una idéntica
        // anterior no deduplicaba y nacía otra copia.
        guard let esperado = (try? textoManifiestoViva(
                  usuario: usuario, trabajo: trabajo)) ?? nil
        else { return nil }
        // r116 (06-1): probarlas todas sin tope hasheaba el
        // árbol de cada previa que no casa (hasta 4 GiB por
        // árbol, hasta 10.000 registros) en cada restauración.
        // Se prueban las 64 más recientes -- una idéntica más
        // vieja que eso no deduplica y nace otra previa, sin
        // perder nada -- y antes de hashear un árbol se compara
        // el tamaño registrado con el que el manifiesto
        // esperado suma, si el registro lo trae.
        // r154 (06-3): split de líneas materializaba el
        // manifiesto entero (hasta 32 MiB) y split de campos
        // cada línea, para sumar el tercer campo de las
        // filas «f». Escaneo por bytes con la misma
        // semántica de split (vacíos omitidos en líneas y
        // campos; Int del tercer campo, signo incluido).
        var bytesEsperados = 0
        var bytesManifiestoEsperado = 0 // r170 (06-8)
        var campo = 0
        var enCampo = false
        var esF = false
        var valorCampo: UInt64 = 0
        var digitosCampo = 0
        var signoCampo = 1
        var campoValido = true
        func cerrarLinea() {
            if campo >= 2, esF, campoValido, digitosCampo > 0 {
                bytesEsperados += signoCampo < 0
                    ? (valorCampo == UInt64(1) << 63
                        ? Int.min : -Int(valorCampo))
                    : Int(valorCampo)
            }
            campo = 0
            enCampo = false
            esF = false
            valorCampo = 0
            digitosCampo = 0
            signoCampo = 1
            campoValido = true
        }
        for byte in esperado.utf8 {
            bytesManifiestoEsperado += 1
            if byte == 0x0A {
                cerrarLinea()
            } else if byte == 0x09 {
                if enCampo {
                    campo += 1
                    enCampo = false
                }
            } else {
                if !enCampo {
                    enCampo = true
                    if campo == 0 {
                        esF = byte == 0x66
                    } else if campo == 2 {
                        valorCampo = 0
                        digitosCampo = 0
                        signoCampo = 1
                        campoValido = true
                        if byte == 0x2B || byte == 0x2D {
                            signoCampo = byte == 0x2D ? -1 : 1
                            continue
                        }
                    }
                    if campo == 0 {
                        // «f» ha de ser el campo entero: un
                        // segundo byte lo invalida abajo.
                    }
                } else if campo == 0 {
                    esF = false
                }
                if campo == 2 {
                    if byte >= 0x30, byte <= 0x39 {
                        // Int(...) desborda a nil: un tercer
                        // campo enorme no suma, como antes
                        // (Int.min incluido, magnitud 2^63).
                        let limite: UInt64 = signoCampo < 0
                            ? UInt64(1) << 63
                            : UInt64(Int.max)
                        let digito = UInt64(byte - 0x30)
                        if valorCampo > (limite - digito) / 10 {
                            campoValido = false
                        } else {
                            valorCampo = valorCampo * 10 + digito
                        }
                        digitosCampo += 1
                    } else {
                        campoValido = false
                    }
                }
            }
        }
        cerrarLinea()
        // r150 (06-2): tamaño del manifiesto esperado una vez; un
        // hermano de otro tamaño no puede ser igual y no se decodifica
        // ni se compara entero (hasta 32 MiB por previa, 64 previas).
        // r170 (06-8): utf8.count recontaba hasta 32 MiB ya
        // recorridos arriba; contado en la misma pasada.
        // r150 (06-3): verificar el árbol de cada previa cuyo
        // manifiesto casa hashea hasta 4 GiB por previa y las 64
        // podían casar en el papel con el árbol tocado al final.
        // Presupuesto de verificaciones: pasado él no se deduplica
        // y nace una previa nueva, sin perder nada (parcial
        // declarado, como el tope de 64 de r116). Cota defensiva no
        // verificada contra el uso legítimo mayor.
        var verificacionesPrevia = 0
        // r168 (06-2): filter+sorted copiaba las hasta
        // 10.000 CopiaPartida para quedarse con 64;
        // índices como en indicesCopias, mismo orden
        // estable (a igual fecha, el guardado).
        // r181 (06-1): seleccion de las 64 mas recientes
        // con monton acotado (la peor arriba: fecha
        // menor y, a igual fecha, indice mayor) en vez
        // de ordenar todas las previas releyendo fecha
        // por comparacion; mismas 64 y mismo orden de
        // examen al ordenar solo esas.
        typealias PreviaCandidata = (fecha: Date, indice: Int)
        var montonPrevias: [PreviaCandidata] = []
        montonPrevias.reserveCapacity(64)
        func esPeorPrevia(_ a: PreviaCandidata,
                          _ b: PreviaCandidata) -> Bool {
            a.fecha != b.fecha ? a.fecha < b.fecha
                : a.indice > b.indice
        }
        func subirPrevia(_ i0: Int) {
            var i = i0
            while i > 0 {
                let padre = (i - 1) / 2
                guard esPeorPrevia(montonPrevias[i],
                                   montonPrevias[padre])
                else { break }
                montonPrevias.swapAt(i, padre)
                i = padre
            }
        }
        func bajarPrevia(_ i0: Int) {
            // r204 (06-6): montonPrevias.count se
            // releia en los dos juicios de hijo por
            // nivel; la cuenta no cambia al bajar.
            let cuentaPrevias = montonPrevias.count
            var i = i0
            while true {
                var peor = i
                let izq = 2 * i + 1
                let der = izq + 1
                if izq < cuentaPrevias,
                   esPeorPrevia(montonPrevias[izq],
                                montonPrevias[peor]) {
                    peor = izq
                }
                if der < cuentaPrevias, // r204 (06-6)
                   esPeorPrevia(montonPrevias[der],
                                montonPrevias[peor]) {
                    peor = der
                }
                guard peor != i else { break }
                montonPrevias.swapAt(i, peor)
                i = peor
            }
        }
        for (i, copia) in trabajo.copias.enumerated()
        where copia.juegoID == juegoID
            && copia.usuarioID == usuario.id
            && copia.origen
                == "Automática antes de restaurar" {
            let candidata: PreviaCandidata = (copia.fecha, i)
            if montonPrevias.count < 64 {
                montonPrevias.append(candidata)
                subirPrevia(montonPrevias.count - 1)
            } else if let peor = montonPrevias.first,
                      esPeorPrevia(peor, candidata) {
                montonPrevias[0] = candidata
                bajarPrevia(0)
            }
        }
        // r196 (06-6): sorted+map copiaban el monton
        // (hasta 64) dos veces; orden en el sitio y
        // recorrido directo, mismo orden.
        montonPrevias.sort {
            $0.fecha != $1.fecha ? $0.fecha > $1.fecha
                : $0.indice < $1.indice
        }
        for previaCandidata in montonPrevias {
            let indicePrevia = previaCandidata.indice
            let previa = trabajo.copias[indicePrevia]
            guard let fuente = localizar(
                      previa, trabajo: &trabajo),
                  esCarpeta(fuente), !Self.esEnlace(fuente)
            else { continue }
            let manifiesto = manifiestoHermano(de: fuente)
            // r188 (06-5): gemelo de 06-4 en la previa;
            // esEnlace(manifiesto) perezoso cacheado.
            var manifiestoEsEnlace: Bool?
            func esEnlaceManifiesto() -> Bool {
                if let manifiestoEsEnlace {
                    return manifiestoEsEnlace
                }
                let valor = Self.esEnlace(manifiesto)
                manifiestoEsEnlace = valor
                return valor
            }
            if FileManager.default.fileExists(
                   atPath: manifiesto.path)
                || esEnlaceManifiesto() {
                var coincideHermano = false // r170 (06-8)
                // r240 (06-2): el tamaño se juzga antes de
                // leer: cada manifiesto de hasta 32 MiB se
                // leía entero para descubrir después que no
                // era el tamaño esperado, y son 64 previas
                // por restauración. Sin tamaño conocido se
                // lee como antes; el juicio final es el
                // mismo (datos.count == esperado).
                let valoresManifiesto = try? manifiesto
                    .resourceValues(forKeys: [
                        .isRegularFileKey, .fileSizeKey])
                if !esEnlaceManifiesto(),
                   valoresManifiesto?.isRegularFile == true,
                   valoresManifiesto?.fileSize == nil
                       || valoresManifiesto?.fileSize
                           == bytesManifiestoEsperado,
                   let datos = datosSinEnlaceAcotado(
                       manifiesto, maximo: 32 << 20), // r125 (06-7)
                   datos.count == bytesManifiestoEsperado {
                    coincideHermano = datos.elementsEqual(esperado.utf8) // r170 (06-8): sin copiar 32 MiB a String
                }
                if coincideHermano {
                    // El manifiesto casando no basta
                    // (r108, 06-1): si los archivos de
                    // la previa se borraron o tocaron
                    // en Archivos, el manifiesto queda
                    // igual y restaurar no hacía copia
                    // nueva apoyándose en una dañada.
                    // Se verifica su carpeta contra su
                    // manifiesto, como una propia al
                    // restaurar; si no casa, se sigue
                    // buscando y, si ninguna vale, se
                    // crea previa nueva.
                    verificacionesPrevia += 1
                    if verificacionesPrevia <= 4,
                       (try? verificarManifiesto(
                            carpeta: fuente,
                            manifiesto: manifiesto)) != nil {
                        return previa
                    }
                    continue
                }
                // r115 (06-9): el hermano no casa (tocado o
                // viejo en Archivos, o ilegible/enlace) pero el
                // árbol puede seguir idéntico a la viva: se
                // prueba también su manifiesto, como cuando no
                // hay hermano, en vez de descartarla y crear
                // otra previa automática idéntica.
            }
            if let tamano = previa.tamanoBytes,
               tamano != bytesEsperados { continue }
            // r240 (06-2): textoManifiesto hashea el árbol
            // entero (hasta 4 GiB) y no entraba en el
            // presupuesto de verificaciones de r150: 64
            // previas del tamaño esperado sin manifiesto
            // hermano que case hasheaban 64 árboles en
            // cada restauración. Mismo presupuesto: pasado
            // él no se deduplica y nace una previa nueva,
            // sin perder nada (parcial declarado, como el
            // tope de 64 de r116).
            verificacionesPrevia += 1
            guard verificacionesPrevia <= 4,
                  let textoPrevia = (try? textoManifiesto(
                      carpeta: fuente)) ?? nil
            else { continue }
            if textoPrevia == esperado { return previa }
        }
        // r206 (06-4): previa cortada tras mover la copia
        // y su manifiesto a importadas/ y antes de aplicar
        // el registro: quedaba huérfana sin registrar, la
        // deduplicación solo miraba registradas y cada
        // reintento cortado dejaba otra copia entera. Una
        // carpeta «copia-<fecha>» sin registrar cuyo
        // manifiesto hermano casa byte a byte con la viva
        // y cuyo árbol verifica contra él es esa previa:
        // se adopta y se registra como automática, con su
        // fecha de modificación. Sin manifiesto que case no se
        // adopta nada puesto a mano en Archivos.
        if trabajo.copias.count < 10_000,
           let carpeta = carpetaImportadas(
               usuarioID: usuario.id),
           let listado = hijosSuperficiales(
               carpeta, maximo: 100_000),
           !listado.truncado {
            let registrados = nombresRegistrados(
                usuarioID: usuario.id, trabajo: trabajo)
            // r240 (06-2): la adopción no tenía el
            // presupuesto de las registradas: hasta
            // 100.000 hijos «copia-» sin registrar, cada
            // uno con su manifiesto leído entero (hasta
            // 32 MiB) y, si casaba en el papel, su árbol
            // verificado hasheando hasta 4 GiB, en cada
            // restauración. El tamaño del manifiesto se
            // juzga antes de leerlo y los intentos que
            // llegan a leer/verificar comparten el
            // presupuesto de 4: pasado él no se adopta y
            // nace una previa nueva, sin perder nada
            // (parcial declarado, como r150).
            var intentosAdopcion = 0
            for hijo in listado.hijos {
                let nombre = hijo.lastPathComponent
                guard nombre.hasPrefix("copia-"),
                      !registrados.contains(
                          ModKits.claveAPFSResumida(nombre)),
                      esCarpeta(hijo),
                      !Self.esEnlace(hijo)
                else { continue }
                let manifiesto = manifiestoHermano(de: hijo)
                let valoresManifiesto = try? manifiesto
                    .resourceValues(forKeys: [
                        .isRegularFileKey, .fileSizeKey])
                guard !Self.esEnlace(manifiesto),
                      valoresManifiesto?.isRegularFile == true,
                      valoresManifiesto?.fileSize
                          == bytesManifiestoEsperado
                else { continue }
                intentosAdopcion += 1
                guard intentosAdopcion <= 4,
                      verificacionesPrevia < 4,
                      let datos = datosSinEnlaceAcotado(
                          manifiesto, maximo: 32 << 20),
                      datos.count == bytesManifiestoEsperado,
                      datos.elementsEqual(esperado.utf8)
                else {
                    if intentosAdopcion > 4 { break }
                    continue
                }
                verificacionesPrevia += 1
                guard (try? verificarManifiesto(
                          carpeta: hijo,
                          manifiesto: manifiesto)) != nil
                else { continue }
                let fechaAdoptada = (try? hijo.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                let adoptada = CopiaPartida(
                    juegoID: juegoID,
                    usuarioID: usuario.id,
                    fecha: fechaAdoptada,
                    nombre: "Copia \(fecha(fechaAdoptada))",
                    origen: "Automática antes de restaurar",
                    nombreArchivo: nombre,
                    bookmark: Self.marcador(de: hijo),
                    tamanoBytes: bytesEsperados)
                trabajo.copias.append(adoptada)
                trabajo.nuevas.append(adoptada)
                return adoptada
            }
        }
        return nil
    }

    /// Deja el manifiesto hermano de una copia ya en
    /// su sitio, sin pisar lo que hubiera con ese
    /// nombre: quien llama elige antes un destino con
    /// el manifiesto libre.
    private func ponerManifiestoHermano(
        carpeta: URL, texto: String) throws {
        let destino = manifiestoHermano(de: carpeta)
        guard !FileManager.default.fileExists(
                  atPath: destino.path),
              !Self.esEnlace(destino)
        else {
            throw NSError(domain: "Partidas", code: 14,
                          userInfo: [
                NSLocalizedDescriptionKey:
                    "ya hay un archivo con el nombre del "
                    + "manifiesto de esa copia ("
                    + textoSeguroAcotado(
                        destino.lastPathComponent,
                        maximo: 128) + ")"])
        }
        // r117 (06-7, sospecha): .atomic a secas renombra
        // encima de lo que apareciera con ese nombre entre la
        // comprobación de arriba y la escritura (Archivos es
        // visible), contra el «sin pisar» de esta función.
        // r173 (06-4): Data(utf8) copiaba el
        // manifiesto entero para escribirlo; Data
        // sin copia sobre los bytes contiguos
        // mientras texto vive, mismos bytes.
        var texto = texto
        try texto.withUTF8 { bytes in
            if let base = bytes.baseAddress, !bytes.isEmpty {
                try Data(
                    bytesNoCopy: UnsafeMutableRawPointer(
                        mutating: base),
                    count: bytes.count, deallocator: .none)
                    .write(to: destino,
                           options: [.atomic,
                                     .withoutOverwriting])
            } else {
                try Data().write(
                    to: destino,
                    options: [.atomic, .withoutOverwriting])
            }
        }
    }

    private func manifiestoLibre(_ carpeta: URL) -> Bool {
        let manifiesto = manifiestoHermano(de: carpeta)
        return !FileManager.default.fileExists(
                   atPath: manifiesto.path)
            && !Self.esEnlace(manifiesto)
    }

    /// Destino libre para una copia nueva cuyo
    /// manifiesto hermano también esté libre: con el
    /// nombre a secas, un manifiesto huérfano de una
    /// copia borrada en Archivos ocupaba el sitio y
    /// la copia nueva nacía sin manifiesto o pisando
    /// el ajeno.
    private func destinoLibreConManifiesto(
        en carpeta: URL, nombre: String) throws -> URL {
        var (base, numero) = try destinoLibreNumero(
            en: carpeta, nombre: nombre)
        if manifiestoLibre(base) { return base }
        var desde = numero.map { max(2, $0 + 1) } ?? 1001
        for _ in 0..<1100 where desde <= 1001 {
            (base, numero) = try destinoLibreNumero(
                en: carpeta, nombre: nombre, desde: desde)
            if manifiestoLibre(base) { return base }
            desde = numero.map { max(2, $0 + 1) } ?? 1001
        }
        // r125 (06-4): destinoLibre(nombre (n)) reprobaba los
        // sufijos desde el 2 en cada vuelta -- cuadrático con
        // mil manifiestos huérfanos ocupando los nombres.
        for _ in 0..<100 {
            let candidato = try destinoLibre(
                en: carpeta,
                nombre: "\(nombre)-"
                    + String(UUID().uuidString.prefix(8)))
            if manifiestoLibre(candidato) {
                return candidato
            }
        }
        // r116 (06-2): el último candidato también pasa por
        // manifiestoLibre, como r115 06-8 hizo en destinoLibre;
        // si ni con UUID entero hay sitio, se falla aquí, antes
        // de copiar, en vez de borrar la copia ya movida cuando
        // ponerManifiestoHermano lanzaba.
        for _ in 0..<100 {
            let candidato = try destinoLibre(
                en: carpeta,
                nombre: "\(nombre)-\(UUID().uuidString)")
            if manifiestoLibre(candidato) {
                return candidato
            }
        }
        throw NSError(domain: "Partidas", code: 14, userInfo: [
            NSLocalizedDescriptionKey:
                "no hay un nombre libre para esa copia "
                + "y su manifiesto"])
    }

    /// La copia ya copiada, renombrada si su
    /// manifiesto hermano está ocupado (copiar a otro
    /// usuario: el destino lo eligió copiarAtomico
    /// sin mirar el manifiesto).
    private func destinoConManifiestoLibre(
        destino: URL, en carpeta: URL) throws -> URL {
        if manifiestoLibre(destino) { return destino }
        let nombre = destino.lastPathComponent
        var desde = 2 // r170 (06-6): sin reescanear sufijos
        for _ in 0..<1100 where desde <= 1001 {
            let (candidato, numero) = try destinoLibreNumero(
                en: carpeta, nombre: nombre, desde: desde)
            if manifiestoLibre(candidato) {
                try FileManager.default.moveItem(
                    at: destino, to: candidato)
                return candidato
            }
            desde = numero.map { max(2, $0 + 1) } ?? 1001
        }
        for _ in 0..<100 {
            let candidato = try destinoLibre(
                en: carpeta,
                nombre: "\(nombre)-"
                    + String(UUID().uuidString.prefix(8)))
            if manifiestoLibre(candidato) {
                try FileManager.default.moveItem(
                    at: destino, to: candidato)
                return candidato
            }
        }
        // r117 (06-5): el UUID entero también aquí, como
        // r116 06-2 dejó en destinoLibreConManifiesto: sin él,
        // 100 colisiones del sufijo corto (o el truncado a 255
        // bytes haciendo coincidir dos) tiraban la copia ya
        // hecha a otro usuario en vez de buscar otro nombre.
        for _ in 0..<100 {
            let candidato = try destinoLibre(
                en: carpeta,
                nombre: "\(nombre)-\(UUID().uuidString)")
            if manifiestoLibre(candidato) {
                try FileManager.default.moveItem(
                    at: destino, to: candidato)
                return candidato
            }
        }
        throw NSError(domain: "Partidas", code: 14,
                      userInfo: [
            NSLocalizedDescriptionKey:
                "no hay un nombre libre para esa copia "
                + "y su manifiesto"])
    }

    /// La copia del original contra su manifiesto
    /// (SaveStore.source/readManifest): cada archivo con su
    /// SHA-256 y tamaño y cada carpeta, por ruta relativa.
    /// Sin esto, una copia de Android dañada o truncada al
    /// copiarla se restauraba encima de la viva diciendo
    /// «restaurada», y el manifiesto se tiraba al
    /// desenvolver sin mirarlo. Una diferencia es copia
    /// dañada y no se restaura, como el original.
    /// Devuelve el layout del manifiesto (SaveStore:
    /// 1 = los archivos de la partida a secas, ≥2 =
    /// main/ y device/ dentro), que manda qué se
    /// restaura; sin fila layout es 1, como readManifest.
    private func verificarManifiesto(carpeta: URL,
                                     manifiesto: URL) throws -> Int {
        func danada(_ porque: String) -> NSError {
            NSError(domain: "Partidas", code: 14, userInfo: [
                NSLocalizedDescriptionKey:
                    "esa copia no casa con su manifiesto ("
                    + porque + "): está dañada y no se ha "
                    + "restaurado nada"])
        }
        guard let datos = datosSinEnlaceAcotado(
                  manifiesto, maximo: 32 << 20), // r125 (06-7)
              let textoCrudo = String(data: datos, encoding: .utf8)
        else { throw danada("el manifiesto no se puede leer") }
        // Saltos contados sobre los bytes antes de partir:
        // 32 MiB de «x\n» son 16,7 millones de líneas que
        // lineasFisicas materializaba enteras (y el bucle
        // de filas las recorría sin que el tope de
        // entradas saltara, porque una fila desconocida se
        // salta), congelando o matando la app al restaurar
        // una copia artesanal. Una copia buena trae como
        // mucho 100.000 entradas más cabecera y filas de
        // metadatos; 200.000 deja margen a filas futuras.
        // CRLF cuenta un salto, como readAllLines.
        var saltos = 0
        var anterior: UInt8 = 0
        for byte in datos {
            if byte == 0x0D || (byte == 0x0A && anterior != 0x0D) {
                saltos += 1
                if saltos > 200_000 {
                    throw danada("demasiadas líneas en el manifiesto")
                }
            }
            anterior = byte
        }
        // BOM al copiarlo por Windows: la cabecera no
        // casaba y una copia buena se rechazaba dañada.
        let texto = textoCrudo.hasPrefix("\u{FEFF}")
            ? String(textoCrudo.dropFirst()) : textoCrudo
        // Líneas físicas como readAllLines del original:
        // CRLF y CR suelto cortan (split(separator: "\n")
        // no corta en CRLF, un solo Character, y un
        // manifiesto con saltos CR era una sola línea y
        // la copia buena se rechazaba dañada, r46). Sin
        // .newlines: U+2028 en una ruta no es un salto
        // para readAllLines tampoco.
        // En trozos (r92): copiar cada línea/campo
        // retenía una ruta de megas en el mapa antes
        // de juzgarla, y removeFirst desplazaba el
        // array de hasta 200.000 líneas.
        var lineas = TrozosFisicosPerezosos(texto) // r174 (06-4)
        guard lineas.next() == "# nxnative save backup 1"
        else { throw danada("no es un manifiesto de copia") }
        // Ruta juzgada antes de insertarla: el bucle
        // posterior sobre quiere.keys ya no hace
        // falta. Con varios defectos puede salir
        // este aviso antes que otro posterior; la
        // copia se rechaza igual.
        func rutaJuzgada(_ ruta: Substring) throws
            -> String {
            // r144 (06-3): un componente de más de 255
            // bytes o con controles (NUL incluido) no
            // puede existir en disco; pasaba el juicio y
            // la copia moría como «falta esa ruta» en vez
            // de ruta imposible, como ya exigen la
            // extracción companion y el validador ZIP.
            // r154 (06-5): utf8.count, hasPrefix, contains,
            // unicodeScalars y split re-recorrían la ruta
            // (hasta 100.000 filas) y el split materializaba
            // los componentes. Una pasada por bytes, mismos
            // veredictos (controles solo <0x20 y 0x7F, como
            // el juicio de escalares; U+0080-009F pasan) y
            // mismo aviso sin el detalle si pasa de 1.024.
            var total = 0
            var largo = 0
            var puntos = 0
            var valida = true
            for byte in ruta.utf8 {
                total += 1
                if total > 1024 {
                    throw danada("una ruta imposible")
                }
                if byte < 0x20 || byte == 0x7F
                    || byte == 0x5C {
                    valida = false
                    break
                }
                if byte == 0x2F {
                    if largo == 0 || largo > 255
                        || (largo <= 2 && puntos == largo) {
                        valida = false
                        break
                    }
                    largo = 0
                    puntos = 0
                } else {
                    largo += 1
                    if byte == 0x2E { puntos += 1 }
                }
            }
            guard valida, largo > 0, largo <= 255,
                  !(largo <= 2 && puntos == largo)
            else {
                throw danada("una ruta imposible: "
                    + textoSeguroAcotado(String(ruta),
                                         maximo: 128))
            }
            return String(ruta)
        }
        var layout = 1
        var layoutVisto = false
        // claveAPFS(ruta) -> («d» o «f <sha> <bytes>»,
        // ruta tal cual para el aviso), como sus
        // entries. Por clave y no por cadena exacta
        // (r103, 06-8): manifiesto compuesto y
        // archivos descompuestos (zip de macOS, copia
        // por Windows) son los mismos en APFS y la
        // copia buena se rechazaba «falta café/…»; y
        // dos filas que solo difieren en forma/caja
        // ahora chocan como repetidas, no una falta.
        var quiere: [String: (valor: String, ruta: String)] = [:]
        // r139 (06-4): a lo sumo una entrada por línea del manifiesto.
        // r177 (06-9): quiere/tiene reservaban para las
        // 100.000 lineas aunque pocas sean filas validas o
        // esten en disco.
        quiere.reserveCapacity(min(saltos, 8192))
        for linea in lineas
        where !linea.isEmpty {
            // maxSplits: la fila buena trae como mucho 4
            // campos; sin él, una línea artesanal de
            // 32 MiB de tabuladores materializaba decenas
            // de millones de campos antes de que el
            // guard de c.count la rechazara (r66). Con
            // más campos c.count pasa de 4 y el veredicto
            // es el mismo (f/d/layout se juzgan igual).
            let c = linea.split(separator: "\t", maxSplits: 4,
                                omittingEmptySubsequences: false)
            if c[0] == "f" {
                // r154 (06-5): allSatisfy por grafemas
                // segmentaba el sha de cada fila; por bytes.
                guard c.count == 4, c[1].utf8.prefix(65).count == 64, // r164 (06-6)
                      c[1].utf8.allSatisfy({
                          ($0 >= 48 && $0 <= 57)
                              || ($0 >= 65 && $0 <= 70)
                              || ($0 >= 97 && $0 <= 102)
                      }),
                      let bytes = Int(c[2]), bytes >= 0,
                      String(bytes) == c[2]
                else { throw danada("una fila de archivo imposible") }
                // Una ruta repetida con otra huella/tamaño
                // no la tapa la última fila: el manifiesto
                // se contradice y la copia está dañada.
                let ruta = try rutaJuzgada(c[3])
                // r147 (06-3): la clave se plegaba dos veces
                // por fila (buscar e insertar).
                let claveRuta = ModKits.claveAPFS(ruta)
                // r166 (06-6): buscar e insertar hasheaban la
                // clave dos veces por fila (100.000); updateValue
                // una, y si repetía se lanza igual (quiere se
                // descarta con el throw).
                guard quiere.updateValue(
                    ("f \(c[1]) \(bytes)", ruta),
                    forKey: claveRuta) == nil else {
                    throw danada("una ruta repetida en el manifiesto")
                }
                // Sin bajar a minúsculas: un SHA en
                // mayúsculas difiere del calculado, como
                // el diff del original (copia dañada).
            } else if c[0] == "layout" {
                // Con campos de más o sin valor (r110, 06-4)
                // caía en «fila desconocida que se salta» y la
                // copia se aplicaba como layout 1: una de
                // layout 2 acababa con main/ y device/ dentro
                // de la viva en vez de repartidos.
                guard c.count == 2
                else { throw danada("una fila layout imposible") }
                // Integer.parseInt del original: una fila
                // layout mal formada no es una fila que se
                // salta, es un manifiesto que no vale.
                // Dígitos Unicode Nd incluidos, como
                // parseInt: con la regex ASCII un layout
                // con dígitos arábigos valía allí y la
                // copia salía dañada aquí (r53).
                // Una sola fila y 1 o 2 (r109, 06-6):
                // repetida ganaba la última y un 999 se
                // aplicaba como layout 2.
                guard !layoutVisto,
                      let valor = ModKits.enteroJava(
                        c[1], bits: 32),
                      valor == 1 || valor == 2
                else { throw danada("una fila layout imposible") }
                layoutVisto = true
                layout = Int(valor)
            } else if c[0] == "d" {
                guard c.count == 2 else {
                    throw danada("una fila de carpeta imposible")
                }
                let ruta = try rutaJuzgada(c[1])
                let claveRuta = ModKits.claveAPFS(ruta) // r147 (06-3)
                guard quiere.updateValue(("d", ruta), // r166 (06-6)
                                         forKey: claveRuta) == nil else {
                    throw danada("una ruta repetida en el manifiesto")
                }
            }
            // layout/source/user/files/bytes y filas de una
            // versión posterior se saltan, como readManifest.
            guard quiere.count <= 100_000 else {
                throw danada("demasiadas entradas")
            }
        }
        var tiene: [String: (valor: String, ruta: String)] = [:]
        // r139 (06-4): se compara contra quiere; mismo orden de tamaño.
        tiene.reserveCapacity(min(quiere.count, 8192)) // r177 (06-9)
        var bytesVerificados = 0
        var lecturaIncompleta = false
        guard let enumerador = FileManager.default.enumerator(
            at: carpeta, includingPropertiesForKeys: [
                .isSymbolicLinkKey, .isRegularFileKey,
                .isDirectoryKey, .fileSizeKey],
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            }) else {
            throw danada("no se pudo leer la carpeta de la copia")
        }
        var examinados = 0
        // r154 (06-5): el corte del relativo (utf8.count y
        // hasSuffix de la carpeta) se recalculaba por hijo
        // (hasta 100.000); una vez, mismo corte.
        // r162 (06-5): carpeta.path se construía dos veces
        // (count y hasSuffix); una, y la barra por el
        // último byte. Gemelos en corteFirma/corteNombres.
        let rutaCarpeta = carpeta.path
        let corteRelativo = rutaCarpeta.utf8.count
            + (rutaCarpeta.utf8.last == 47 ? 0 : 1)
        while let hijo = enumerador.nextObject() as? URL {
            examinados += 1
            guard examinados <= 100_000 else {
                throw danada("demasiados archivos")
            }
            let relativo = String( // r125 (06-2): por bytes
                decoding: hijo.path.utf8.dropFirst(
                    corteRelativo),
                as: UTF8.self)
            // r147 (06-3): un relativo de disco de más de
            // 1024 bytes nunca casa con una ruta del
            // manifiesto (juzgada a ese tope); se hasheaba
            // el archivo entero y se retenía su clave
            // plegada antes del veredicto «sobra». Mismo
            // rechazo, antes de leer.
            guard relativo.utf8.prefix(1025).count <= 1024 else { // r165 (06-9)
                throw danada("sobra " + textoSeguroAcotado(
                    relativo, maximo: 128))
            }
            let claveRelativo = ModKits.claveAPFS(relativo)
            let v = try? hijo.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isRegularFileKey,
                .isDirectoryKey, .fileSizeKey])
            guard v?.isSymbolicLink != true else {
                throw danada(textoSeguroAcotado(relativo, maximo: 128) + " es un enlace") // r117 (06-6)
            }
            if v?.isDirectory == true {
                // Dos en disco que pliegan a la misma
                // clave son ambiguos, como en el
                // manifiesto: no se queda uno.
                guard tiene.updateValue(("d", relativo), // r166 (06-6)
                                        forKey: claveRelativo) == nil
                else {
                    throw danada(
                        textoSeguroAcotado(relativo, maximo: 128)
                        + " está repetida en otra "
                        + "forma Unicode o caja") // r117 (06-6)
                }
            } else if v?.isRegularFile == true {
                // r149 (06-1): lo que ya se sabe que sobra,
                // difiere o está repetido no se lee ni se
                // hashea entero antes del veredicto (hasta
                // 4 GiB leídos para un rechazo sabido por
                // nombre, tipo o tamaño; r147 solo adelantó
                // el relativo imposible). Mismos mensajes;
                // con varios defectos puede salir este aviso
                // antes que otro, la copia se rechaza igual.
                // Sin tamaño en disco se hashea como antes.
                guard tiene[claveRelativo] == nil else {
                    throw danada(
                        textoSeguroAcotado(relativo, maximo: 128)
                        + " está repetida en otra "
                        + "forma Unicode o caja")
                }
                guard let esperado = quiere[claveRelativo]
                else {
                    throw danada("sobra "
                        + textoSeguroAcotado(relativo,
                                             maximo: 128))
                }
                // r199 (06-5): valor esperado en el
                // juicio de carpeta, el corte y el
                // subrango, por archivo del manifiesto.
                let valorEsperado = esperado.valor
                if valorEsperado == "d" {
                    throw danada(textoSeguroAcotado(
                        esperado.ruta, maximo: 128) + " difiere")
                }
                // r154 (06-5): split materializaba los
                // campos del valor por archivo; el último
                // campo es el tras el último espacio (el
                // valor es «f <sha> <bytes>», sin espacios
                // finales ni dobles que split omitiera).
                if let tamanoDisco = v?.fileSize,
                   let espacio = valorEsperado
                       .lastIndex(of: " "),
                   let bytesEsperados = Int(
                       valorEsperado[
                           valorEsperado.index(
                               after: espacio)...]),
                   tamanoDisco != bytesEsperados {
                    throw danada(textoSeguroAcotado(
                        esperado.ruta, maximo: 128) + " difiere")
                }
                // En flujo: un archivo de partida puede
                // pesar cientos de MiB y cargarlo entero
                // solo para su huella era memoria regalada.
                guard let lector = ModKits.lectorRegular(
                    hijo) else {
                    // r118 (06-7): as the r117 (06-6) sites
                    // around it -- relativo whole, controls
                    // and all, in the message.
                    throw danada(
                        textoSeguroAcotado(relativo, maximo: 128)
                        + " no se puede leer")
                }
                var huella = SHA256()
                var bytes = 0
                do {
                    while let trozo = try lector.read(
                        upToCount: 1 << 16), !trozo.isEmpty {
                        huella.update(data: trozo)
                        bytes += trozo.count
                        // r112 (06-6): idem al verificar; una
                        // copia pasa de 4 GiB no es partida.
                        if bytes > (4 << 30) - bytesVerificados {
                            try? lector.close()
                            throw danada("pasa de 4 GiB")
                        }
                    }
                } catch let error as NSError
                    where error.domain == "Partidas" {
                    throw error
                } catch {
                    try? lector.close()
                    throw danada(
                        textoSeguroAcotado(relativo, maximo: 128)
                        + " no se puede leer")
                }
                bytesVerificados += bytes
                try? lector.close()
                let sha = ModKits.hexMinusculas(
                    huella.finalize())
                // La repetida ya se juzgó antes de hashear
                // (r149, 06-1).
                tiene[claveRelativo] =
                    ("f \(sha) \(bytes)", relativo)
            } else {
                throw danada(
                    textoSeguroAcotado(relativo, maximo: 128)
                    + " no es archivo ni carpeta")
            }
        }
        guard !lecturaIncompleta else {
            throw danada("no se pudo leer la copia completa")
        }
        // r151 (06-2): ordenar las hasta 100.000 claves (prefijo
        // común largo, comparaciones caras) solo para nombrar el
        // primer defecto en orden. La menor clave que falla se
        // halla en una pasada, con el mismo mensaje exacto.
        // r188 (06-1): el mensaje seguro se construia por cada
        // clave que fallaba (hasta 100.000) y solo sale el de
        // la menor; se guarda ruta/tipo y se construye una vez.
        var defecto: (clave: String, ruta: String,
                      difiere: Bool)?
        for (clave, esperado) in quiere {
            let difiere: Bool?
            if let valor = tiene[clave] {
                difiere = valor.valor == esperado.valor
                    ? nil : true
            } else {
                difiere = false
            }
            if let difiere,
               defecto == nil || clave < defecto!.clave {
                defecto = (clave, esperado.ruta, difiere)
            }
        }
        if let defecto {
            throw danada(defecto.difiere
                ? textoSeguroAcotado( // r117 (06-6)
                    defecto.ruta, maximo: 128) + " difiere"
                : "falta " // r117 (06-6)
                    + textoSeguroAcotado(
                        defecto.ruta, maximo: 128))
        }
        // Sin segunda pasada si no puede sobrar (r92): quiere ya
        // casó entero con tiene y con el mismo número de
        // entradas no queda ninguna fuera.
        if tiene.count != quiere.count {
            var sobra: (clave: String, ruta: String)?
            for (clave, valor) in tiene where quiere[clave] == nil {
                if sobra == nil || clave < sobra!.clave {
                    sobra = (clave, valor.ruta)
                }
            }
            if let sobra {
                throw danada("sobra " + textoSeguroAcotado( // r117 (06-6)
                    sobra.ruta, maximo: 128))
            }
        }
        return layout
    }

    /// El layout del manifiesto manda, como
    /// SaveStore.source: con ≥2 solo main/ y device/
    /// son la partida (un extra/ verificado en el
    /// manifiesto entraba en la viva aquí y allí se
    /// queda fuera), y con <2 los archivos son la
    /// raíz viva tal cual (una única carpeta main/ no
    /// es el layout: desenvolverla dejaba la partida
    /// un nivel más arriba que en el original). Lo
    /// comparten el par importado y la copia propia
    /// con manifiesto hermano (r104, 06-1).
    private func aplicarLayoutManifiesto(
        _ temporal: URL, layout: Int) throws {
        let fm = FileManager.default
        if layout >= 2 {
            var hayParte = false
            for hijo in try hijosPartida(temporal) {
                // r153 (06-6): lowercased() entero por hijo
                // (hasta 100.000) para casar «main»/
                // «device»: lo que baja a esas palabras
                // ASCII tiene 4 o 6 bytes UTF-8, y solo
                // entonces se baja. Mismo veredicto y
                // mismo «bajo» en el aviso. Gemelo en el
                // layout main/device de abajo.
                let nombre = hijo.lastPathComponent
                let bajo = Self.bajoMainDevice(nombre) // r162 (06-1)
                if bajo == "main" || bajo == "device" {
                    guard esCarpeta(hijo) else {
                        throw NSError(
                            domain: "Partidas", code: 14,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "esa copia trae «\(bajo)» "
                                    + "como archivo, no como "
                                    + "carpeta de partida: no "
                                    + "se ha restaurado nada"])
                    }
                    hayParte = true
                } else {
                    // Extra verificado fuera de
                    // main/device (r108, 06-9): se
                    // borraba del temporal en
                    // silencio y lo restaurado no
                    // era lo que el manifiesto
                    // decía. Copia dañada, como el
                    // resto del layout.
                    throw NSError(
                        domain: "Partidas", code: 14,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "esa copia trae «"
                                + textoSeguroAcotado(
                                    nombre, // r188 (06-8): ya pedido arriba
                                    maximo: 128)
                                + "» fuera de main/ y "
                                + "device/: no se ha "
                                + "restaurado nada"])
                }
            }
            guard hayParte else {
                throw NSError(domain: "Partidas", code: 14,
                              userInfo: [
                                NSLocalizedDescriptionKey:
                                    "esa copia no trae main/ ni "
                                    + "device/: no se ha "
                                    + "restaurado nada"])
            }
        } else {
            // Envuelto en main/ para que restaurar lo
            // tome como la raíz viva que es.
            let paso = temporal.appendingPathComponent(
                ".envolver-\(UUID().uuidString)",
                isDirectory: true)
            try fm.createDirectory(
                at: paso, withIntermediateDirectories: true)
            // r167 (06-2): paso.lastPathComponent y el
            // del hijo se pedían por hijo (100.000).
            let nombrePaso = paso.lastPathComponent
            for hijo in try hijosPartida(temporal) {
                let nombreHijo = hijo.lastPathComponent
                if nombreHijo != nombrePaso {
                    try fm.moveItem(
                        at: hijo,
                        to: paso.appendingPathComponent(
                            nombreHijo))
                }
            }
            try fm.moveItem(
                at: paso,
                to: temporal.appendingPathComponent(
                    "main", isDirectory: true))
        }
    }

    /// Deshace el envoltorio en `temporal` (ver arriba).
    private func desenvolver(_ temporal: URL, propia: Bool = false,
                             trabajo: TrabajoPartidas) throws {
        let fm = FileManager.default
        func subir(_ envoltorio: URL) throws {
            // Mover a un temporal hermano: subir en sitio
            // pisaría un archivo del mismo nombre de fuera.
            let paso = temporal.appendingPathComponent(
                ".subir-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: envoltorio, to: paso)
            // r167 (06-2): gemelo en subir.
            let nombrePaso = paso.lastPathComponent
            for hijo in try hijosPartida(temporal)
            where hijo.lastPathComponent != nombrePaso {
                try fm.removeItem(at: hijo)
            }
            for hijo in try hijosPartida(paso) {
                try fm.moveItem(
                    at: hijo,
                    to: temporal.appendingPathComponent(
                        hijo.lastPathComponent))
            }
            try fm.removeItem(at: paso)
        }
        let lista = try hijosPartida(temporal)
        // r150 (06-6): la lista puede traer 100.000 hijos y
        // esCarpeta (stat) y claveAPFS/plegadoAPFS se repetían por
        // hijo en cada filtro de abajo (manifiestos, candidatas,
        // buscar, main/device). El árbol no cambia hasta subir(),
        // que ya devuelve: caché por ruta y por nombre en esta
        // llamada, mismos veredictos.
        var carpetaCache: [String: Bool] = [:]
        // r177 (06-3): dos diccionarios reservaban para los
        // 100.000 hijos antes de saber cuantos se consultan.
        // r202 (06-2): min(lista.count, 1024) se
        // recalculaba en las dos reservas de cache;
        // una vez, mismas reservas.
        let reservaLista = min(lista.count, 1024)
        carpetaCache.reserveCapacity(reservaLista)
        func esCarpetaCache(_ url: URL) -> Bool {
            // r168 (06-1): el subscript con default de
            // r167 NO inserta al leer: la caché quedaba
            // vacía y esCarpeta (stat) se repetía por
            // hijo y pasada (100.000). Insertar de
            // verdad; mismo veredicto cacheado.
            let ruta = url.path
            if let guardado = carpetaCache[ruta] {
                return guardado
            }
            let valor = esCarpeta(url)
            carpetaCache[ruta] = valor
            return valor
        }
        var claveCache: [String: String] = [:]
        claveCache.reserveCapacity(reservaLista) // r177 (06-3), r202 (06-2)
        func claveCacheada(_ nombre: String) -> String {
            // r168 (06-1): gemelo; claveAPFS se repetía
            // por nombre y pasada sin cachear nada.
            if let guardada = claveCache[nombre] {
                return guardada
            }
            let valor = ModKits.claveAPFS(nombre)
            claveCache[nombre] = valor
            return valor
        }
        // Verificar la copia de Android antes de las heurísticas de
        // emulador. Si la carpeta se llama como el title ID, subirla
        // antes eliminaba el manifiesto sin llegar a comprobarlo.
        let sufijo = ".manifest.tsv"
        // «.manifeſt.tsv» también: sin plegar, el
        // manifiesto no se veía y la copia se restauraba
        // SIN verificar (r55).
        // r144 (06-4): una carpeta «copia.manifest.tsv»
        // junto a «copia/» no contaba como manifiesto
        // —se filtraban las carpetas— y el par se
        // restauraba sin verificar, con la carpeta del
        // manifiesto dentro de la viva. Con su carpeta
        // base al lado es el par de copia y verificar
        // lo rechaza dañado; sola, sigue siendo una
        // carpeta de partida con nombre raro.
        // r154 (06-4): clavesConBase stat-eaba y plegaba
        // cada carpeta de la lista (hasta 100.000) y
        // concatenaba clave+sufijo por carpeta, antes de
        // saber si había manifiesto; y el filtro plegaba
        // cada nombre entero para mirar el sufijo. Primero
        // los candidatos por la cola plegada; el conjunto
        // solo si algún candidato es carpeta (lo único que
        // lo consulta), con los mismos veredictos.
        // r168 (06-3): dos filter materializaban los
        // candidatos y se juzgaba la lista entera
        // (100.000) aunque el veredicto solo distingue
        // cero/uno/varios manifiestos; una pasada que
        // para en el segundo, mismo veredicto y mismo
        // manifiesto cuando hay uno.
        // r175 (06-1): filter+map+Set materializaba dos arrays de
        // hasta 100.000 y concatenaba clave+sufijo por carpeta;
        // basta el conjunto de claves base y recortar el sufijo
        // del candidato (si clave(base)+sufijo == clave(candidato),
        // esta termina en el sufijo y la base es el recorte).
        var clavesBase: Set<String>?
        var manifiestos: [URL] = []
        // r186 (06-2): lastPathComponent se pedía
        // en el where y otra vez para la clave del
        // candidato carpeta; nombre una vez.
        for hijo in lista {
            let nombreHijo = hijo.lastPathComponent
            guard ModKits.sufijoPlegadoAPFS(
                nombreHijo, sufijo) else { continue }
            let esManifiesto: Bool
            if !esCarpetaCache(hijo) {
                esManifiesto = true
            } else {
                if clavesBase == nil {
                    var bases: Set<String> = []
                    bases.reserveCapacity(
                        min(lista.count, 1024)) // r182 (06-7)
                    for otro in lista
                    where esCarpetaCache(otro) {
                        bases.insert(claveCacheada(
                            otro.lastPathComponent))
                    }
                    clavesBase = bases
                }
                let claveCandidato = claveCacheada(
                    nombreHijo)
                esManifiesto = claveCandidato
                        .hasSuffix(sufijo)
                    && clavesBase!.contains(String(
                        // r186 (06-6): sufijo.count
                        // contaba grafemas por candidato;
                        // «.manifest.tsv» son 13.
                        claveCandidato.dropLast(13)))
            }
            if esManifiesto {
                manifiestos.append(hijo)
                if manifiestos.count > 1 { break }
            }
        }
        if !manifiestos.isEmpty {
            guard manifiestos.count == 1, let manifiesto = manifiestos.first else {
                throw NSError(domain: "Partidas", code: 14, userInfo: [
                    NSLocalizedDescriptionKey:
                        "hay varias copias con manifiesto: elige una sola"])
            }
            // Sin distinguir caja ni forma Unicode, como
            // el sufijo y como APFS: carpeta «café» con la
            // é descompuesta + «café.manifest.tsv» con la
            // é compuesta se rechazaba por «falta la
            // carpeta» siendo el mismo par (r44). Dos que
            // solo difieran en caja o forma (zip de Linux)
            // son ambiguas: no se elige una.
            // r124 (06-2): el nombre no se corta del nombre
            // sin plegar -- una ligadura que forma el sufijo
            // («copia.maniﬀest.tsv», ﬀ = ff) tiene un grafema
            // menos y dropLast(sufijo.count) se comía el
            // último carácter de la base, así que su carpeta
            // no casaba nunca. Se casa la clave entera:
            // clave(carpeta) + sufijo == clave(manifiesto).
            let claveManifiesto = claveCacheada(
                manifiesto.lastPathComponent)
            // r153 (06-8): la concatenación clave+sufijo
            // asignaba una cadena por hijo de la lista
            // (hasta 100.000) para comparar con la del
            // manifiesto. Si la clave del manifiesto
            // termina en el sufijo (el caso del par), la
            // base es su corte y se compara sin asignar;
            // si no, la comparación original intacta.
            let baseManifiesto = claveManifiesto
                .hasSuffix(sufijo)
                ? String(claveManifiesto
                    .dropLast(13)) : nil // r186 (06-6)
            // r168 (06-4): gemelo; solo cero/una/varias
            // carpetas para el manifiesto se distinguen
            // y el filter plegaba los 100.000 nombres.
            var candidatas: [URL] = []
            for hijo in lista
            where (baseManifiesto.map { base in
                claveCacheada(hijo.lastPathComponent)
                    == base
            } ?? (claveCacheada(hijo.lastPathComponent)
                + sufijo == claveManifiesto))
                && esCarpetaCache(hijo) {
                candidatas.append(hijo)
                if candidatas.count > 1 { break }
            }
            guard candidatas.count == 1,
                  let carpeta = candidatas.first else {
                throw NSError(domain: "Partidas", code: 14, userInfo: [
                    NSLocalizedDescriptionKey: candidatas.isEmpty
                        ? "falta la carpeta que corresponde al manifiesto"
                        : "hay dos carpetas para el manifiesto "
                            + "que solo difieren en mayúsculas o "
                            + "forma Unicode: deja una sola"])
            }
            let layout = try verificarManifiesto(
                carpeta: carpeta, manifiesto: manifiesto)
            try subir(carpeta)
            try aplicarLayoutManifiesto(
                temporal, layout: layout)
            return
        }
        // Las copias locales anteriores, sin main/, ya contenían
        // exactamente la raíz del juego. Tampoco en ellas se debe
        // quitar una carpeta única como si fuera de un emulador.
        if propia { return }
        // Árbol de emulador: carpeta de este title ID bajo
        // nand/user/save/000…/<usuario>/ (EmulatorSave).
        // ASCII: la carpeta ya lleva guarda ASCII (r52),
        // pero el título fabricado con uppercased() de un
        // juegoID con ligadura casaba con la carpeta real
        // «…FF» y restauraba la partida de otro juego
        // sobre la viva (r54).
        // Acotado (r91): se compara con carpetas
        // (≤255 bytes) y se interpola en avisos; un
        // juegoID guardado de megas se copiaba
        // entero y salía entero en el mensaje.
        let titulo: String? = juegoID.utf8.prefix(256).count <= 255 // r165 (06-2): juegoID guardado contado entero
            ? mayusculasASCII(juegoID) : nil
        let tituloTexto = titulo
            ?? textoAcotado(juegoID, maximo: 64)
        let bytesTitulo = titulo?.utf8.count ?? -1 // r168 (06-10)
        // Por bytes y sin plegar de más (r93): dos
        // regex compiladas y un plegado APFS por
        // carpeta hija (la lista puede traer miles)
        // para nombres que casi nunca son camino;
        // el camino plegado más largo es «saves» y
        // el hex, 32: pasado eso no casa nada.
        func esTitulo(_ nombre: String) -> Bool {
            ModKits.esHexASCII(nombre, minimo: 16,
                               maximo: 16)
                && nombre != "0000000000000000"
        }
        func esCamino(_ nombre: String) -> Bool {
            if nombre == "0000000000000000" { return true }
            if ModKits.esHexASCII(nombre, minimo: 32,
                                  maximo: 32) {
                return true
            }
            guard nombre.utf8.count <= 32 else {
                return false
            }
            // «ſave»/«ſaves» del árbol de emulador (r55).
            let bajo = ModKits.plegadoAPFS(nombre)
            return bajo == "nand" || bajo == "user"
                || bajo == "save" || bajo == "saves"
        }
        var encontradas: [URL] = []
        // r177 (06-4): reservaba para los 100.000 hijos aunque
        // solo entren carpetas de este juego a profundidad <6.
        encontradas.reserveCapacity(min(lista.count, 1024))
        var otrosJuegos = 0
        func buscar(_ hijos: [URL], _ profundidad: Int) throws {
            guard profundidad < 6 else { return }
            for hijo in hijos where esCarpetaCache(hijo) {
                // Solo ASCII antes de subir (r52):
                // uppercased() expande «\u{FB00}» a «FF»
                // y una carpeta con ligadura contaba
                // como la partida de este juego (se
                // restauraba sobre la viva) donde el
                // original la ve otra carpeta.
                // r153 (06-5): lastPathComponent se pedía
                // hasta tres veces por carpeta y
                // uppercased() se calculaba también sin
                // título o con otro largo (un nombre ASCII
                // en mayúsculas conserva su largo: con
                // distinto largo nunca casa). Nombre una
                // vez y mayúsculas solo si puede casar.
                let nombre = hijo.lastPathComponent
                // r163 (06-4): uppercased() copiaba el
                // nombre por hijo; ya es ASCII y del
                // mismo largo que el título, así que
                // basta plegar a-z por bytes.
                // r168 (06-10): sin título se escaneaba
                // el nombre entero igual y titulo.utf8
                // .count se recontaba por hijo; título
                // primero y su cuenta una vez (arriba).
                if let titulo,
                   nombre.utf8.count == bytesTitulo,
                   nombre.utf8.allSatisfy({ $0 < 0x80 }),
                   nombre.utf8.lazy.map({
                       $0 >= 97 && $0 <= 122 ? $0 - 32 : $0
                   }).elementsEqual(titulo.utf8) {
                    if tieneArchivos(hijo, trabajo: trabajo) { encontradas.append(hijo) }
                } else if esTitulo(nombre) {
                    otrosJuegos += 1
                } else if esCamino(nombre) {
                    try buscar(hijosPartida(hijo), profundidad + 1)
                }
            }
        }
        // <titleID>/ + <titleID>_device/ es la pareja de Android.
        // Subir solo la primera como partida del emulador descartaba
        // los datos de dispositivo antes de reconocer la pareja.
        // ASCII antes de subir, como en buscar: la
        // pareja con ligadura «\u{FB00}» no es la
        // pareja <title ID>/<title ID>_device.
        // r163 (06-5): lastPathComponent se pedía cuatro
        // veces y uppercased() copiaba ambos nombres
        // para un Set de dos; nombres una vez y plegado
        // ASCII por bytes (ya juzgados ASCII), mismo
        // veredicto en cualquier orden.
        let parejaTitulo: Bool = {
            // r198 (06-7): sin titulo se pagaban los
            // dos stat de esCarpetaCache igual.
            guard lista.count == 2, let titulo,
                  lista.allSatisfy({ esCarpetaCache($0) })
            else { return false }
            let nombres = lista.map(\.lastPathComponent)
            guard nombres.allSatisfy({
                $0.utf8.allSatisfy { $0 < 0x80 }
            }) else { return false }
            func sube(_ nombre: String,
                      igualA esperado: String) -> Bool {
                // r197 (06-7): utf8.count recorria el
                // nombre entero (artesanal, largo) antes
                // de comparar; elementsEqual para en el
                // primer byte distinto o al acabar el
                // esperado, mismo juicio.
                nombre.utf8.lazy.map({
                    $0 >= 97 && $0 <= 122 ? $0 - 32 : $0
                }).elementsEqual(esperado.utf8)
            }
            let dispositivo = titulo + "_DEVICE"
            // r202 (06-3): nombres[0]/[1] se reindexaban
            // en las dos orientaciones de la pareja;
            // una vez cada uno, mismo veredicto.
            let primerNombre = nombres[0]
            let segundoNombre = nombres[1]
            return (sube(primerNombre, igualA: titulo)
                        && sube(segundoNombre,
                                igualA: dispositivo))
                || (sube(segundoNombre, igualA: titulo)
                        && sube(primerNombre,
                                igualA: dispositivo))
        }()
        if !parejaTitulo { try buscar(lista, 0) }
        // La de dispositivo del emulador (usuario todo ceros)
        // no es la de un usuario: fuera de las candidatas
        // (EmulatorSave no la ofrece).
        // r163 (06-6): el literal de 32 ceros se
        // construía por candidata; constante, mismo juicio.
        // r167 (06-9): la carpeta padre se construía
        // y su nombre se pedía en el filtro y otra
        // vez en el conjunto de usuarios por
        // candidata; una vez, mismo orden.
        // r169 (06-2): filter+map y, abajo, otro filter
        // sobre encontradas para los usuarios; una pasada
        // con los índices, mismo orden.
        // r177 (06-5): padres copiaba el nombre padre de cada
        // encontrada y candidatas copiaba las URL; solo mandan
        // los indices y el padre de las candidatas.
        // r204 (06-7): min(encontradas.count, 1024)
        // se recalculaba en las dos reservas de
        // candidatas del emulador; una vez.
        let reservaEncontradas = min(encontradas.count, 1024)
        var indicesCandidatas: [Int] = []
        indicesCandidatas.reserveCapacity(reservaEncontradas)
        var padresCandidatas: [String] = []
        padresCandidatas.reserveCapacity(reservaEncontradas)
        for i in encontradas.indices {
            let padre = encontradas[i]
                .deletingLastPathComponent()
                .lastPathComponent
            if padre
                != "00000000000000000000000000000000" {
                indicesCandidatas.append(i)
                padresCandidatas.append(padre)
            }
        }
        // Con más de una candidata no se elige la tocada
        // más recientemente en silencio (el original las
        // ofrece en una lista): de varios usuarios sería
        // restaurar la de otra persona, y del mismo
        // usuario —save/ y saves/, o <TITLE> y <title>—
        // la fecha es la de copia/extracción, no la de
        // juego, y la otra se perdía diciendo solo
        // «restaurada». Que elija la carpeta <title ID>.
        // r151 (06-9): el conjunto de usuarios solo se usa con
        // más de una candidata; se construía (URL padre y
        // minúsculas por candidata) también con cero o una.
        // r178 (06-9): map copiaba cada padre en minusculas
        // a un array antes del conjunto; directo, mismo conteo.
        var usuariosEmulador: Set<String> = []
        // r203 (06-3): indicesCandidatas.count se
        // releia en los dos juicios de mas de una
        // candidata y en el aviso; una vez.
        let cuentaCandidatas = indicesCandidatas.count
        if cuentaCandidatas > 1 { // r177 (06-5)
            usuariosEmulador.reserveCapacity(
                min(padresCandidatas.count, 1024))
            for padre in padresCandidatas {
                usuariosEmulador.insert(padre.lowercased())
            }
        }
        if cuentaCandidatas > 1 { // r177 (06-5), r203 (06-3)
            // r203 (06-2): usuariosEmulador.count se
            // leia en el juicio y en el plural del
            // aviso; una vez, mismo texto.
            let cuentaUsuariosEmulador = usuariosEmulador.count
            throw NSError(domain: "Partidas", code: 13, userInfo: [
                NSLocalizedDescriptionKey:
                    cuentaUsuariosEmulador > 1
                    ? "esa carpeta trae la partida de "
                        + plural(cuentaUsuariosEmulador, "usuario", "usuarios")
                        + " del "
                        + "emulador y no se elige una por ti: elige "
                        + "la carpeta \(tituloTexto) del usuario que "
                        + "jugó en el emulador"
                    : "esa carpeta trae "
                        + plural(cuentaCandidatas,
                                 "copia", "copias") // r270-08.2
                        + " de la partida de este juego del mismo "
                        + "usuario del emulador y no se elige una "
                        + "por ti: elige la carpeta \(tituloTexto) que "
                        + "quieres restaurar"])
        }
        if let primera = indicesCandidatas.first {
            try subir(encontradas[primera]) // r177 (06-5)
            return
        }
        if !encontradas.isEmpty, indicesCandidatas.isEmpty { // r177 (06-5)
            throw NSError(domain: "Partidas", code: 5, userInfo: [
                NSLocalizedDescriptionKey:
                    "esa carpeta solo trae la partida de "
                    + "dispositivo del emulador (usuario todo "
                    + "ceros), no la de un usuario: elige la "
                    + "carpeta \(tituloTexto) de tu usuario"])
        }
        if encontradas.isEmpty, otrosJuegos > 0,
           lista.allSatisfy({ esCarpetaCache($0) }) {
            throw NSError(domain: "Partidas", code: 4, userInfo: [
                NSLocalizedDescriptionKey:
                    "esa carpeta trae partidas de otros juegos "
                    + "y ninguna de este (\(tituloTexto)): elige la "
                    + "carpeta llamada \(tituloTexto) del usuario que "
                    + "jugó en el emulador"])
        }
        // main/ (+device/) ya es el layout de copia: se queda.
        // r152 (06-3): dos pasadas bajando cada nombre de la
        // lista (hasta 100.000 hijos); una, con el mismo
        // veredicto: hay main carpeta y todo es main/device
        // carpeta.
        var hayMainLayout = false
        var todoMainDevice = true
        for hijo in lista {
            let nombre = hijo.lastPathComponent
            let bajo = Self.bajoMainDevice(nombre) // r162 (06-1)
            // r190 (06-5): el stat iba antes de juzgar el
            // nombre; si no es main/device el layout ya no
            // vale sea lo que sea el hijo (hasta 100.000).
            guard bajo == "main" || bajo == "device" else {
                todoMainDevice = false
                break
            }
            let carpeta = esCarpetaCache(hijo)
            if bajo == "main", carpeta { hayMainLayout = true }
            if !carpeta {
                todoMainDevice = false
                // r169 (06-1): sin todoMainDevice el layout
                // ya no puede valer; se recorrían los hasta
                // 100.000 hijos igual. Mismo veredicto.
                break
            }
        }
        if hayMainLayout, todoMainDevice {
            return
        }
        // Otra disposición de Android: carpeta y hermana <nombre>_device.
        // r153 (06-7): carpetas filtraba la lista entera
        // (hasta 100.000) y solo se usa con dos hijos;
        // y el juicio de save/ plegaba cada nombre
        // buscando el primero cuando solo vale si hay
        // un único hijo. La cuenta manda primero.
        // r204 (06-8): lista.count/carpetas.count se
        // releian en el filtro, las claves y el juicio
        // de la pareja _device; una vez cada cuenta.
        let cuentaLista = lista.count
        let carpetas = cuentaLista == 2
            ? lista.filter { esCarpetaCache($0) } : []
        let cuentaCarpetas = carpetas.count
        // Sin distinguir mayúsculas ni forma Unicode:
        // «Partida» + «partida_DEVICE» es el mismo par en
        // este sistema de archivos, y «café» compuesta +
        // «café_device» descompuesta también (r44);
        // tratarlo como partida normal metía las dos
        // carpetas dentro de la viva.
        // r186 (06-9): claveCacheada y
        // lastPathComponent se repetían por
        // candidata y otra vez para el dispositivo;
        // claves de las dos una vez, mismo par.
        let clavesCarpetas = cuentaLista == 2 // r204 (06-8)
                && cuentaCarpetas == 2
            ? carpetas.map {
                claveCacheada($0.lastPathComponent)
              } : []
        if cuentaLista == 2, cuentaCarpetas == 2, // r204 (06-8)
           let indiceBase = carpetas.indices
               .first(where: { i in
                   !ModKits.plegadoAPFS(
                       carpetas[i].lastPathComponent)
                       .hasSuffix("_device")
                       && clavesCarpetas.contains(
                           clavesCarpetas[i] + "_device")
               }),
           let indiceDispositivo = clavesCarpetas
               .firstIndex(
                   of: clavesCarpetas[indiceBase]
                       + "_device") {
            let base = carpetas[indiceBase]
            let dispositivo = carpetas[indiceDispositivo]
            // A layout main/ + device/, que es lo que
            // restaurar sabe repartir.
            let pasoMain = temporal.appendingPathComponent(
                ".main-\(UUID().uuidString)", isDirectory: true)
            let pasoDevice = temporal.appendingPathComponent(
                ".device-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: base, to: pasoMain)
            try fm.moveItem(at: dispositivo, to: pasoDevice)
            try fm.moveItem(at: pasoMain, to: temporal
                .appendingPathComponent("main", isDirectory: true))
            try fm.moveItem(at: pasoDevice, to: temporal
                .appendingPathComponent("device", isDirectory: true))
            return
        }
        // save/ de un paquete de sincronización: solo si es
        // la única carpeta. Con otras carpetas al lado es
        // una partida que trae una subcarpeta save/, y
        // subirla borraba las demás de la copia restaurada.
        // r121 (06-8): solo carpeta no basta -- con archivos
        // al lado (una partida con save/ y su config en la
        // raíz) subirla borraba los demás en silencio. Como
        // la carpeta única de abajo: save/ a secas.
        // r198 (06-8): las dos ramas subian la unica
        // carpeta (save/ o cualquier otra); lista[0],
        // su plegado y su stat (dos veces si era
        // «save» sin ser carpeta) se pedian igual.
        if lista.count == 1, esCarpetaCache(lista[0]) {
            try subir(lista[0])
        }
    }

    /// Copia real a la carpeta de importadas del otro usuario y su
    /// registro; sin archivo no hay registro fingido.
    private func copiar(_ copia: CopiaPartida, a otro: Usuario) {
        ejecutarOperacion { vista, trabajo in
            vista.copiar(copia, a: otro, trabajo: &trabajo)
        }
    }

    private func copiar(_ copia: CopiaPartida, a otro: Usuario,
                        trabajo: inout TrabajoPartidas) -> String {
        // El destino puede haber desaparecido desde que
        // se pintó el menú (segunda ventana): copiarle
        // dejaba archivo y registro de un usuario que no
        // existe, invisibles en toda lista.
        guard trabajo.usuarios
            .contains(where: { $0.id == otro.id }) else {
            return "\(textoSeguroAcotado(otro.nombre, maximo: 128)) ya no existe: no se ha "
                + "copiado nada."
        }
        guard trabajo.copias.count < 10_000 else {
            return "Ya hay 10.000 copias guardadas, el tope del "
                + "estado: borra alguna antes de copiar."
        }
        guard let fuente = localizar(copia, trabajo: &trabajo) else {
            return "No se encuentra el archivo de «\(textoSeguroAcotado(copia.nombre, maximo: 128))»: "
                + "no se ha copiado nada a \(textoSeguroAcotado(otro.nombre, maximo: 128))."
        }
        guard !Self.esEnlace(fuente) else {
            return "«\(textoSeguroAcotado(copia.nombre, maximo: 128))» en importadas/ es un "
                + "enlace simbólico, no la copia: no se ha "
                + "copiado nada a \(textoSeguroAcotado(otro.nombre, maximo: 128))."
        }
        guard let carpeta = carpetaImportadas(usuarioID: otro.id) else {
            return "Sin carpeta de documentos: no se pudo copiar."
        }
        // El manifiesto de una copia propia viaja con
        // ella (r104, 06-1): si la fuente lo tiene se
        // lleva tal cual —generarlo de nuevo
        // blanquearía una copia tocada en Archivos— y
        // si es de antes de escribirlos se genera al
        // copiarla. Un manifiesto que es enlace o no
        // es archivo no se lleva ni se disimula.
        var manifiestoFuente: URL?
        // r188 (06-9): esCopiaPropia (tres comparaciones de
        // origen) se juzgaba aqui, al poner el manifiesto y
        // al registrar; una vez, misma marca.
        let copiaPropia = esCopiaPropia(copia)
        if copiaPropia, esCarpeta(fuente) {
            let hermano = manifiestoHermano(de: fuente)
            // r187 (06-5): esEnlace(hermano) (lstat) se
            // juzgaba en la condición y otra vez en el
            // guard; en todo camino se juzgaba al menos
            // una, así que una vez, mismo veredicto.
            let hermanoEsEnlace = Self.esEnlace(hermano)
            if FileManager.default.fileExists(
                   atPath: hermano.path)
                    || hermanoEsEnlace {
                // Con tope (r105, 06-7): se copiaba entero
                // un manifiesto plantado enorme; el lector
                // solo acepta hasta 32 MiB.
                guard !hermanoEsEnlace,
                      let valoresHermano = try? hermano
                          .resourceValues(forKeys: [
                              .isRegularFileKey, .fileSizeKey]),
                      valoresHermano.isRegularFile == true,
                      // r116 (06-3): tamaño nil no es 0 -- un
                      // manifiesto cuyo tamaño no se puede leer
                      // se copiaba entero sin el tope de 32 MiB.
                      let tamanoHermano = valoresHermano.fileSize,
                      tamanoHermano <= 32 << 20
                else {
                    return "El manifiesto de «\(textoSeguroAcotado(copia.nombre, maximo: 128))» "
                        + "es un enlace, no es un archivo o pasa "
                        + "de 32 MiB: no se ha copiado nada a "
                        + "\(textoSeguroAcotado(otro.nombre, maximo: 128))."
                }
                manifiestoFuente = hermano
            }
        }
        let accediendo = fuente.startAccessingSecurityScopedResource()
        defer { if accediendo { fuente.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(
                at: carpeta, withIntermediateDirectories: true)
            try barrerHuerfanos(
                en: carpeta, prefijo: ".parcial-",
                proteger: nombresRegistrados(
                    usuarioID: otro.id, trabajo: trabajo))
            let (destinoInicial, bytesCopia) = try copiarAtomico(
                fuente, en: carpeta,
                nombre: fuente.lastPathComponent)
            var destino = destinoInicial
            var manifiestoPuesto = false
            if copiaPropia, esCarpeta(destino) {
                do {
                    if let manifiestoFuente {
                        destino = try destinoConManifiestoLibre(
                            destino: destino, en: carpeta)
                        // r123 (06-8): copyItem que fallaba a
                        // mitad dejaba un manifiesto parcial
                        // huérfano (manifiestoPuesto solo se
                        // marcaba al acabar, y el catch no lo
                        // retiraba por no pisar uno aparecido).
                        // Leído con su tope ya juzgado (32 MiB)
                        // y puesto como los generados: atómico
                        // y sin pisar.
                        // r124 (06-7): la lectura era sin tope
                        // y el guard medía después de asignar --
                        // un manifiesto que creciera (o se
                        // cambiara en Archivos) entre el juicio
                        // de tamaño y la lectura entraba entero.
                        // Lector acotado, como verificarManifiesto.
                        guard let datosManifiesto =
                                datosSinEnlaceAcotado(
                                    manifiestoFuente,
                                    maximo: 32 << 20) // r125 (06-7)
                        else {
                            throw NSError(
                                domain: "Partidas", code: 14,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el manifiesto de esa copia pasa de 32 MiB o no se puede leer"])
                        }
                        guard let textoManifiesto = String(
                            data: datosManifiesto,
                            encoding: .utf8) else {
                            throw NSError(
                                domain: "Partidas", code: 14,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "el manifiesto de esa copia no es texto UTF-8"])
                        }
                        try ponerManifiestoHermano(
                            carpeta: destino,
                            texto: textoManifiesto)
                        manifiestoPuesto = true
                    } else if let texto = try textoManifiesto(
                                  carpeta: destino) {
                        destino = try destinoConManifiestoLibre(
                            destino: destino, en: carpeta)
                        try ponerManifiestoHermano(
                            carpeta: destino, texto: texto)
                        manifiestoPuesto = true
                    }
                    // Sin texto es ruta que el formato no
                    // representa: queda sin manifiesto,
                    // como la fuente.
                } catch {
                    // Sin su manifiesto no se registra
                    // como copia del formato: fuera lo
                    // copiado y se dice el motivo.
                    try? FileManager.default.removeItem(
                        at: destino)
                    // r121 (06-9, sospecha): el hermano solo
                    // se retira si lo puso esta copia -- uno
                    // aparecido en Archivos entre la
                    // comprobación y el fallo se borraba
                    // como si fuera nuestro.
                    if manifiestoPuesto {
                        let hermano = manifiestoHermano(
                            de: destino)
                        if !esCarpeta(hermano)
                            || Self.esEnlace(hermano) {
                            try? FileManager.default.removeItem(
                                at: hermano)
                        }
                    }
                    throw error
                }
            }
            var nueva = copia
            nueva.id = UUID().uuidString
            nueva.usuarioID = otro.id
            nueva.fecha = Date()
            // Una propia conserva su marca: sin ella, al
            // restaurarla para el otro usuario se trataba
            // como importada y desenvolver() subía su
            // única subcarpeta si era antigua sin main/.
            // Una importada sigue sin marca y se desenvuelve.
            nueva.origen = copiaPropia
                ? "Copiada de otro usuario (copia de seguridad)"
                : "Copiada de otro usuario"
            nueva.nombreArchivo = destino.lastPathComponent
            nueva.bookmark = Self.marcador(de: destino)
            nueva.tamanoBytes = bytesCopia
            nueva.restauradaEl = nil
            trabajo.copias.append(nueva)
            trabajo.nuevas.append(nueva)
            return "Copia guardada para \(textoSeguroAcotado(otro.nombre, maximo: 128)) en importadas/."
        } catch {
            return "No se pudo copiar a \(textoSeguroAcotado(otro.nombre, maximo: 128)): "
                + motivoErrorArchivo(error)
        }
    }
}

/// Aplicación real de mods y trucos del jugador, como
/// `mods/ModRuntime.java` + `mods/Cheats.java` del original
/// 0.2.3, adaptada a que en iOS el mod elegido vive fuera del
/// contenedor (bookmark): al sincronizar se escenifica por copia
/// en root/mods-stage/<title ID>/<mod>/ (romfs/, sdcard/,
/// exefs-patches/) y se emiten en el entorno extra del juego las
/// líneas que el motor sí lee al arrancar:
/// DM_ROMFS_OVERLAY y DM_SDCARD_OVERLAY (hle_fs.c, carpetas
/// separadas por «:», la primera que tiene el archivo gana: el
/// orden de la lista, el de arriba gana) y DM_CHEATS
/// (hle_cheats.c). Un mod de código (binarios exefs, .mncf) no
/// entra en el arranque normal tampoco en el original: necesita
/// construcción con mods; sus parches .ips/.pchtxt se
/// escenifican y se emiten como DM_EXEFS_PATCHES, pero el
/// constructor de iOS aún no lee esa variable, así que no se
/// promete que se apliquen. Una línea manual del jugador para
/// la misma clave no se pisa: manda ella y se dice.
enum ModsYTrucosAplicados {
    /// Presión de memoria (r243, 06-3): los pares
    /// env cacheados (hasta 9 archivos de 1 MiB
    /// parseados) y los builds de pack (hasta 65)
    /// quedaban residentes en el aviso de iOS.
    /// Se reconstruyen del disco al pedirlos;
    /// ningún veredicto cambia.
    static func soltarCachesPresion() {
        cerrojoEnvManual.lock()
        cacheEnvManual.removeAll()
        cerrojoEnvManual.unlock()
        cerrojoBuildsPack.lock()
        cacheBuildsPack.removeAll()
        cerrojoBuildsPack.unlock()
    }

    // MARK: Mods (romfs / SD / parches exefs)

    private struct Escenificado {
        var romfs: URL?
        var sd: URL?
        var exefs: URL?
        var codigoBinario = false
        var trucosDeMod = false
        var dlc = false
        // Marcador refrescado si el guardado caducó al
        // resolver (archivo movido, app actualizada):
        // sin guardarlo, un día deja de resolver y el mod
        // hay que borrarlo y reañadirlo perdiendo orden.
        var bookmarkNuevo: Data?
    }

    /// Si sincronizar antes de jugar falló de verdad (no una
    /// limitación declarada ni una línea manual del jugador),
    /// el motivo para no arrancar fingiendo que mods/trucos
    /// van como están en pantalla. nil = se puede jugar.
    static func motivoNoAplicado(_ textos: [String]) -> String? {
        // Marcadores anclados a donde los ponen los
        // estados reales (principio, o la parte de fallos
        // tras «. »): buscarlos en cualquier sitio hacía
        // que una nota de un mod llamado «Sin carpeta de
        // datos» o «No aplicado: prueba» bloqueara el
        // arranque sin fallo alguno (r72).
        // r172 (06-3): contains recorría el texto entero
        // antes que los prefijos baratos y filter+joined
        // copiaban los fallos dos veces; prefijos primero
        // y un solo unido, mismo motivo.
        var fallos = ""
        var hayFallos = false
        // r244 (05-2): tres fallos reales no casaban
        // ningún marcador y se arrancaba fingiendo:
        // identificador inválido (mods y trucos no se
        // escenifican/escriben), companion sin juego en
        // la biblioteca (PN_COMPANION no se emite) y
        // mods escenificados sin entorno donde emitir
        // el overlay (parte suelta tras «. » o al
        // principio). Mismos textos, juicio completo.
        for texto in textos
        where texto.hasPrefix("No aplicado:")
            || texto.hasPrefix("Sin carpeta de datos")
            || texto.hasPrefix("No se pudieron escribir")
            || texto.hasPrefix(
                "El identificador de este juego no es válido:")
            || texto.hasPrefix(
                "Este juego no está en la biblioteca:")
            || texto.hasPrefix(
                "Mods escenificados, pero este juego no "
                    + "está en la biblioteca")
            || texto.contains(". No aplicado:")
            || texto.contains(
                ". Mods escenificados, pero este juego no "
                    + "está en la biblioteca") {
            if hayFallos { fallos += " " }
            fallos += texto
            hayFallos = true
        }
        guard hayFallos else { return nil }
        return "No se ha arrancado: " + fallos
            + " Apaga ese mod o truco, o arréglalo, y vuelve a jugar."
    }

    /// Línea manual de una clave fuera del entorno extra,
    /// en el orden del arranque (CatalogoInterruptores
    /// .fusionando): interruptores fijados y env.txt van
    /// ANTES del entorno extra —nuestra línea los pisaba en
    /// silencio— y env-<title ID>.txt va DESPUÉS —pisaba
    /// la nuestra y el estado decía «emitido»—. Solo se
    /// miraba el entorno extra, así que un manual en
    /// cualquiera de los otros tres sitios mandaba o era
    /// pisado sin decirlo, y la huella Local contaba lo
    /// escenificado que no corría. Devuelve la última
    /// fuente que la fija, o nil si ninguna.
    // Pares clave=valor de cada env, cacheados por fecha
    // y tamaño: la huella Local pide tres claves en cada
    // render y sincronizar mods/trucos/companion otra
    // cada una, y cada petición releía y partía env.txt
    // y env-<title ID>.txt enteros (hasta 1 MiB cada
    // uno): teclear el nombre en Local era releer
    // megabytes por tecla. Un env con más de 8192 claves
    // distintas no se cachea (se parsea esa vez, como
    // antes), para no guardar un diccionario sin tope.
    private static let cerrojoEnvManual = NSLock()
    // r189 (06-5): el sello se construia como String con
    // dos Double interpolados por llamada (tres claves por
    // render en la huella, dos archivos cada una); tupla
    // de valores, misma igualdad de sello.
    private struct SelloEnvManual: Equatable {
        let tamano: Int
        let modificado: Double
        let creado: Double
    }
    nonisolated(unsafe) private static var cacheEnvManual: // r205 (06-4): solo bajo cerrojoEnvManual
        [String: (sello: SelloEnvManual,
                  pares: [String: String])] = [:]

    /// Valor de una línea env ya limpia si es de `clave`:
    /// «CLAVE =valor» vale al arrancar (el original recorta
    /// la clave; Interruptores.lineasManuales lo reescribe),
    /// pero aquí solo se reconocía «CLAVE=» pegado: el
    /// manual con espacio no se veía, nuestra línea se
    /// emitía después y lo pisaba en silencio diciendo
    /// «aplicado», y la huella Local contaba lo
    /// escenificado que no corre. El valor va tal cual
    /// tras el «=», como al arrancar; un comentario
    /// «#CLAVE=…» no casa (la clave lleva la almohadilla).
    static func valorEnv<S: StringProtocol>(
        _ limpia: S, clave: String) -> String? {
        // Con NUL no manda: lineasManuales tira la línea
        // entera al arrancar, y aquí contaba como manual
        // —nuestra línea no se emitía y la huella Local
        // contaba lo escenificado que no corre (r44-ui,
        // r45). El BOM tampoco se quita en los llamadores:
        // la clave «\u{FEFF}DM_…» no pasa claveDeJugador
        // al arrancar (ni en el envLines del original,
        // cuyo trim no quita el BOM), así que un manual
        // con BOM no manda y no debe verse como manual.
        // Rechazo rápido (r90): se escaneaba la línea
        // entera buscando el NUL y el primer «=» y se
        // copiaba la clave para recortarla, tres veces
        // por línea en la huella (variante/límite/
        // aspecto) y otra por cada manual, en cada
        // render antes de la caché: un entorno extra
        // guardado de megas en una línea se recorría
        // una docena de veces por tecla. Si la clave
        // recortada es esta (sin recortables, «=» ni
        // NUL, como todas las DM_…), la línea es
        // relleno Java + clave + relleno Java + «=» +
        // valor, y basta mirar eso; el NUL solo hay
        // que buscarlo si la forma casa, porque sin
        // casar el veredicto es nil con o sin NUL.
        // Recorte Java también en la clave (r70): con
        // .whitespaces, «CLAVE\u{A0}=…» contaba como
        // manual sin correr y «CLAVE\u{1}=…» corría
        // sin contar, al revés que lineasManuales.
        guard !clave.isEmpty,
              clave.unicodeScalars.allSatisfy({
                  $0.value > 0x20 && $0 != "="
              })
        else { return nil }
        return valorEnvValidada(limpia, clave: clave)
    }

    /// r189 (06-4): la clave se validaba por linea en
    /// emitir/conservar (tres claves por sincronizacion y
    /// DM_CHEATS), aunque es la misma en todo el bucle;
    /// quien ya la juzgo entra por aqui. Mismo valor.
    private static func valorEnvValidada<S: StringProtocol>(
        _ limpia: S, clave: String) -> String? {
        // Por escalares, no grafemas: un relleno con
        // marca combinante detrás («\u{1}\u{301}DM_…»)
        // no es la clave al recortar por escalares y
        // dropFirst() se llevaba el grafema entero.
        let escalares = limpia.unicodeScalars
        // r199 (06-6): fin de escalares en los
        // cuatro juicios, por linea de env.
        let finEscalares = escalares.endIndex
        var i = escalares.startIndex
        while i < finEscalares,
              escalares[i].value <= 0x20 {
            i = escalares.index(after: i)
        }
        for escalar in clave.unicodeScalars {
            guard i < finEscalares,
                  escalares[i] == escalar
            else { return nil }
            i = escalares.index(after: i)
        }
        while i < finEscalares,
              escalares[i].value <= 0x20 {
            i = escalares.index(after: i)
        }
        guard i < finEscalares,
              escalares[i] == "=",
              !limpia.utf8.contains(0)
        else { return nil }
        return String(limpia[escalares.index(after: i)...])
    }

    private static func paresEnvManual(
        _ nombre: String) -> [String: String] {
        guard let documentos = FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask).first else { return [:] }
        let carpeta = documentos
            .appendingPathComponent("Peanuts", isDirectory: true)
        let url = carpeta.appendingPathComponent(nombre)
        // Enlazados no cuentan: lineasArchivoEnv los
        // rechaza al arrancar, y aquí un env.txt enlace
        // a otra carpeta contaba como manual que manda
        // —nuestra línea no se emitía y corría lo de
        // antes (r45).
        guard !PartidasJuegoView.esEnlace(carpeta),
              !PartidasJuegoView.esEnlace(url)
        else { return [:] }
        let valores = try? url.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
            .creationDateKey])
        // Creación en el sello (r83): restaurar env.txt
        // conservando tamaño/mtime servía los pares
        // anteriores y el manual nuevo no se veía.
        let sello = SelloEnvManual(
            tamano: valores?.fileSize ?? -1,
            modificado: valores?.contentModificationDate?
                .timeIntervalSince1970 ?? 0,
            creado: valores?.creationDate?
                .timeIntervalSince1970 ?? 0)
        cerrojoEnvManual.lock()
        if let guardado = cacheEnvManual[nombre],
           guardado.sello == sello {
            cerrojoEnvManual.unlock()
            return guardado.pares
        }
        cerrojoEnvManual.unlock()
        var pares: [String: String] = [:]
        var cacheable = true
        if let datos = url.datosSiNoPasaDe(1 << 20) {
            // Con reemplazo U+FFFD, como el envLines del
            // original y el arranque tras r52-ui: un byte
            // Latin-1 en un comentario tiraba aquí el
            // archivo entero y el manual que sí corre no
            // se veía (nuestra línea lo pisaba diciendo
            // «aplicado» y la huella contaba lo
            // escenificado). Sin quitar el BOM y tirando
            // la línea con
            // NUL, como lineasManuales al arrancar: con
            // el BOM quitado aquí, un manual de la
            // primera línea se detectaba pero no mandaba
            // (nuestra línea no se emitía y corría lo de
            // antes), y con NUL se detectaba y la línea
            // se tiraba al fusionar (r44-ui, r45). El
            // original tampoco honra el BOM: su envLines
            // recorta con trim(), que no lo quita.
            let texto = ModKits.textoJavaUTF8(datos)
            // Trozos sin copiar (r95): cada línea
            // se copiaba a String y el recorte la
            // copiaba otra vez, por render antes
            // de la caché de pares.
            for linea in ModKits.trozosEnvSinVacias(texto) {
                // trim() de Java, como lineasManuales
                // (r70): .whitespaces veía un manual
                // con NBSP delante que no corre y no
                // veía uno con U+0001 que sí.
                let limpia = ModKits.recortarJavaTrozo(linea)
                guard !limpia.utf8.contains(0),
                      let igual = limpia.firstIndex(of: "=")
                else { continue }
                // «CLAVE =valor» también en el archivo:
                // sin recortar, el espacio final tumbaba
                // la clave y el manual de env.txt era
                // invisible aquí aunque mandaba al
                // arrancar (ver valorEnv).
                let claveLinea = ModKits.recortarJavaTrozo(
                    limpia[..<igual])
                // Solo ASCII, como claveDeJugador al
                // arrancar: una clave con letras Unicode
                // entraba en el diccionario/caché del
                // detector y nunca manda al fusionar
                // (r53, gemelo del env-<id> Unicode).
                // r171 (06-6): allSatisfy por grafema y doble
                // hash (mirar y asignar) por línea de env; por
                // bytes ASCII y un updateValue, mismo juicio.
                guard claveLinea.utf8.prefix(65).count <= 64, // r165 (06-6): clave manual contada entera por línea
                      claveLinea.utf8.allSatisfy({
                          ($0 >= 65 && $0 <= 90)
                              || ($0 >= 97 && $0 <= 122)
                              || ($0 >= 48 && $0 <= 57)
                              || $0 == 95
                      }) else { continue }
                let clave = String(claveLinea)
                // La última línea de cada clave manda,
                // como al recorrerlas en orden.
                let anterior = pares.updateValue(
                    String(limpia[limpia.index(after: igual)...]),
                    forKey: clave)
                if anterior == nil, pares.count > 8192 {
                    // No se cachea, pero la clave cuenta
                    // esta vez: saltarla hacía invisible un
                    // manual DM_… escrito tras 8192 claves
                    // distintas y nuestra línea lo pisaba.
                    // El archivo va acotado a 1 MiB, así que
                    // el diccionario de esta pasada también.
                    cacheable = false
                }
            }
        }
        if cacheable {
            cerrojoEnvManual.lock()
            if cacheEnvManual.count > 8 {
                cacheEnvManual.removeAll()
            }
            cacheEnvManual[nombre] = (sello, pares)
            cerrojoEnvManual.unlock()
        }
        return pares
    }

    static func manualFueraDelEntornoExtra(
        clave: String, tienda: Tienda, juegoID: String
    ) -> (fuente: String, valor: String)? {
        var encontrado: (fuente: String, valor: String)?
        if let ajustes = tienda.ajustesDeJuego(id: juegoID)?
            .wrappedValue {
            // Como envTxt al arrancar (gemelo de la huella
            // r58): el fijado del juego con NUL se tira y
            // gana el global, el valor va acotado a 4096
            // bytes y con los saltos aplanados. Crudo, un
            // DM_CHEATS/overlay con NUL contaba como
            // manual que manda sin correr (nuestra línea
            // no se emitía) y uno con saltos hasheaba en
            // la huella distinto de lo que arranca. Y
            // con el juicio de tipo del catálogo
            // (r253-07.4): un fijado fuera de tipo ya
            // no sale al env y aquí seguía suprimiendo
            // nuestra línea como manual que manda.
            for crudo in [ajustes.interruptores[clave],
                          tienda.ajustes
                              .interruptoresGlobales[clave]]
                .compactMap({ $0 }) {
                if let sale = CatalogoInterruptores
                    .valorQueSale(
                        clave: clave, valor: crudo) {
                    encontrado = ("interruptores", sale)
                    break
                }
            }
        }
        if let valor = paresEnvManual("env.txt")[clave] {
            encontrado = ("env.txt", valor)
        }
        if !juegoID.isEmpty,
           // También SINID-… (con guion), como al
           // arrancar (fusionando): sin él, un manual
           // DM_… en env-SINID-….txt mandaba al
           // arrancar pero aquí no se veía, nuestra
           // línea se emitía diciendo «aplicado» y la
           // huella Local contaba lo escenificado.
           // Solo ASCII, como al arrancar (fusionando):
           // con un id guardado con letras Unicode
           // («SINID-é») el arranque no lee ese
           // env-<id>.txt y aquí contaba como manual
           // que manda, suprimiendo nuestra línea por
           // un archivo que no corre (r53).
           // Longitud de componente primero (r91):
           // allSatisfy recorría entero un juegoID
           // guardado de megas en cada detector, y
           // «env-<id>.txt» no cabe en disco con
           // más de 247 bytes de id.
           juegoID.utf8.prefix(248).count <= 247, // r165 (06-2)
           // r171 (06-6): por bytes, como la clave de arriba.
           juegoID.utf8.allSatisfy({
               ($0 >= 65 && $0 <= 90)
                   || ($0 >= 97 && $0 <= 122)
                   || ($0 >= 48 && $0 <= 57)
                   || $0 == 45 || $0 == 95
           }) {
            let nombre = "env-\(juegoID).txt"
            if let valor = paresEnvManual(nombre)[clave] {
                encontrado = (nombre, valor)
            }
        }
        return encontrado
    }

    /// Escenifica los mods activados en su orden y emite el
    /// overlay en el entorno extra. Devuelve el estado veraz
    /// para la pantalla (qué se aplicará al arrancar y qué no).
    @MainActor // r205 (06-6): toca Tienda (@MainActor)
    static func sincronizarMods(tienda: Tienda, juegoID: String) -> String {
        // El juegoID nombra la carpeta de staging y la
        // limpieza de abajo borra lo que no sea un mod vivo:
        // un ID guardado con «../» borraba hijos de otra
        // carpeta (saves/, packs/).
        // Ni «:» tampoco: el overlay separa carpetas con
        // «:» y un ID con dos puntos partía la ruta en dos
        // carpetas, una de ellas relativa.
        guard PartidasJuegoView.componenteSeguro(juegoID),
              !juegoID.contains(":") else {
            return "El identificador de este juego no es válido: "
                + "los mods no se escenifican."
        }
        // Con este juego en marcha no se reescenifica: el
        // overlay lee los archivos por ruta durante toda la
        // partida y el cambio de carpeta (apartar la vieja,
        // meter la nueva, limpiar la de mods borrados) le
        // cambiaba o le quitaba archivos a mitad, aunque la
        // nota dijera «desde el próximo arranque». El
        // interruptor queda guardado y al jugar tras
        // reabrir la app se escenifica antes de arrancar.
        guard ArranqueJuego.juegoEnMarchaID != juegoID else {
            return "El juego está en marcha: los mods no se "
                + "reescenifican bajo el motor; el cambio queda "
                + "guardado y se aplica al jugar tras reabrir "
                + "Peanuts."
        }
        guard let base = RutasJuego.base else {
            return "Sin carpeta de datos: los mods no se pueden "
                + "escenificar para el motor."
        }
        let fm = FileManager.default
        // r203 (06-4): root y root/mods-stage se
        // reconstruian desde base para la raiz y
        // los dos juicios de enlace; encadenados
        // una vez, mismas rutas.
        let carpetaRoot = base.appendingPathComponent(
            "root", isDirectory: true)
        let carpetaModsStage = carpetaRoot
            .appendingPathComponent("mods-stage",
                                    isDirectory: true)
        let raiz = carpetaModsStage.appendingPathComponent(
            juegoID, isDirectory: true)
        // La raíz de escenificado como enlace: la limpieza
        // de abajo borra hijos de esa carpeta y escenificar
        // escribe en ella; apuntando a saves/ borraba y
        // pisaba la partida viva.
        guard !PartidasJuegoView.esEnlace(raiz),
              !PartidasJuegoView.esEnlace(carpetaModsStage),
              !PartidasJuegoView.esEnlace(carpetaRoot)
        else {
            return "No aplicado: la carpeta de escenificado de "
                + "mods es un enlace simbólico; quítalo de "
                + "Application Support y vuelve a intentarlo."
        }
        // Un id repetido en datos viejos escenificaba el
        // mismo mod dos veces en el overlay.
        // Por caja/forma Unicode también: dos id que solo
        // difieren así caen en la misma carpeta de staging
        // en APFS y el segundo pisaba al primero, con el
        // overlay nombrando dos veces la misma carpeta.
        func claveIDMod(_ id: String) -> String {
            // «caſa»/«casa» comparten carpeta de staging
            // en APFS igual que por caja/forma (r55).
            // Resumida (r91): un id guardado de megas
            // se plegaba dos veces por mod (activados
            // y vivos) y quedaba retenido en ambos
            // conjuntos en cada sincronización.
            ModKits.claveAPFSResumida(id)
        }
        // Una pasada (r94): filter de todos, filter
        // de activados y map de vivos copiaban los
        // hasta 10.000 mods tres veces y calculaban
        // la clave dos veces por activado.
        var idsActivados: Set<String> = []
        // Índice global junto al mod (r107, 05-6):
        // con id repetido, el bookmark nuevo se
        // escribía en la primera fila con ese id
        // (la apagada) y la escenificada conservaba
        // el marcador viejo, como en trucos (r106).
        var activados: [(indice: Int, mod: ModJuego)] = []
        var idsVivos: Set<String> = []
        // r176 (06-8): tres reservas para los 10.000
        // mods aunque solo entren los de este juego
        // (y activados se capa a 256 al escenificar);
        // acotadas, mismo contenido.
        let reservaMods = min(
            tienda.superficie.mods.count, 1024)
        idsActivados.reserveCapacity(reservaMods)
        activados.reserveCapacity(reservaMods)
        idsVivos.reserveCapacity(reservaMods)
        for (indice, mod) in tienda.superficie.mods
            .enumerated()
        where mod.juegoID == juegoID {
            let clave = claveIDMod(mod.id)
            idsVivos.insert(clave)
            if mod.activado,
               idsActivados.insert(clave).inserted {
                activados.append((indice: indice, mod: mod))
            }
        }
        // Lo escenificado de mods ya borrados no se queda en
        // disco. Enumeración superficial acotada:
        // contentsOfDirectory asignaba todos los hijos.
        // Hijos recogidos antes de mutar (r105, 05-6):
        // mover/borrar durante la enumeración puede
        // hacer que el enumerador salte hijos y un
        // staging huérfano se quede para otra pasada.
        var hijosRaiz: [URL] = []
        // r181 (06-9): reserva inicial acotada e
        // independiente de los vivos; recoge hasta
        // 100.000 hijos huerfanos sin relacion con ellos
        // y duplicaba/copiaba URL en cada sincronizacion
        // con la raiz sucia.
        hijosRaiz.reserveCapacity(1024) // r192 (06-7): 8192 URL aunque la raiz este vacia
        let enumeradorRaiz = fm.enumerator(
            at: raiz, includingPropertiesForKeys: nil)
        while hijosRaiz.count <= 100_000,
              let hijo = enumeradorRaiz?.nextObject() as? URL {
            enumeradorRaiz?.skipDescendants()
            hijosRaiz.append(hijo)
        }
        // r206 (06-1): la limpieza borra el staging de los
        // mods que ya no están en la superficie, pero ese
        // borrado de la lista puede vivir aún en el
        // guardado con pausa de 400 ms; morir tras limpiar
        // y antes de volcar resucitaba el mod sin su
        // staging, que puede ser la única copia si la
        // fuente ya no resuelve. Antes del primer borrado
        // de la limpieza el estado se vuelca una vez.
        var registroVolcadoLimpieza = false
        func volcarAntesDeBorrarStaging() {
            if !registroVolcadoLimpieza {
                registroVolcadoLimpieza = true
                tienda.guardarEstadoAhora()
            }
        }
        // r268 (06-1): dos apartados del mismo mod
        // (una recuperacion que no se dejo mover y
        // otro intercambio cortado despues) con el
        // destino ausente: el primero en orden de
        // enumeracion volvia a su sitio y el otro
        // se borraba en la misma limpieza, aunque
        // fuera el staging mas nuevo. Manda el de
        // fecha mas reciente; el viejo se conserva
        // esta pasada y, con el destino ya puesto
        // por el nuevo, la siguiente limpieza lo
        // retira como apartado superado. Si el
        // nuevo no se deja mover, el viejo sigue
        // ahi para la proxima pasada.
        var apartadoMasNuevo:
            [String: (nombre: String, fecha: Date)] = [:]
        for hijo in hijosRaiz {
            let nombreHijo = hijo.lastPathComponent
            guard ModKits.prefijoPlegadoAPFS(
                      nombreHijo, ".viejo-"),
                  nombreHijo.prefix(7 + 38).count > 7 + 37,
                  !PartidasJuegoView.esEnlace(hijo)
            else { continue }
            let claveApartado = claveIDMod(String(
                nombreHijo.dropFirst(7).dropLast(37)))
            guard idsVivos.contains(claveApartado)
            else { continue }
            let fechaApartado = (try? hijo
                .resourceValues(forKeys: [
                    .contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if apartadoMasNuevo[claveApartado]
                .map({ fechaApartado > $0.fecha })
                ?? true {
                apartadoMasNuevo[claveApartado] =
                    (nombreHijo, fechaApartado)
            }
        }
        for hijo in hijosRaiz {
            // r166 (06-5): lastPathComponent se pedía dos veces
            // por hijo huérfano (hasta 100.000); nombre una vez.
            let nombreHijo = hijo.lastPathComponent
            if !idsVivos.contains(claveIDMod(nombreHijo)) {
                // Un apartado de un cambio interrumpido
                // (.viejo-<id>-<uuid>) con su destino ausente
                // es el staging bueno: vuelve a su sitio en
                // vez de borrarse en esta limpieza.
                // r154 (06-6): se plegaba el nombre entero
                // por hijo huérfano (hasta 100.000) para
                // mirar un prefijo de 7 bytes, y otra vez
                // en los dos recogidos de apartados de
                // abajo; prefijoPlegadoAPFS solo pliega la
                // cabeza que puede formarlo.
                if ModKits.prefijoPlegadoAPFS(
                       nombreHijo, ".viejo-"),
                   // r166 (06-5): count contaba los grafemas del
                   // nombre entero por hijo para juzgar > 44.
                   nombreHijo.prefix(7 + 38).count > 7 + 37 {
                    let idApartado = String(
                        nombreHijo.dropFirst(7).dropLast(37))
                    let destinoApartado = raiz
                        .appendingPathComponent(
                            idApartado, isDirectory: true)
                    // Destino enlace (roto o a algo que
                    // existe): el apartado bueno no se
                    // borra por no poder volver; antes el
                    // moveItem fallaba sobre el enlace y
                    // se caía al removeItem de abajo, y
                    // escenificar rechazaba el enlace ya
                    // sin staging que recuperar (r62).
                    // Igual si el destino está ausente y
                    // el movimiento falla: se conserva.
                    // Destino con solo la marca de no
                    // aplicado (r104): la creó marcar
                    // tras fallar la vuelta atrás del
                    // intercambio y bloqueaba esta
                    // recuperación, que borraba el
                    // apartado bueno; se retira la marca
                    // y el apartado vuelve a su sitio.
                    // r175 (06-2): contentsOfDirectory asignaba
                    // todos los nombres (hasta 100.000) solo para
                    // juzgar que hay uno y es la marca, por cada
                    // apartado huerfano; enumerador superficial
                    // que para en el segundo hijo o en el primero
                    // que no es la marca. Mismo veredicto.
                    // r186 (06-5): esEnlace/fileExists
                    // del apartado se repetían en
                    // destinoSoloMarca, en la condición
                    // y tras no borrar nada; una vez, y
                    // solo se rejuzga tras retirar la
                    // marca.
                    let apartadoEsEnlace =
                        PartidasJuegoView.esEnlace(
                            destinoApartado)
                    let apartadoExiste = fm.fileExists(
                        atPath: destinoApartado.path)
                    let destinoSoloMarca: Bool = {
                        guard !apartadoEsEnlace
                        else { return false }
                        var lecturaFallida = false
                        guard let enumerador = fm.enumerator(
                            at: destinoApartado,
                            includingPropertiesForKeys: nil,
                            options: [
                                .skipsSubdirectoryDescendants
                            ],
                            errorHandler: { _, _ in
                                lecturaFallida = true
                                return false
                            }),
                            let unico = enumerador
                                .nextObject() as? URL,
                            unico.lastPathComponent
                                == marcaNoAplicado,
                            enumerador.nextObject() == nil
                        else { return false }
                        return !lecturaFallida
                    }()
                    // r268 (06-1): no es el apartado
                    // mas nuevo de este mod y el destino
                    // aun esta libre: se conserva esta
                    // pasada, el nuevo manda (arriba).
                    if idsVivos.contains(
                           claveIDMod(idApartado)),
                       !PartidasJuegoView.esEnlace(hijo),
                       destinoSoloMarca || !apartadoExiste,
                       apartadoMasNuevo[
                           claveIDMod(idApartado)]?.nombre
                           != nombreHijo {
                        continue
                    }
                    if idsVivos.contains(claveIDMod(idApartado)),
                       !PartidasJuegoView.esEnlace(hijo),
                       apartadoEsEnlace
                           || destinoSoloMarca
                           || !apartadoExiste {
                        if destinoSoloMarca {
                            volcarAntesDeBorrarStaging() // r206 (06-1)
                            try? fm.removeItem(
                                at: destinoApartado)
                        }
                        let apartadoLibre = destinoSoloMarca
                            ? !PartidasJuegoView.esEnlace(
                                  destinoApartado)
                                && !fm.fileExists(
                                    atPath: destinoApartado.path)
                            : !apartadoEsEnlace
                                && !apartadoExiste
                        if apartadoLibre {
                            try? fm.moveItem(
                                at: hijo, to: destinoApartado)
                        }
                        continue
                    }
                }
                volcarAntesDeBorrarStaging() // r206 (06-1)
                try? fm.removeItem(at: hijo)
            }
        }
        // Tope de activados procesados: escenificar miles
        // en el hilo principal al abrir/tocar/jugar colgaba
        // la app, y el overlay resultante inflaba el
        // entorno. Pasado el tope no se finge aplicado.
        // Los de fuera del tope también se marcan no
        // aplicados (r109, 05-7): su staging anterior
        // quedaba sin marca y la huella Local los
        // contaba como si corrieran, aunque el
        // overlay no los lleva.
        // r123 (06-6): cada fuera de tope sin destino
        // enumeraba la raíz entera buscando su apartado --
        // miles de mods por hasta 100.000 hijos. Los apartados
        // se saben de hijosRaiz, ya recogidos; si la raíz
        // pasó el tope de recogida no se sabe y se enumera
        // como antes.
        // r124 (06-8): ese «como antes» seguía siendo
        // cuadrático justo cuando la raíz pasa el tope.
        // Una segunda enumeración, solo si hay fuera de
        // tope, recoge los apartados de ids vivos; si ni
        // esa termina (tope de examinados), nil y manda
        // el camino viejo -- un conjunto incompleto
        // crearía la carpeta de la marca y bloquearía la
        // recuperación de un apartado no examinado.
        var apartados: Set<String>? = nil
        // r169 (06-3): apartados solo lo usa el bucle de
        // fuera de tope (>256); se construía recorriendo
        // los hasta 100.000 hijos en cada sincronización
        // también con 256 o menos activados.
        if activados.count > 256, hijosRaiz.count <= 100_000 {
            // r175 (06-3): compactMap materializaba el array y el
            // conjunto retenia claves de apartados no vivos (hasta
            // 100.000) que marcarNoAplicado nunca consulta, como
            // ya filtraba la rama de reenumeracion de abajo.
            var recogidos: Set<String> = []
            recogidos.reserveCapacity(
                min(idsVivos.count, 1024)) // r178 (06-4): solo apartados vivos
            for hijo in hijosRaiz {
                let nombreHijo = hijo.lastPathComponent
                guard ModKits.prefijoPlegadoAPFS(
                          nombreHijo, ".viejo-"),
                      nombreHijo.prefix(7 + 38).count > 7 + 37, // r166 (06-5)
                      !PartidasJuegoView.esEnlace(hijo)
                else { continue }
                let clave = claveIDMod(String(
                    nombreHijo.dropFirst(7).dropLast(37)))
                if idsVivos.contains(clave) {
                    recogidos.insert(clave)
                }
            }
            apartados = recogidos
        } else if activados.count > 256 {
            var recogidos: Set<String> = []
            // r139 (06-6): solo entran claves de ids vivos.
            recogidos.reserveCapacity(
                min(idsVivos.count, 1024)) // r178 (06-4): solo apartados vivos
            var examinados = 0
            var completa = true
            let enumeradorApartados = fm.enumerator(
                at: raiz, includingPropertiesForKeys: nil)
            while let hijo = enumeradorApartados?.nextObject()
                    as? URL {
                enumeradorApartados?.skipDescendants()
                examinados += 1
                if examinados > 1_000_000 {
                    completa = false
                    break
                }
                let nombreHijo = hijo.lastPathComponent
                guard ModKits.prefijoPlegadoAPFS(
                          nombreHijo, ".viejo-"),
                      nombreHijo.prefix(7 + 38).count > 7 + 37, // r166 (06-5)
                      !PartidasJuegoView.esEnlace(hijo)
                else { continue }
                let clave = claveIDMod(String(
                    nombreHijo.dropFirst(7).dropLast(37)))
                if idsVivos.contains(clave) {
                    recogidos.insert(clave)
                }
            }
            if completa, enumeradorApartados != nil {
                apartados = recogidos
            }
        }
        for fuera in activados.dropFirst(256) {
            marcarNoAplicado(fuera.mod, en: raiz,
                             apartados: apartados)
        }
        let activadosProcesados = activados.prefix(256) // r179 (06-8): Array copiaba los 256 tuplas
        let activadosFuera = activados.count
            - activadosProcesados.count
        var romfsDirs: [String] = []
        var sdDirs: [String] = []
        var exefsDirs: [String] = []
        var fallos: [String] = []
        var notas: [String] = []
        // r139 (06-7): a lo sumo una entrada por mod procesado
        // (notas: cota inferior, un mod puede dejar más de una).
        // r181 (06-4): reserva inicial acotada; cada mod
        // aporta como mucho a una zona y fallos es la
        // excepcion (notas conserva cota mayor).
        let reservaZona = min(activadosProcesados.count, 16)
        romfsDirs.reserveCapacity(reservaZona)
        sdDirs.reserveCapacity(reservaZona)
        exefsDirs.reserveCapacity(reservaZona)
        fallos.reserveCapacity(reservaZona)
        notas.reserveCapacity(
            min(activadosProcesados.count, 256))
        // Una vez para todos: la puerta de contenido de
        // cada mod juzga contra los mismos builds.
        // r170 (06-9): builds del pack (pack.tsv de 1 MiB y
        // enumerador de cheats) se leían también sin mods
        // activados que escenificar; nadie los usa entonces.
        let builds: (builds: [String], modulos: [String],
                     firma: String) =
            activadosProcesados.isEmpty
            ? (builds: [], modulos: [], firma: "")
            : buildsYModulosDelPack(
                tienda: tienda, juegoID: juegoID)
        let buildsModulos = builds.modulos
        // r166 (06-4): sorted+joined de los builds se repetía por
        // mod escenificado (hasta 256) en cada sincronización;
        // una vez aquí, mismo componente de firma.
        // r180 (06-8): sorted() copiaba el array de
        // builds y joined rehacia la cadena sin reserva;
        // indices ordenados y cadena reservada, mismos
        // bytes de firma.
        // r182 (06-5): la firma viene de la entrada de cache
        // de builds (calculada al poblarla), sin reducir ni
        // ordenar los ~14.000 modulos en cada sincronizacion.
        let buildsFirma = builds.firma
        let buildPrincipal = builds.builds.first
        // r191 (06-8): cada bookmark refrescado publicaba
        // la superficie entera y rearmaba el guardado
        // (hasta 256 por sincronizacion, en cada
        // interruptor); se recogen y entran de una vez
        // tras el bucle, mismos marcadores e indices.
        var bookmarksNuevos: [(indice: Int, id: String,
                               bookmark: Data)] = []
        for activado in activadosProcesados {
            let mod = activado.mod
            do {
                let hecho = try escenificar(
                    mod, juegoID: juegoID, en: raiz,
                    buildsModulos: buildsModulos,
                    buildsFirma: buildsFirma,
                    buildPrincipal: buildPrincipal)
                if let nuevo = hecho.bookmarkNuevo {
                    bookmarksNuevos.append(
                        (activado.indice, mod.id, nuevo))
                }
                // r204 (06-9): romfs/sd/exefs/codigo/
                // trucos/dlc del hecho se releian en
                // las zonas, el nombre seguro y cada
                // nota por mod (hasta 256); una vez.
                let romfsHecho = hecho.romfs
                let sdHecho = hecho.sd
                let exefsHecho = hecho.exefs
                let codigoHecho = hecho.codigoBinario
                let trucosHecho = hecho.trucosDeMod
                let dlcHecho = hecho.dlc
                if let romfs = romfsHecho { romfsDirs.append(romfs.path) }
                if let sd = sdHecho { sdDirs.append(sd.path) }
                if let exefs = exefsHecho { exefsDirs.append(exefs.path) }
                // r187 (06-6): el nombre seguro del mod se
                // recalculaba por cada nota (hasta cinco por
                // mod); una vez y solo si alguna nota sale,
                // mismos textos.
                let nombreSeguroMod = (codigoHecho // r204 (06-9)
                    || mod.kitPort != nil || trucosHecho
                    || dlcHecho
                    || (romfsHecho == nil && sdHecho == nil
                        && exefsHecho == nil))
                    ? textoSeguroAcotado(mod.nombre, maximo: 128)
                    : ""
                if codigoHecho { // r204 (06-9)
                    notas.append("«\(nombreSeguroMod)» trae código "
                        + "(exefs o plugin .nro/skyline): no entra "
                        + "en el arranque normal, necesita "
                        + "construcción con mods.")
                }
                if mod.kitPort != nil {
                    // La receta del kit se analiza y se
                    // guarda, pero aplicarla (editar los
                    // archivos del juego como ModPort.plan/
                    // gamefiles del original) aún no está
                    // implementado en iOS: se escenifica el
                    // mod tal cual y decir «se convierte»
                    // fingía la conversión.
                    notas.append("«\(nombreSeguroMod)» tiene kit de "
                        + "mods, pero su receta aún no se "
                        + "aplica en iOS: se escenifica sin "
                        + "convertir, como viene.")
                }
                if trucosHecho { // r204 (06-9)
                    notas.append("Los trucos de «\(nombreSeguroMod)» aún no "
                        + "se fusionan con los importados.")
                }
                if dlcHecho { // r204 (06-9)
                    notas.append("«\(nombreSeguroMod)» trae archivos de "
                        + "un DLC y ese romfs no se aplica al juego "
                        + "base (sin índice AOC no hay DM_AOC_OVERLAY "
                        + "que emitir).")
                }
                if romfsHecho == nil, sdHecho == nil, // r204 (06-9)
                   exefsHecho == nil, !codigoHecho, !dlcHecho {
                    notas.append("«\(nombreSeguroMod)» no trae romfs, SD ni "
                        + "parches que aplicar.")
                }
            } catch let fallo as FalloMod {
                marcarNoAplicado(mod, en: raiz)
                fallos.append("«\(textoSeguroAcotado(mod.nombre, maximo: 128))»: \(fallo.texto)")
            } catch {
                marcarNoAplicado(mod, en: raiz)
                fallos.append("«\(textoSeguroAcotado(mod.nombre, maximo: 128))»: "
                    + motivoErrorArchivo(error))
            }
        }
        if !bookmarksNuevos.isEmpty {
            var modsLocales = tienda.superficie.mods
            var huboCambio = false
            for nuevo in bookmarksNuevos {
                // r200 (06-8): nuevo.indice y la fila
                // modsLocales[indice] se releian en
                // guarda, id, juego y asignacion.
                let indiceNuevo = nuevo.indice
                guard modsLocales.indices.contains(indiceNuevo)
                else { continue }
                let modLocal = modsLocales[indiceNuevo]
                guard modLocal.id == nuevo.id,
                      modLocal.juegoID == juegoID
                else { continue }
                modsLocales[indiceNuevo].bookmark =
                    nuevo.bookmark
                huboCambio = true
            }
            if huboCambio {
                tienda.superficie.mods = modsLocales
            }
        }
        var manuales: [String] = []
        // r192 (06-3): las tres claves partian el entorno
        // extra, lo reescribian y lo asignaban (publicando
        // y rearmando el guardado) una vez cada una, y la
        // cache de ids de mods se rehacia por clave; una
        // sola pasada sobre las lineas y una asignacion
        // al final, mismo texto y mismos manuales.
        var emitidoRomfs = false
        var emitidoSD = false
        var emitidoExefs = false
        if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
            var lineas = ModKits.trozosEnv(
                ajustes.wrappedValue.entornoExtra)
            var cambioEnv = false
            var idsModsCache: Set<String>?
            emitidoRomfs = emitir(
                clave: "DM_ROMFS_OVERLAY", dirs: romfsDirs,
                tienda: tienda, juegoID: juegoID,
                manuales: &manuales, lineas: &lineas,
                cambio: &cambioEnv, idsCache: &idsModsCache)
            emitidoSD = emitir(
                clave: "DM_SDCARD_OVERLAY", dirs: sdDirs,
                tienda: tienda, juegoID: juegoID,
                manuales: &manuales, lineas: &lineas,
                cambio: &cambioEnv, idsCache: &idsModsCache)
            emitidoExefs = emitir(
                clave: "DM_EXEFS_PATCHES", dirs: exefsDirs,
                tienda: tienda, juegoID: juegoID,
                manuales: &manuales, lineas: &lineas,
                cambio: &cambioEnv, idsCache: &idsModsCache)
            if let nuevo = ModKits.reescribirEnv(
                lineas, cambio: cambioEnv,
                original: ajustes.wrappedValue.entornoExtra) {
                ajustes.wrappedValue.entornoExtra = nuevo
            }
        }
        let sinDondeEmitir = tienda.ajustesDeJuego(id: juegoID) == nil
            && (!romfsDirs.isEmpty || !sdDirs.isEmpty
                || !exefsDirs.isEmpty)
        var partes: [String] = []
        // r139 (06-7): capas, manuales, notas acotadas y resumen.
        partes.reserveCapacity(manuales.count + 27)
        if activados.isEmpty {
            // r249 (05-1): con un overlay manual mandando,
            // «el próximo arranque va sin mods» era falso
            // aunque la nota del manual viniera detrás.
            partes.append(manuales.isEmpty
                ? "Sin mods activados: no se emite la capa "
                    + "y el próximo arranque va sin mods."
                : "Sin mods activados: no se emite la capa "
                    + "de la lista.")
        } else {
            if !romfsDirs.isEmpty, emitidoRomfs {
                partes.append("RomFS de "
                    + textoCantidad(romfsDirs.count,
                                    "mod", "mods") + " "
                    + "escenificado y emitido como DM_ROMFS_OVERLAY "
                    + "en orden (el de arriba gana): el motor lo lee "
                    + "al arrancar, desde el próximo arranque.")
            }
            if !sdDirs.isEmpty, emitidoSD {
                partes.append("Archivos de tarjeta SD de "
                    + textoCantidad(sdDirs.count,
                                    "mod", "mods")
                    + " emitidos como "
                    + "DM_SDCARD_OVERLAY para el próximo arranque.")
            }
            if !exefsDirs.isEmpty, emitidoExefs {
                partes.append("Parches exefs de "
                    + textoCantidad(exefsDirs.count,
                                    "mod", "mods")
                    + " escenificados y emitidos como "
                    + "DM_EXEFS_PATCHES, pero el constructor de iOS "
                    + "aún no lee esa variable: hoy no se aplican, "
                    + "hace falta construir con mods.")
            }
        }
        for clave in manuales {
            partes.append("Tu \(clave) manual (entorno extra, "
                          + "interruptores o archivo env) manda "
                          + "y no se ha pisado.")
        }
        if sinDondeEmitir {
            partes.append("Mods escenificados, pero este juego no "
                          + "está en la biblioteca y no hay entorno "
                          + "extra donde emitir el overlay: aún no "
                          + "se aplican.")
        }
        // Resumen acotado: miles de notas/fallos se unían
        // enteros en el texto de estado de cada render.
        partes += notas.prefix(20)
        if notas.count > 20 {
            partes.append("Y "
                          + textoCantidad(notas.count - 20,
                                          "nota", "notas")
                          + " más "
                          + "de mods.")
        }
        if activadosFuera > 0 {
            fallos.append(
                textoCantidad(activadosFuera,
                              "mod activado", "mods activados")
                + (activadosFuera == 1 ? " pasa" : " pasan")
                + " del tope de 256 procesados")
        }
        if !fallos.isEmpty {
            // r184 (06-7): joined y luego «No aplicado: »
            // + resumen + «.» copiaban el resumen entero;
            // directo, mismo texto.
            var resumen = "No aplicado: "
            var primeroFallo = true
            for fallo in fallos.prefix(20) {
                if !primeroFallo { resumen += "; " }
                resumen += fallo
                primeroFallo = false
            }
            if fallos.count > 20 {
                resumen += "; y "
                    + textoCantidad(fallos.count - 20,
                                    "fallo", "fallos") + " más"
            }
            resumen += "."
            partes.append(resumen)
        }
        return partes.joined(separator: " ")
    }

    private struct FalloMod: Error { let texto: String }

    /// Marca en el staging de un mod que la última
    /// sincronización no lo aplicó (la puerta de
    /// contenido lo rechazó, su marcador ya no resuelve,
    /// no cabía…): su staging anterior se queda en disco
    /// —puede ser la única copia— pero ya no va en el
    /// overlay emitido, y la huella Local lo seguía
    /// contando como si corriera, así que una sala se
    /// veía incompatible por un mod que ni arranca (o
    /// compatible con quien sí lo trae aplicado). La
    /// marca se va al escenificar bien: el cambio de
    /// carpeta la deja fuera y el acierto de caché la
    /// borra. Sin escribir a través de enlaces.
    static let marcaNoAplicado = ".peanuts-no-aplicado"

    private static func marcarNoAplicado(
        _ mod: ModJuego, en raiz: URL,
        apartados: Set<String>? = nil) {
        guard PartidasJuegoView.componenteSeguro(mod.id),
              mod.id.utf8.prefix(201).count <= 200, // r165 (06-3): id guardado contado entero por mod
              !mod.id.contains(":"),
              !PartidasJuegoView.esEnlace(raiz)
        else { return }
        let destino = raiz.appendingPathComponent(
            mod.id, isDirectory: true)
        guard !PartidasJuegoView.esEnlace(destino) else { return }
        // Sin destino pero con un apartado recuperable
        // (.viejo-<id>-<uuid>) no se crea la carpeta de
        // la marca (r104): crearla bloqueaba la
        // recuperación de la limpieza y esta borraba el
        // staging bueno, que puede ser la única copia.
        // La limpieza lo devuelve y entonces la marca
        // entra en el staging recuperado si sigue sin
        // aplicarse.
        if !FileManager.default.fileExists(atPath: destino.path) {
            // r123 (06-6): con los apartados ya recogidos por
            // quien llama no se reenumera la raíz por mod.
            if let apartados {
                if apartados.contains(
                    ModKits.claveAPFSResumida(mod.id)) {
                    return
                }
            } else {
                let prefijo = ".viejo-"
                    + ModKits.plegadoAPFS(mod.id) + "-"
                let enumerador = FileManager.default.enumerator(
                    at: raiz, includingPropertiesForKeys: nil)
                var examinados = 0
                while let hijo = enumerador?.nextObject() as? URL {
                    enumerador?.skipDescendants()
                    examinados += 1
                    if examinados > 100_000 { break }
                    if ModKits.prefijoPlegadoAPFS(
                            hijo.lastPathComponent, prefijo),
                       !PartidasJuegoView.esEnlace(hijo) {
                        return
                    }
                }
            }
        }
        try? FileManager.default.createDirectory(
            at: destino, withIntermediateDirectories: true)
        guard !PartidasJuegoView.esEnlace(destino) else { return }
        try? Data().write(
            to: destino.appendingPathComponent(marcaNoAplicado),
            options: .atomic)
    }

    /// Copia lo aplicable de un mod a su carpeta escenificada.
    /// Con la firma (archivo, tamaño, fecha, disposición) ya
    /// escenificada no se vuelve a copiar: tocar el interruptor
    /// o el orden solo cambia la línea del overlay.
    private static func escenificar(
        _ mod: ModJuego, juegoID: String, en raiz: URL,
        buildsModulos: [String], buildsFirma: String,
        buildPrincipal: String?) throws -> Escenificado {
        guard let bookmark = mod.bookmark else {
            throw FalloMod(texto: "sin marcador del archivo elegido "
                + "(viene de la lista vieja); quítalo y añádelo otra "
                + "vez para que se pueda aplicar")
        }
        var caducado = false
        guard let url = try? URL(resolvingBookmarkData: bookmark,
                                 options: [.withoutUI], relativeTo: nil,
                                 bookmarkDataIsStale: &caducado) else {
            throw FalloMod(texto: "el marcador ya no resuelve; "
                + "vuelve a añadirlo")
        }
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Caducado se refresca con el acceso abierto, como
        // el de la carpeta de juegos y el de claves: el
        // caducado resuelve hoy y un día ya no, y el mod
        // quedaba para borrar y reañadir (el duplicado por
        // nombre ni dejaba reañadirlo sin borrarlo antes).
        var bookmarkNuevo: Data?
        if caducado {
            bookmarkNuevo = try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
        }
        let fm = FileManager.default
        var esCarpeta: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &esCarpeta)
        else {
            throw FalloMod(texto: "ya no está donde se eligió")
        }
        // La raíz elegida como enlace: se enumeraba y
        // copiaba el árbol apuntado, fuera de la carpeta
        // que el jugador eligió (dentro ya se rechazaba).
        guard !PartidasJuegoView.esEnlace(url) else {
            throw FalloMod(texto: "es un enlace simbólico, no "
                + "el mod: elige la carpeta o archivo de verdad")
        }
        // Archivo suelto especial (FIFO y demás): dentro de
        // una carpeta ya se rechazaba, pero un .ips suelto
        // sustituido por un FIFO colgaba la copia al
        // escenificar, en cada arranque.
        guard esCarpeta.boolValue
                || (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]))?
                    .isRegularFile == true else {
            throw FalloMod(texto: "es un archivo especial, no "
                + "el mod: elige la carpeta o archivo de verdad")
        }
        // Firma antes de leer nada: si ya está escenificado tal
        // cual, ni se enumera la carpeta ni se descomprime el zip
        // en cada sincronización (interruptor, orden, arranque).
        // Y que quepa con los prefijos de trabajo
        // («.nuevo-<id>-<uuid>», «.viejo-<id>-<uuid>»):
        // un id guardado de 250 bytes pasaba como carpeta
        // y cada escenificado fallaba al crear el trabajo.
        guard PartidasJuegoView.componenteSeguro(mod.id),
              mod.id.utf8.prefix(201).count <= 200, // r165 (06-3): id guardado contado entero por mod
              !mod.id.contains(":") else {
            throw FalloMod(texto: "su identificador guardado no es "
                + "una carpeta válida; quítalo y añádelo otra vez")
        }
        let destino = raiz.appendingPathComponent(mod.id,
                                                  isDirectory: true)
        // Su carpeta escenificada como enlace: borrarla y
        // reescribirla seguiría el enlace y escribiría el
        // mod dentro de la carpeta apuntada.
        guard !PartidasJuegoView.esEnlace(destino),
              !["romfs", "sdcard", "exefs-patches"].contains(
                  where: {
                      PartidasJuegoView.esEnlace(
                          destino.appendingPathComponent(
                              $0, isDirectory: true))
                  }) else {
            throw FalloMod(texto: "su carpeta escenificada es "
                + "un enlace simbólico; quítalo y vuelve a "
                + "activarlo")
        }
        let valores = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey,
                      .creationDateKey])
        // Carpeta: su fecha no cambia al editar un archivo de
        // dentro, así que la firma cuenta archivos, bytes y la
        // fecha más nueva de todo el árbol; si no, lo
        // escenificado quedaba viejo tras tocar el mod.
        var huellaCarpeta = ""
        if esCarpeta.boolValue {
            // Por archivo (ruta, tamaño, fecha), no solo el
            // total: renombrar o intercambiar dos archivos
            // del mismo tamaño dejaba la firma igual y lo
            // escenificado viejo.
            var lineasFirma: [String] = []
            // r180 (06-10): hasta 200.000 lineas sin
            // reserva inicial; acotada, mismas lineas.
            lineasFirma.reserveCapacity(1024)
            var bytesFirma = 0
            // r152 (06-5): el corte del prefijo (hasSuffix y
            // utf8.count de la raiz) se recalculaba por hijo,
            // hasta 200.000 en cada sincronizacion.
            let rutaFirma = url.path // r162 (06-5)
            let corteFirma = rutaFirma.utf8.count
                + (rutaFirma.utf8.last == 47 ? 0 : 1)
            var visitadosFirma = 0
            var lecturaIncompleta = false
            guard let enumerador = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey,
                    .contentModificationDateKey, .isRegularFileKey,
                    .creationDateKey, .isDirectoryKey,
                    .isSymbolicLinkKey],
                errorHandler: { _, _ in
                    lecturaIncompleta = true
                    return false
                }) else {
                throw FalloMod(texto: "no se pudo leer la carpeta del mod")
            }
            while let hijo = enumerador.nextObject() as? URL {
                // También cuentan las carpetas vacías: sin
                // esto, millones de directorios se enumeraban
                // en cada sincronización sin tocar el tope
                // de archivos.
                visitadosFirma += 1
                guard visitadosFirma <= 200_000 else {
                    throw FalloMod(texto: "trae demasiados archivos")
                }
                let v = try? hijo.resourceValues(
                    forKeys: [.fileSizeKey,
                        .contentModificationDateKey, .isRegularFileKey,
                        .creationDateKey, .isDirectoryKey,
                        .isSymbolicLinkKey])
                // Carpetas y enlaces/especiales también
                // firman (r105, 05-5): añadir una carpeta
                // vacía no cambiaba la huella y el staging
                // viejo se servía sin ella (o con una ya
                // retirada); un enlace añadido saltaba la
                // enumeración que lo rechaza. El destino
                // de un enlace no se cuenta.
                // r169 (06-4): las tres ramas (enlace/
                // especial, carpeta, archivo) repetían
                // guarda, relativo y presupuesto por hijo
                // (hasta 200.000 en cada sincronización), y
                // el relativo se contaba entero para la
                // suma con tope. Una vez, con prefijo hasta
                // pasar el tope; mismas líneas de firma y
                // mismos lanzamientos en el mismo orden.
                if v?.isSymbolicLink == true {
                    enumerador.skipDescendants()
                }
                guard lineasFirma.count < 200_000 else {
                    throw FalloMod(texto: "trae demasiados archivos")
                }
                let relativo = String(decoding:
                    hijo.path.utf8.dropFirst(corteFirma),
                    as: UTF8.self) // r148 (06-7)
                // r147 (06-1): sin presupuesto de bytes,
                // 200.000 relativos con un prefijo común
                // largo se retenían enteros y se
                // ordenaban comparando el prefijo en
                // cada comparación, en cada
                // sincronización y antes del juicio de
                // nombres (suma <=32 MiB) de las
                // entradas. El mismo presupuesto, aquí.
                let bytesRelativo = relativo.utf8.prefix(
                    (32 << 20) - bytesFirma + 1).count // r169 (06-4)
                bytesFirma += bytesRelativo
                guard bytesFirma <= 32 << 20 else {
                    throw FalloMod(
                        texto: "trae nombres demasiado "
                            + "largos en conjunto")
                }
                if v?.isSymbolicLink == true
                    || (v?.isRegularFile != true
                        && v?.isDirectory != true) {
                    lineasFirma.append(
                        "x\(bytesRelativo):\(relativo)")
                } else if v?.isDirectory == true {
                    lineasFirma.append(
                        "d\(bytesRelativo):\(relativo)")
                } else {
                    // Relativo con longitud: un nombre con
                    // salto y «|tamaño|fecha» forjaba la
                    // huella de otro árbol y el acierto de
                    // caché se saltaba reescenificar y la
                    // puerta de contenido (el rechazo de
                    // nombres con controles va después).
                    // Creación por archivo (r83): un mod
                    // reextraído de zip conserva tamaño y
                    // mtime de cada entrada; sin ella la
                    // firma acertaba y el staging viejo
                    // (y su puerta) seguía aplicado.
                    lineasFirma.append(
                        "\(bytesRelativo):\(relativo)"
                        + "|\(v?.fileSize ?? 0)|"
                        + "\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)|"
                        + "\((v?.creationDate?.timeIntervalSince1970) ?? 0)")
                }
            }
            // Una subcarpeta ilegible no es un mod más
            // pequeño: sin esto la firma y el escenificado
            // salían de una parte y se anunciaban aplicados.
            guard !lecturaIncompleta else {
                throw FalloMod(
                    texto: "no se pudo leer la carpeta del mod completa")
            }
            // Hash por líneas (r94): el unido de
            // 200.000 líneas y su Data se construían
            // en cada sincronización.
            // r163 (06-1): sorted() copiaba las hasta
            // 200.000 líneas antes de ordenar; en el
            // sitio (es su último uso), mismo orden.
            lineasFirma.sort()
            huellaCarpeta = "|" + ModKits.sha256HexLineas(
                lineasFirma)
        }
        // Versión del escenificado en la firma: sin ella, un
        // arreglo de qué entra en el staging (la SD junto a
        // atmosphere/ y el envoltorio de más, r12; la SD
        // fuera del envoltorio Yuzu/Eden, r11) nunca llegaba
        // a un mod ya
        // escenificado, porque su firma y su manifiesto viejos
        // casaban entre sí. Subirla reescenifica una vez.
        // La 4: el romfs de un DLC en forma Yuzu/carpeta
        // con nombre de DLC se escenificó como romfs del
        // base; con la firma vieja la caché lo seguía
        // sirviendo aunque la disposición ya lo separa.
        // La 5: «RomFS/» y demás carpetas estructurales con
        // mayúsculas se escenificaron como SD; la caché
        // seguiría sirviendo esa SD sin reescenificar.
        // La 6: un plugin .nro/skyline del romfs (o un .nro
        // de la SD) se escenificó como datos en el overlay;
        // sin subirla, la caché lo seguiría sirviendo.
        // La 7: la 6 se pasó de ancha —quitaba del overlay
        // todo .nro del romfs, todo romfs/skyline/ y el
        // homebrew de switch/ en la SD, que el original
        // sirve como datos— y la canonicalización bajaba
        // a minúsculas carpetas de datos llamadas como
        // las estructurales (romfs/Data/Mods/…), con lo
        // que la huella Local no casaba con el original.
        // La 8: la puerta de contenido (main.npdm, 32
        // bits, build de .ips/.pchtxt) y la profundidad
        // exacta de los conjuntos de parches; sin
        // subirla, un mod ya escenificado de otro juego
        // o con parches hondos seguiría en la caché sin
        // pasar por la puerta ni reescenificarse.
        // La 9: la puerta lee el .pchtxt CRLF/CR y el
        // main.npdm con otra caja, y la carpeta DLC junto
        // a la propia ya no entra como SD; sin subirla, la
        // caché seguiría sirviendo el mod que ahora se
        // rechaza y esa SD vieja.
        // La 10: la carpeta DLC suelta tampoco entra como
        // SD junto a atmosphere/ ni junto a un
        // exefs_patches/ de raíz (la 9 solo apartó la de
        // la carpeta propia); sin subirla, la caché
        // seguiría sirviendo esa SD en esas disposiciones.
        // La 11: la caja del title ID, del envoltorio
        // Yuzu/Eden y del mod Ryujinx se canonicaliza;
        // sin subirla, un mod ya escenificado con lo de
        // la otra caja perdido seguiría en la caché.
        // La 12: esa canonicalización vale a cualquier
        // profundidad previa al contenido (bajo el
        // envoltorio de una descarga desempaquetada la
        // raíz devuelta no casaba con el nombre completo
        // y el romfs se saltaba); sin subirla, la caché
        // seguiría sirviendo ese staging incompleto.
        // La 13: la firma incluye todo lo que cambia el
        // veredicto sin tocar el mod — builds del pack
        // (la puerta de .ips/.pchtxt juzga contra ellos),
        // kitPort y nombre elegido (disposición DLC) — y
        // va hasheada por componentes con longitud: el
        // nombre con «|» o salto forjaba la firma de otro
        // y el acierto de caché se saltaba la puerta.
        // La 14: la huella de carpeta lleva cada relativo
        // con su longitud; sin ella, un nombre con salto
        // dentro del árbol forjaba la huella de otro árbol
        // igual que el nombre del mod forjaba la firma.
        // La 15: la disposición aparta el romfs de DLC
        // también con doble envoltorio (y el envoltorio
        // con nombre de DLC); sin subirla, la caché
        // seguía sirviendo ese romfs como del juego base
        // aunque la disposición ya lo separa.
        // La 17: un oculto bajo romfs/exefs/cheats ya
        // cuenta como contenido al detectar la
        // disposición (r44); sin subirla, un mod ya
        // escenificado sin ese archivo acertaba la
        // caché y nunca lo recibía.
        // La 18: «.» y componentes vacíos se canonicalizan
        // fuera (r45); sin subirla, un mod escenificado
        // como SD por «MiMod//romfs/…» —o con el npdm de
        // otro juego sin juzgar tras «exefs/./»— acertaba
        // la caché y la puerta/disposición nuevas nunca
        // lo volvían a mirar.
        // La 19: un zip con un componente «..» se rechaza
        // entero, como extractZip del original (r46);
        // sin subirla, el ya escenificado ignorando esa
        // entrada acertaba la caché y seguía aplicado.
        // La 20: la puerta de build lee «@nsobid-» con el
        // trim() de Java (r47); sin subirla, un mod ya
        // escenificado con su .pchtxt sin juzgar por un
        // U+0001 delante acertaba la caché y la puerta
        // nueva nunca lo volvía a mirar.
        // La 21: la identidad del juego se pliega solo en
        // ASCII y el DLC exige hex16 (r54); un mod ya
        // escenificado para un juegoID con ligadura como
        // si fuera el juego «…FF» (o con una carpeta DLC
        // de ceros a la izquierda fuera de la SD) acertaba
        // la caché y la disposición/puerta nuevas nunca
        // lo volvían a mirar.
        // La 22: plegado APFS ſ/ς/µ (r55); un mod ya
        // escenificado con su plugin «ſkyline/pluginſ»
        // en el overlay, su «romfſ» como SD o su parche
        // «.ipſ» sin juzgar acertaba la caché y nunca
        // se reescenificaba ni pasaba la puerta nueva.
        // La 23: las carpetas vacías del mod se
        // escenifican y entran en el manifiesto (r106,
        // 05-2); sin subirla, la caché servía el staging
        // sin ellas y su manifiesto no casaba con el
        // nuevo en disco.
        let componentesFirma = [
            url.lastPathComponent,
            "\(valores?.fileSize ?? 0)",
            "\(valores?.contentModificationDate?.timeIntervalSince1970 ?? 0)",
            // Creación (r83, como lineasFirma): el zip
            // sustituido conservando tamaño/mtime no
            // reescenificaba. La firma sigue siendo la
            // 22; lo ya escenificado se rehace una vez.
            "\((valores?.creationDate?.timeIntervalSince1970) ?? 0)",
            huellaCarpeta,
            buildsFirma, // r166 (06-4)
            buildPrincipal ?? "",
            mod.kitPort ?? "",
            mod.nombreArchivo ?? "",
            juegoID,
        ]
        // r163 (06-8): map+joined construía la cadena
        // entera y Data la copiaba otra vez en cada
        // sincronización; Data con reserva, mismos bytes.
        // r165 (06-7): cada componente se contaba
        // entero dos veces (reserva y prefijo «n:»),
        // con nombreArchivo/juegoID guardados de
        // megas por sincronización; una vez.
        // r173 (06-2): los componentes se copiaban
        // enteros a un Data (nombreArchivo/juegoID
        // guardados de megas) solo para hashearlo;
        // en flujo sobre los bytes contiguos, misma
        // firma.
        var contextoFirma = SHA256()
        for (i, componente) in componentesFirma.enumerated() {
            if i > 0 {
                var salto: UInt8 = 0x0A
                withUnsafeBytes(of: &salto) {
                    contextoFirma.update(bufferPointer: $0)
                }
            }
            var prefijo = "\(componente.utf8.count):"
            prefijo.withUTF8 { bytes in
                contextoFirma.update(
                    bufferPointer: UnsafeRawBufferPointer(bytes))
            }
            var componente = componente
            componente.withUTF8 { bytes in
                contextoFirma.update(
                    bufferPointer: UnsafeRawBufferPointer(bytes))
            }
        }
        let firma = "escenificado-23|"
            + ModKits.hexMinusculas(contextoFirma.finalize())
        let marca = destino.appendingPathComponent(".peanuts-firma")
        // Tope por encima del manifiesto posible (nombres
        // hasta 32 MiB más zona y bytes por línea): con
        // 16 MiB, un mod de miles de archivos con nombres
        // largos nunca acertaba la caché y se reescenificaba
        // entero en cada sincronización.
        // Prefijo y saltos por bytes antes de
        // convertir la marca entera a String
        // (r94): una marca tocada de 40 MiB sin la
        // firma se convertía y se contaba entera
        // en cada sincronización, y el conteo no
        // paraba al pasar el tope.
        let prefijoMarca = Array((firma + "\n").utf8)
        func marcaVale(_ datos: Data) -> Int {
            guard datos.starts(with: prefijoMarca)
            else { return -1 }
            var saltos = 0
            for byte in datos where byte == 0x0A {
                saltos += 1
                if saltos > 200_002 { return -1 }
            }
            return saltos
        }
        // Saltos contados antes de partir (r66,
        // ahora en marcaVale con corte): una marca
        // tocada de 40 MiB de saltos, con la firma
        // buena copiada, materializaba decenas de
        // millones de líneas y su Set en cada
        // sincronización.
        if let datosMarca = marca.datosSiNoPasaDe(40 << 20),
           case let saltosMarca = marcaVale(datosMarca),
           saltosMarca >= 0,
           let guardada = String(data: datosMarca,
                                 encoding: .utf8) {
            // Sin copiar cada línea a String dos
            // veces (r94): restoMarca era un array
            // de hasta 200.002 cadenas y el
            // manifiesto filtraba y copiaba otra
            // vez al Set.
            // r173 (06-3): split materializaba el
            // array de hasta 200.002 líneas por
            // sincronización; corte a corte abajo,
            // mismas líneas con vacías.
            // r186 (06-7): firma.count contaba
            // grafemas por sincronización; la firma
            // son 16 + 64 hex, más el salto: 81.
            let restoMarca = guardada.dropFirst(81)
            let corteFila = restoMarca.firstIndex(of: "\n")
            // La fila de marcas buena trae 5 bytes
            // («0|1|0»): sin tope, una marca tocada con
            // esa fila de 40 MiB de «a|a|a…» y la firma
            // buena copiada materializaba ~20 millones
            // de campos antes del guard de count == 3,
            // en cada sincronización (r67, gemelo del
            // de saltos de r66). Pasado el tope la caché
            // no vale y se reescenifica, como con
            // cualquier marca que no casa: lo aplicado
            // es lo mismo, solo se pierde la caché.
            let filaMarcas = corteFila.map {
                restoMarca[..<$0]
            } ?? restoMarca[...]
            // r164 (06-9): utf8.count recorría la fila
            // entera (hasta 40 MiB tocada) en cada
            // sincronización para juzgar <= 64, y map
            // copiaba los tres trozos a String.
            let marcas = filaMarcas.utf8.prefix(65).count <= 64
                ? filaMarcas.split(separator: "|")
                : []
            // Manifiesto de lo escenificado (zona/ruta|bytes):
            // si falta un archivo, sobra otro o cambió de
            // tamaño, la caché no vale y se reescenifica. Sin
            // esto, borrar un archivo del staging dejaba el
            // overlay incompleto diciendo que estaba aplicado.
            var manifiesto: Set<String> = []
            // r177 (06-8): reservaba para las 200.000 lineas de
            // la marca aunque sean vacias o repetidas.
            manifiesto.reserveCapacity(
                min(saltosMarca, 1024)) // r182 (06-8)
            var restoLineas: Substring? = corteFila.map {
                restoMarca[restoMarca.index(after: $0)...]
            }
            while let actual = restoLineas {
                let corte = actual.firstIndex(of: "\n")
                let linea = corte.map { actual[..<$0] }
                    ?? actual[...]
                if !linea.isEmpty {
                    manifiesto.insert(String(linea))
                }
                restoLineas = corte.map {
                    actual[actual.index(after: $0)...]
                }
            }
            // r175 (06-4): enDisco era un segundo conjunto de
            // hasta 200.000 lineas y sus marcadores
            // "\u{1}demasiados"/"\u{1}especial" podian venir
            // literalmente en una marca artesanal e igualar el
            // conjunto con un staging invalido. Se consume el
            // manifiesto linea a linea: lo que sobra en disco,
            // falta o es especial invalida, y se para ahi.
            var discoInvalido = false
            var enDiscoCuenta = 0
            var hayRomfs = false
            var haySdcard = false
            var hayExefs = false
            var visitadosDisco = 0
            carpetas: for carpeta in ["romfs", "sdcard",
                                      "exefs-patches"] {
                let dir = destino.appendingPathComponent(
                    carpeta, isDirectory: true)
                var lecturaIncompleta = false
                // r156 (06-3): dir.path.utf8.count se
                // recalculaba por hijo (hasta 200.000 entre
                // las tres zonas); una vez por zona.
                let corteDir = dir.path.utf8.count + 1
                let enumerador = fm.enumerator(
                    at: dir, includingPropertiesForKeys: [
                        .isRegularFileKey, .fileSizeKey],
                    errorHandler: { _, _ in
                        lecturaIncompleta = true
                        return false
                    })
                while let hijo = enumerador?.nextObject() as? URL {
                    visitadosDisco += 1
                    if visitadosDisco > 200_000 {
                        discoInvalido = true
                        break carpetas
                    }
                    let v = try? hijo.resourceValues(forKeys: [
                        .isRegularFileKey, .fileSizeKey,
                        .isDirectoryKey, .isSymbolicLinkKey])
                    // Un enlace o especial metido en el staging
                    // no salía en el manifiesto y la caché lo
                    // daba por bueno: el overlay lo servía al
                    // motor siguiendo el enlace fuera del mod.
                    if v?.isSymbolicLink == true
                        || !(v?.isRegularFile == true
                             || v?.isDirectory == true) {
                        discoInvalido = true
                        break carpetas
                    }
                    if v?.isDirectory == true {
                        // Carpetas en el manifiesto (r106,
                        // 05-2): borrar una vacía del
                        // staging no invalidaba la caché y
                        // el overlay la perdía en silencio.
                        guard enDiscoCuenta < 200_000 else {
                            discoInvalido = true
                            break carpetas
                        }
                        let relativoDir = String(decoding:
                            hijo.path.utf8.dropFirst(corteDir),
                            as: UTF8.self) // r148 (06-7)
                        guard manifiesto.remove(
                            "\(carpeta)/\(relativoDir)/|")
                            != nil
                        else {
                            discoInvalido = true
                            break carpetas
                        }
                        enDiscoCuenta += 1
                        if carpeta == "romfs" {
                            hayRomfs = true
                        } else if carpeta == "sdcard" {
                            haySdcard = true
                        } else {
                            hayExefs = true
                        }
                        continue
                    }
                    guard v?.isRegularFile == true else { continue }
                    // Staging tocado con millones de archivos:
                    // el conjunto en disco no crece sin fin;
                    // pasado el tope la caché no vale y se
                    // reescenifica (que sí tiene tope).
                    guard enDiscoCuenta < 200_000 else {
                        discoInvalido = true
                        break carpetas
                    }
                    let relativo = String(decoding:
                        hijo.path.utf8.dropFirst(corteDir),
                        as: UTF8.self) // r148 (06-7)
                    guard manifiesto.remove(
                        "\(carpeta)/\(relativo)|\(v?.fileSize ?? 0)")
                        != nil
                    else {
                        discoInvalido = true
                        break carpetas
                    }
                    enDiscoCuenta += 1
                    if carpeta == "romfs" {
                        hayRomfs = true
                    } else if carpeta == "sdcard" {
                        haySdcard = true
                    } else {
                        hayExefs = true
                    }
                }
                if lecturaIncompleta,
                   fm.fileExists(atPath: dir.path) {
                    discoInvalido = true
                    break carpetas
                }
            }
            if marcas.count == 3, !discoInvalido,
               manifiesto.isEmpty {
                // Aplicado de verdad: fuera la marca de
                // no-aplicado de un fallo anterior (el
                // cambio de carpeta ya la dejaba fuera,
                // pero el acierto de caché no mueve nada).
                try? fm.removeItem(
                    at: destino.appendingPathComponent(
                        marcaNoAplicado))
                var hecho = Escenificado()
                hecho.bookmarkNuevo = bookmarkNuevo
                hecho.codigoBinario = marcas[0] == "1"
                hecho.trucosDeMod = marcas[1] == "1"
                hecho.dlc = marcas[2] == "1"
                // Zonas desde lo ya enumerado (r94): los
                // booleanos salen de las lineas casadas al
                // consumir el manifiesto (r175, 06-4); con la
                // cache valida, una zona tiene linea suya si
                // y solo si se caso alguna de esa carpeta.
                for (clave, carpeta, presente) in [
                    ("romfs", "romfs", hayRomfs),
                    ("sd", "sdcard", haySdcard),
                    ("exefs", "exefs-patches", hayExefs)] {
                    let dir = destino.appendingPathComponent(
                        carpeta, isDirectory: true)
                    guard presente else { continue }
                    if clave == "romfs" { hecho.romfs = dir }
                    if clave == "sd" { hecho.sd = dir }
                    if clave == "exefs" { hecho.exefs = dir }
                }
                return hecho
            }
        }
        // Entradas (nombre relativo, datos o archivo) y nombres.
        // Bytes totales también: el zip tenía tope de
        // 512 MiB, pero una carpeta o un archivo suelto se
        // copiaban enteros sin sumar ni mirar el espacio
        // libre, y el staging anterior se borraba antes de
        // copiar: un mod enorme llenaba el disco y dejaba
        // al juego sin el staging que sí funcionaba.
        // Con las carpetas (r106, 05-2): solo entraban
        // archivos y una carpeta vacía del romfs se
        // perdía al escenificar (y un mod solo con
        // romfs/<vacía> se registraba, porque
        // nombresDelMod sí las lista, y al escenificar
        // caía por «sin disposición»).
        var entradas: [(nombre: String, datos: Data?,
                        archivo: URL?, carpeta: Bool)] = []
        var bytesEntradas: Int64 = 0
        func sumaBytes(_ n: Int64) {
            bytesEntradas = n > (1 << 62) - bytesEntradas
                ? 1 << 62 : bytesEntradas + max(n, 0)
        }
        // Extracción temporal del zip (r104), fuera al
        // salir se escenifique o no: si el proceso muere
        // a mitad, la limpieza de la próxima
        // sincronización la retira como hijo no vivo.
        var carpetaExtraida: URL?
        defer {
            if let carpetaExtraida {
                try? fm.removeItem(at: carpetaExtraida)
            }
        }
        if esCarpeta.boolValue {
            var visitados = 0
            var lecturaIncompleta = false
            guard let enumerador = fm.enumerator(
                at: url, includingPropertiesForKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey,
                    .isDirectoryKey, .fileSizeKey],
                errorHandler: { _, _ in
                    lecturaIncompleta = true
                    return false
                }) else {
                throw FalloMod(texto: "no se pudo leer la carpeta del mod")
            }
            var bytesNombres = 0
            // r156 (06-2): el mismo corte por hijo al
            // escenificar la carpeta (hasta 200.000); una vez,
            // como corteFirma.
            // r168 (06-9): url.path se reconstruía tres
            // veces para el corte; una, mismo corte.
            let rutaEntradas = url.path
            let corteEntradas = rutaEntradas.utf8.count
                + (rutaEntradas.utf8.last == 47 ? 0 : 1)
            while let hijo = enumerador.nextObject() as? URL {
                visitados += 1
                guard visitados <= 200_000 else {
                    throw FalloMod(texto: "trae demasiados archivos")
                }
                let relativo = String(decoding:
                    hijo.path.utf8.dropFirst(corteEntradas),
                    as: UTF8.self) // r148 (06-7)
                // r147 (06-1): el juicio de nombres (cada
                // uno <=1024, suma <=32 MiB) llegaba tras
                // materializar todas las entradas; el mismo
                // veredicto y texto, al enumerar.
                // r165 (06-9): el relativo se contaba
                // entero dos veces por hijo (200.000);
                // prefix basta: pasado 1024 se rechaza
                // igual y la suma no se usa.
                let bytesRelativo =
                    relativo.utf8.prefix(1025).count
                bytesNombres += bytesRelativo
                guard bytesRelativo <= 1024,
                      bytesNombres <= 32 << 20 else {
                    throw FalloMod(
                        texto: "trae un nombre de archivo "
                            + "con caracteres de control")
                }
                let valoresHijo = try? hijo.resourceValues(
                    forKeys: [.isRegularFileKey,
                              .isSymbolicLinkKey,
                              .isDirectoryKey, .fileSizeKey])
                // Un enlace dentro del mod copiaba su destino
                // de fuera de la carpeta elegida al overlay
                // (y un FIFO bloqueaba la copia).
                guard valoresHijo?.isSymbolicLink != true,
                      valoresHijo?.isRegularFile == true
                          || valoresHijo?.isDirectory == true
                else {
                    throw FalloMod(
                        texto: "trae un enlace simbólico o un "
                            + "archivo especial (\(relativo))")
                }
                if valoresHijo?.isRegularFile == true {
                    sumaBytes(Int64(valoresHijo?.fileSize ?? 0))
                    entradas.append((relativo, nil, hijo, false))
                } else if valoresHijo?.isDirectory == true {
                    entradas.append((relativo, nil, nil, true))
                }
                if entradas.count > 200_000 {
                    throw FalloMod(texto: "trae demasiados archivos")
                }
            }
            guard !lecturaIncompleta else {
                throw FalloMod(
                    texto: "no se pudo leer la carpeta del mod completa")
            }
        } else if ModsYTrucosAplicados.esExtensionZip(url) {
            // En flujo entrada a entrada (r104), como al
            // restaurar partidas (r103): antes el zip
            // entero, su copia a bytes y todas las
            // entradas descomprimidas vivían en memoria
            // a la vez (~1,5 GiB en el tope de 512 MiB)
            // y escenificar moría por jetsam en su
            // propio límite declarado. Cada entrada se
            // vuelca a un archivo temporal nombrado por
            // índice —el nombre del zip nunca es ruta,
            // así duplicados, «\» y componentes largos
            // se juzgan como antes en disposición,
            // puerta y staging— y de ahí se copia al
            // staging como una carpeta. Mismos topes.
            // Sin tamaño en disco no es «0»: un FIFO o un
            // archivo que crece se cargaba entero sin tope.
            let tamanoZip = valores?.fileSize ?? Int.max
            guard tamanoZip <= 512 << 20 else {
                throw FalloMod(texto: "el zip pasa de 512 MiB "
                    + "o no se pudo leer; añádelo descomprimido "
                    + "como carpeta")
            }
            let extraida = raiz.appendingPathComponent(
                ".extraido-\(mod.id)-\(UUID().uuidString)",
                isDirectory: true)
            carpetaExtraida = extraida
            do {
                try fm.createDirectory(
                    at: extraida, withIntermediateDirectories: true)
                var indice = 0
                var bytesNombresZip = 0
                try ZipPnc.extraerEnFlujo(
                    url, maximoTotal: 512 << 20,
                    maximoEntradas: 200_000,
                    antesDeEscribir: { total, entradasZip in // r251 (05-2)
                        // Espacio antes de la primera
                        // entrada, como el preflight de
                        // abajo: sin él el disco se
                        // llenaba a mitad de extraer.
                        var ancestro = raiz
                        while !fm.fileExists(
                                  atPath: ancestro.path),
                              ancestro.pathComponents.count > 1 {
                            ancestro = ancestro
                                .deletingLastPathComponent()
                        }
                        if let libre = (try? ancestro
                                .resourceValues(forKeys: [
                                    .volumeAvailableCapacityForImportantUsageKey]))?
                                .volumeAvailableCapacityForImportantUsage,
                           libre < Int64(total)
                               + Int64(entradasZip) * 4096
                               + (16 << 20) { // r251 (05-2)
                            throw FalloMod(
                                texto: "no hay espacio libre para "
                                    + "escenificarlo (necesita unos "
                                    + "\(numeroEspanol(Int((Int64(total) + Int64(entradasZip) * 4096) / (1 << 20)))) MiB además " // r251 (05-2)
                                    + "de lo ya escenificado); libera "
                                    + "espacio o quita otros mods")
                        }
                    },
                    entrada: { nombre, descomprimido, escribir in
                        // «..» en cualquier entrada (también
                        // de carpeta) rechaza el zip entero,
                        // como extractZip del original.
                        // r147 (06-1): nombre imposible o suma
                        // pasada, antes de volcar la entrada;
                        // mismo veredicto y texto que el
                        // juicio posterior de nombres.
                        // r155 (06-9): utf8.count dos veces por
                        // entrada (200.000); cuenta una vez.
                        // r168 (06-6): gemelo; pasado 1025
                        // se rechaza igual y la suma no se
                        // usa, prefijo basta.
                        let bytesNombre =
                            nombre.utf8.prefix(1026).count
                        bytesNombresZip += bytesNombre
                        guard bytesNombre <= 1025,
                              bytesNombresZip <= 32 << 20 else {
                            throw FalloMod(
                                texto: "trae un nombre de "
                                    + "archivo con caracteres "
                                    + "de control")
                        }
                        guard !Self.tieneComponentePuntoPunto(
                            nombre) else { // r148 (06-6)
                            throw FalloMod(
                                texto: "el zip trae una ruta "
                                    + "insegura («..»): no se ha "
                                    + "aplicado")
                        }
                        // r161 (06-5): hasSuffix("/") por
                        // entrada del zip en flujo (200.000),
                        // gemelo que r160 no tocó; el último
                        // byte decide, mismo veredicto.
                        if nombre.utf8.last == 0x2F {
                            entradas.append(
                                (String(nombre.dropLast()),
                                 nil, nil, true))
                            return
                        }
                        let destinoEntrada = extraida
                            .appendingPathComponent("\(indice)")
                        indice += 1
                        try escribir(destinoEntrada)
                        entradas.append(
                            (nombre, nil, destinoEntrada, false))
                        sumaBytes(Int64(descomprimido))
                    })
            } catch let fallo as FalloMod {
                throw fallo
            } catch {
                // La vía en flujo exige directorio central
                // íntegro; un zip pequeño sin él (o con
                // descriptor zip64) se leía antes por las
                // cabeceras locales y sigue leyéndose así,
                // acotado a 32 MiB para no volver al pico
                // de memoria. El grande sin central se
                // rechaza con el texto de siempre.
                entradas = []
                bytesEntradas = 0
                guard tamanoZip <= 32 << 20,
                      let datos = url.datosSiNoPasaDe(32 << 20),
                      ModKits.totalDescomprimidoEnZip(
                          datos, maximo: 512 << 20,
                          maximoEntradas: 200_000),
                      let leidas = try? ZipPnc.leer(
                          datos, maximoTotal: 512 << 20,
                          maximoEntradas: 200_000) else {
                    throw FalloMod(texto: "ese zip no se puede leer "
                        + "o descomprime más de 512 MiB; añádelo "
                        + "descomprimido como carpeta")
                }
                // r180 (06-1): contains, map y suma eran
                // tres pasadas sobre las hasta 200.000
                // entradas del repliegue; una, con el
                // mismo rechazo «..» y la misma suma.
                entradas.reserveCapacity(
                    min(leidas.count, 8192))
                for entrada in leidas {
                    // r199 (06-8): nombre/datos de la
                    // entrada releidos por rama (hasta
                    // 200.000 del repliegue zip).
                    let nombreLeida = entrada.nombre
                    guard !Self.tieneComponentePuntoPunto(
                        nombreLeida) // r148 (06-6)
                    else {
                        throw FalloMod(
                            texto: "el zip trae una ruta "
                                + "insegura («..»): no se "
                                + "ha aplicado")
                    }
                    if nombreLeida.utf8.last == 0x2F {
                        entradas.append(
                            (String(nombreLeida
                                        .dropLast()),
                             nil, nil, true))
                    } else {
                        let datosLeida = entrada.datos
                        entradas.append(
                            (nombreLeida,
                             datosLeida, nil, false))
                        sumaBytes(
                            Int64(datosLeida.count))
                    }
                }
            }
        } else {
            sumaBytes(Int64(valores?.fileSize ?? 0))
            entradas = [(url.lastPathComponent, nil, url, false)]
        }
        // r174 (06-2): map copiaba los hasta 200.000
        // nombres antes de juzgarlos; un nombre con
        // controles o imposible se rechazaba con la
        // copia ya hecha. Se juzga sobre las entradas
        // y la lista solo se materializa si vale,
        // mismos nombres para disposición y puerta.
        // Sin controles en las rutas: un salto o tabulador
        // en un nombre rompía la firma y el manifiesto del
        // staging (líneas que se pueden forjar) y la huella
        // Local de ese romfs.
        // Ni rutas imposibles: un zip con «romfs/a/a/a…»
        // de decenas de miles de componentes construía la
        // salida componente a componente (cuadrático) y
        // los nombres sumados inflaban firma/manifiesto.
        // r151 (06-3): split materializaba los componentes y
        // unicodeScalars segmentaba cada nombre (200.000 de
        // hasta 1 KiB) para tres juicios de bytes. Una pasada:
        // total con corte, componentes no vacíos como split, y
        // controles U+0000-001F/U+007F-009F por su UTF-8
        // (C2 80-9F para los últimos). Mismos veredictos.
        var nombresValidos = true
        var bytesNombres = 0
        // r182 (06-10): canonicos en la misma pasada que valida
        // los nombres (la barra invertida se juzga en su bucle
        // de bytes); sin contains("\\") que reescanee cada
        // nombre. Si un nombre no vale, se descarta con el
        // rechazo de abajo, como antes.
        var canonicos: [String] = []
        canonicos.reserveCapacity(min(entradas.count, 8192))
        for entrada in entradas {
            let nombre = entrada.nombre
            // r168 (06-7): pasado 1024 se rechaza igual
            // y la suma no se usa; prefijo, no el nombre
            // entero (200.000).
            let bytesNombre = nombre.utf8.prefix(1025).count
            bytesNombres += bytesNombre
            guard bytesNombres <= 32 << 20,
                  bytesNombre <= 1024 else {
                nombresValidos = false
                break
            }
            var componentes = 0
            var enComponente = false
            var anterior: UInt8 = 0
            var barraInvertida = false
            for byte in nombre.utf8 {
                if byte == 0x5C { barraInvertida = true }
                if byte < 0x20 || byte == 0x7F
                    || (anterior == 0xC2
                        && (0x80...0x9F).contains(byte)) {
                    nombresValidos = false
                    break
                }
                if byte == 0x2F {
                    enComponente = false
                } else if !enComponente {
                    enComponente = true
                    componentes += 1
                    if componentes > 64 {
                        nombresValidos = false
                        break
                    }
                }
                anterior = byte
            }
            if !nombresValidos { break }
            canonicos.append(ModKits.nombreCanonicoMod(
                barraInvertida
                    ? nombre.replacingOccurrences(
                        of: "\\", with: "/")
                    : nombre))
        }
        guard nombresValidos else {
            throw FalloMod(texto: "trae un nombre de archivo "
                + "con caracteres de control")
        }
        // Canónicos una vez para disposición,
        // mapa, puerta y bucle (r94): cada uno
        // recanonicalizaba los hasta 200.000
        // nombres.
        // r181 (06-2): sin materializar el [String] de
        // nombres solo para canonicosMod/disposicion/
        // rechazo (otro array junto a entradas y
        // canonicos). Canonicos directo de las entradas
        // con el mismo calculo de canonicosMod, y como
        // nombres van los propios canonicos: con
        // canonicos dados, disposicion juzga sobre
        // ellos y rechazo solo usaba nombres para
        // recalcularlos. Mismos canonicos y disposicion
        // sin tocar la firma de ModKits.
        // (canonicos ya construidos arriba, r182 06-10)
        guard let disposicion = ModKits.disposicion(
            nombres: canonicos, titleID: juegoID,
            nombreElegido: Self.nombreElegido(
                mod.nombreArchivo ?? url.lastPathComponent),
            canonicos: canonicos)
        else {
            throw FalloMod(texto: "sin disposición de mod reconocida "
                + "(romfs/exefs, Atmosphère, Yuzu/Eden o Ryujinx)")
        }
        if let otro = disposicion.otroJuego {
            throw FalloMod(texto: "es para otro juego (title ID "
                + "\(otro))")
        }
        if let rechazo = disposicion.rechazo {
            throw FalloMod(texto: rechazo)
        }
        // La misma puerta de contenido que al registrar:
        // un mod registrado antes de ella, o cambiado
        // en su carpeta/zip tras registrarlo, aplicaba
        // su romfs aunque su main.npdm o sus parches
        // fueran de otro juego o versión. Las entradas
        // ya están leídas (zip) o son archivos de la
        // carpeta elegida sin enlaces (comprobado
        // arriba); solo se lee lo que la puerta pide.
        // Todas las variantes de cada nombre canónico:
        // un zip con «EXEFS/main.npdm» de otro juego y
        // «exefs/main.npdm» de este canonicaliza los dos
        // al mismo nombre, y quedarse con el último
        // dejaba pasar el malo si el bueno iba después
        // (el exefs sin parches no choca de destino al
        // escenificar, así que nada más lo paraba).
        // r174 (06-3): el mapa por canónico se construía
        // entero (hasta 200.000 entradas) antes de la
        // puerta, aunque esta no pidiera leer nada (sin
        // main.npdm ni parches candidatos); perezoso al
        // primer leer, mismo contenido cuando se pide.
        // r175 (06-5): al primer leer se construia el mapa de
        // las hasta 200.000 entradas aunque la puerta pidiera
        // unas variantes; se indexa solo lo pedido y se acumula
        // entre llamadas (main.npdm y luego el lote .pchtxt).
        struct HuellaVariante: Hashable {
            let cuenta: Int
            let hash: Int
        }
        var entradaPorCanonico:
            [String: [(datos: Data?, archivo: URL?)]] = [:]
        var canonicosIndexados: Set<String> = []
        // r182 (06-1): al segundo lote grande se indexan todas
        // las entradas una vez y se reusa entre llamadas, en
        // vez de reescanear las hasta 200.000 por lote de
        // .pchtxt. Mismos contenidos e incompleto.
        var indiceCompleto = false
        var lotesConBusqueda = 0
        if let rechazo = rechazoContenidoMod(
            nombres: canonicos, canonicos: canonicos,
            disposicion: disposicion,
            juegoID: juegoID, conKit: mod.kitPort != nil,
            buildsModulos: buildsModulos,
            buildPrincipal: buildPrincipal,
            leer: { pedidos in
                // r178 (06-8): filter copiaba los pedidos
                // (hasta 4.096) antes del conjunto; directo.
                var buscados: Set<String> = []
                buscados.reserveCapacity(min(pedidos.count, 1024))
                for pedido in pedidos
                where !canonicosIndexados.contains(pedido) {
                    buscados.insert(pedido)
                }
                if !buscados.isEmpty, !indiceCompleto {
                    lotesConBusqueda += 1
                    if lotesConBusqueda >= 2,
                       buscados.count > 64 {
                        indiceCompleto = true
                        entradaPorCanonico = [:]
                        entradaPorCanonico.reserveCapacity(
                            min(entradas.count, 8192))
                        for (indice, entrada)
                            in entradas.enumerated() {
                            entradaPorCanonico[
                                canonicos[indice], default: []]
                                .append((entrada.datos,
                                         entrada.archivo))
                        }
                    } else {
                        for (indice, entrada)
                            in entradas.enumerated() {
                            // r202 (06-4): canonicos[indice]
                            // se reindexaba en el juicio de
                            // buscado y en la clave, por
                            // entrada (200.000); una vez.
                            let canonicoEntrada =
                                canonicos[indice]
                            guard buscados.contains(
                                canonicoEntrada)
                            else { continue }
                            entradaPorCanonico[
                                canonicoEntrada, default: []]
                                .append((entrada.datos,
                                         entrada.archivo))
                        }
                        canonicosIndexados.formUnion(buscados)
                    }
                }
                var salida: [String: [Data]] = [:]
                // r180 (06-7): sin reserva, el diccionario
                // rehasheaba al crecer por pedido presente.
                salida.reserveCapacity(
                    min(pedidos.count, 1024))
                var bytesSalida = 0
                var incompleto = false
                // r148 (06-2): bytesSalida solo sumaba
                // contenidos únicos; variantes idénticas de
                // 1 MiB se leían y hasheaban sin acercarse al
                // tope (200.000 variantes = ~200 GiB leídos
                // al escenificar). Mismo tope de pedidas
                // intentadas que datosEnZip (r147 08-1).
                var pedidas = 0
                pedidosLoop: for pedido in pedidos {
                    // Sin variantes idénticas repetidas:
                    // juzgar el mismo contenido miles de
                    // veces no dice nada nuevo. Las de
                    // carpeta son archivos distintos y se
                    // leen igual (≤1 MiB cada uno).
                    // r182 (06-3): huella (tamano + hash), no
                    // Set<Data> reteniendo cada variante; en
                    // colision de huella se compara contra lo
                    // ya guardado en salida. Mismas variantes.
                    var huellas: Set<HuellaVariante> = []
                    let variantes = entradaPorCanonico[pedido] ?? []
                    // r139 (06-9): a lo sumo una huella por variante.
                    huellas.reserveCapacity(min(variantes.count, 8192))
                    for entrada in variantes {
                        pedidas += 1
                        if pedidas > 8192 {
                            incompleto = true
                            break pedidosLoop
                        }
                        // Tope como en registrar (r70):
                        // la puerta pide ahora hasta
                        // 4.096 nombres de una vez y sin
                        // tope aquí una carpeta con
                        // 4.096 .pchtxt de 1 MiB cargaba
                        // 4 GiB al escenificar. Lo cortado
                        // se declara incompleto y la
                        // puerta rechaza con motivo.
                        if incompleto { continue }
                        let datos: Data?
                        // Pedida que existe pero pasa
                        // del tope de lectura (r108,
                        // 05-9): datos nil sin marcar
                        // incompleto daba por bueno un
                        // main.npdm/.pchtxt de más de
                        // 1 MiB sin juzgarlo.
                        if let enMemoria = entrada.datos {
                            if enMemoria.count > 1 << 20 {
                                incompleto = true
                            }
                            datos = enMemoria.count <= 1 << 20
                                ? enMemoria : nil
                        } else if let archivo = entrada.archivo {
                            datos = archivo
                                .datosSiNoPasaDe(1 << 20)
                            if datos == nil {
                                incompleto = true
                            }
                        } else {
                            datos = nil
                        }
                        if let datos {
                            let huella = HuellaVariante(
                                cuenta: datos.count,
                                hash: datos.hashValue)
                            let repetida = huellas.contains(huella)
                                && (salida[pedido] ?? []).contains {
                                    $0.count == datos.count
                                        && $0 == datos
                                }
                            if repetida {
                                continue
                            }
                            // Tope juzgado antes de retener
                            // (r182, 06-3): lo que no entra no
                            // queda en el conjunto.
                            if bytesSalida + datos.count
                                > 64 << 20 {
                                incompleto = true
                                continue
                            }
                            huellas.insert(huella)
                            bytesSalida += datos.count
                            salida[pedido, default: []]
                                .append(datos)
                        }
                    }
                }
                return (salida, incompleto)
            }) {
            throw FalloMod(texto: rechazo)
        }
        var hecho = Escenificado()
        hecho.bookmarkNuevo = bookmarkNuevo
        hecho.dlc = !disposicion.dlc.isEmpty
        hecho.trucosDeMod = disposicion.tieneTrucos
        // Espacio libre antes de copiar nada: con el staging
        // anterior aún en su sitio (se cambia al final), lo
        // nuevo tiene que caber entero además de él.
        var ancestroLibre = raiz
        while !fm.fileExists(atPath: ancestroLibre.path),
              ancestroLibre.pathComponents.count > 1 {
            ancestroLibre = ancestroLibre
                .deletingLastPathComponent()
        }
        if let libre = (try? ancestroLibre.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage,
           libre < bytesEntradas
               + Int64(entradas.count) * 4096 + (16 << 20) {
            // r251 (05-2): bloques/metadatos y manifiesto de
            // hasta 200.000 entradas no entraban en el
            // total; el manifiesto solo ya pasa de
            // 16 MiB con nombres largos y el disco se
            // llenaba tras pasar el preflight, como
            // contaban companion (r110) y nube.
            throw FalloMod(texto: "no hay espacio libre para "
                + "escenificarlo (necesita unos "
                + "\(numeroEspanol(Int((bytesEntradas + Int64(entradas.count) * 4096) / (1 << 20)))) MiB además de lo "
                + "ya escenificado); libera espacio o quita "
                + "otros mods")
        }
        // Se escenifica en una carpeta hermana y se cambia
        // al completar: borrar lo anterior antes de copiar
        // dejaba sin staging si la copia fallaba o el disco
        // se llenaba a mitad.
        let destinoTrabajo = raiz.appendingPathComponent(
            ".nuevo-\(mod.id)-\(UUID().uuidString)",
            isDirectory: true)
        var manifiesto: [String] = []
        // r180 (06-9): manifiesto y conjuntos de destino
        // crecian sin reserva sobre las hasta 200.000
        // entradas; inicial acotada, mismo contenido.
        // r199 (06-7): la reserva acotada se
        // recalculaba en las cuatro colecciones.
        let reservaEntradas = min(entradas.count, 8192)
        manifiesto.reserveCapacity(reservaEntradas)
        // r148 (06-5): zonas/parches al escenificar, sin
        // reescanear el manifiesto por zona al cerrar.
        var zonasEscenificadas: Set<String> = []
        var hayParchesExefs = false
        // r176 (06-3): vistos y archivo retenian las
        // mismas claves (hasta 200.000) dos veces; un
        // diccionario, el valor dice si era archivo.
        var destinosVistos: [String: Bool] = [:]
        destinosVistos.reserveCapacity(
            reservaEntradas) // r180 (06-9)
        // Huellas, no las cadenas prefijo: retenerlas
        // todas con 200.000 entradas de 64 componentes
        // inflaba la escenificación, como en el
        // companion (r107, 05-3).
        var destinosAncestro: Set<UInt64> = []
        destinosAncestro.reserveCapacity(
            reservaEntradas) // r180 (06-9)
        var destinosArchivoHuella: Set<UInt64> = []
        destinosArchivoHuella.reserveCapacity(
            reservaEntradas) // r180 (06-9)
        // Conjunto: contains sobre el array por cada
        // entrada era cuadrático con un mod de miles de
        // archivos SD.
        let archivosSD = Set(disposicion.archivosSD)
        // Prefijo de parches una vez (r94): se
        // recalculaba —con su concatenación de
        // raíz— por cada entrada.
        let prefijoParches = prefijoParchesDe(disposicion)
        // r156 (06-5): prefijoParches/raiz/prefijoSD
        // .utf8.count se recontaban por entrada (hasta
        // 200.000); una vez, mismo corte.
        let bytesPrefijoParches = prefijoParches?.utf8.count ?? 0
        let bytesRaiz = disposicion.raiz.utf8.count
        let bytesPrefijoSD = disposicion.prefijoSD.utf8.count
        // r156 (06-6): destinoTrabajo.path se reconstruía
        // por entrada para la ruta de salida; una vez.
        let rutaDestinoTrabajo = destinoTrabajo.path + "/"
        var carpetasCreadas: Set<String> = []
        carpetasCreadas.reserveCapacity(
            min(entradas.count, 8192)) // r180 (06-9)
        var bytesCarpetas = 0
        do {
            for (indice, entrada) in entradas.enumerated() {
                // La misma canonicalización que la
                // disposición: «RomFS/x» detectado como
                // romfs tiene que casar aquí con «romfs/»
                // o se saltaba al escenificar.
                let nombre = canonicos[indice]
                var relativo: String?
                var zona: String?
                // Solo los parches donde la disposición
                // los pone y a su profundidad exacta
                // (<conjunto>/<archivo>): suelto en
                // exefs_patches/, más hondo, o en un
                // exefs_patches/ de otro sitio del paquete
                // no lo lee el constructor, y escenificarlo
                // emitía como parche lo que el original
                // deja como SD o ignora.
                // r175 (06-6): dentro/resto se copiaban enteros
                // por entrada (200.000) antes de juzgar rama, y
                // relativo los copiaba otra vez; los juicios van
                // sobre la vista de bytes y solo se copia lo que
                // entra. Mismos veredictos y mismo relativo.
                if let prefijoParches,
                   nombre.hasPrefix(prefijoParches) {
                    let dentroBytes = nombre.utf8
                        .dropFirst(bytesPrefijoParches)
                    // r157 (06-6): split materializaba los
                    // componentes por entrada (200.000)
                    // para juzgar que son dos; tramos por
                    // bytes con corte al tercero.
                    let dentroComponentes = {
                        var componentes = 0
                        var enComponente = false
                        for byte in dentroBytes {
                            if byte == 47 {
                                enComponente = false
                            } else if !enComponente {
                                componentes += 1
                                enComponente = true
                                if componentes > 2 { break }
                            }
                        }
                        return componentes
                    }()
                    if dentroComponentes == 2 {
                        let dentro = String(
                            decoding: dentroBytes,
                            as: UTF8.self)
                        if esParche(dentro) {
                            relativo = dentro
                            zona = "exefs-patches"
                        }
                    }
                } else if nombre.hasPrefix(disposicion.raiz) {
                    let restoBytes = nombre.utf8
                        .dropFirst(bytesRaiz)
                    // r160 (06-9): tres hasPrefix por entrada
                    // (200.000); el primer byte decide cuál
                    // puede casar, como zonasPresentes r159.
                    let primeroResto = restoBytes.first
                    if primeroResto == 0x72,
                       restoBytes.prefix(6).elementsEqual(
                           "romfs/".utf8) {
                        if disposicion.soloDLC { continue }
                        relativo = String(decoding: restoBytes.dropFirst(6), as: UTF8.self)
                        zona = "romfs"
                    } else if primeroResto == 0x65,
                              restoBytes.prefix(6)
                                  .elementsEqual(
                                      "exefs/".utf8) {
                        // El exefs de una carpeta solo-DLC
                        // no es del mod (dlcSinExefs): ni
                        // sus parches se aplican al base.
                        if disposicion.dlcSinExefs { continue }
                        let dentroBytes = restoBytes
                            .dropFirst(6)
                        // Parche hijo directo de exefs/, como
                        // el patchSet del original; en una
                        // subcarpeta es código sin aplicar.
                        if !dentroBytes.contains(47) {
                            let dentro = String(
                                decoding: dentroBytes,
                                as: UTF8.self)
                            if esParche(dentro) {
                                relativo = dentro
                                zona = "exefs-patches"
                            } else {
                                hecho.codigoBinario = true
                                continue
                            }
                        } else {
                            hecho.codigoBinario = true
                            continue
                        }
                    } else if primeroResto == 0x63,
                              restoBytes.prefix(7)
                                  .elementsEqual(
                                      "cheats/".utf8) {
                        if !disposicion.dlcSinExefs {
                            hecho.trucosDeMod = true
                        }
                        continue
                    } else if archivosSD.contains(nombre) {
                        // Solo el nombre entero: la
                        // disposición registra la SD con su
                        // nombre completo (fuera del
                        // envoltorio, o con el prefijo al
                        // desenvolver), y casar también el
                        // resto metía como SD lo de dentro
                        // del envoltorio («MiMod/engage/x»
                        // si fuera había «engage/x»): las
                        // dos caían en el mismo destino y el
                        // mod entero fallaba por duplicado,
                        // o entraba SD no anunciada.
                        relativo = String(
                            decoding: restoBytes,
                            as: UTF8.self)
                        zona = "sdcard"
                    } else if !restoBytes.contains(47) {
                        let resto = String(
                            decoding: restoBytes,
                            as: UTF8.self)
                        if esParche(resto) {
                            relativo = resto
                            zona = "exefs-patches"
                        }
                    }
                } else if archivosSD.contains(nombre) {
                    // SD fuera del envoltorio Yuzu/Eden (p. ej.
                    // engage/mods/… junto a MiMod/romfs/…): la
                    // disposición la registraba y el resumen la
                    // anunciaba, pero al no llevar el prefijo de
                    // la raíz no entraba en ninguna rama y se
                    // saltaba en silencio; el overlay SD no la
                    // llevaba nunca.
                    // Sin el envoltorio de más: la SD es
                    // engage/…, no <envoltorio>/engage/…
                    relativo = nombre.hasPrefix(
                        disposicion.prefijoSD)
                        ? String(decoding: nombre.utf8
                            .dropFirst(bytesPrefijoSD),
                                 as: UTF8.self) // r148 (06-7)
                        : nombre
                    zona = "sdcard"
                }
                guard let relativo, let zona, !relativo.isEmpty
                else { continue }
                // Código disfrazado de datos: un plugin
                // romfs/skyline/plugins/*.nro o un .nro de
                // la SD (los de Mod.nros del original) no
                // entra en el overlay del arranque normal,
                // como el exefs: necesita la construcción
                // con mods que lo reescribe. Se
                // escenificaba como un archivo más y el
                // resumen lo anunciaba solo como
                // «archivos». El resto del romfs/skyline/,
                // un .nro en otra parte del romfs y el
                // homebrew de switch/ en la SD son datos
                // que el original sirve tal cual.
                // Prefijo/sufijo plegados por los
                // bordes (r94): se plegaba el
                // relativo entero por archivo.
                if (zona == "romfs"
                        && ModKits.prefijoPlegadoAPFS(
                            relativo, "skyline/plugins/")
                        && ModKits.sufijoPlegadoAPFS(
                            relativo, ".nro"))
                    || (zona == "sdcard"
                        && ModKits.sufijoPlegadoAPFS(
                            relativo, ".nro")
                        && !ModKits.prefijoPlegadoAPFS(
                            relativo, "switch/")) {
                    hecho.codigoBinario = true
                    continue
                }
                // r153 (06-3): split materializaba los
                // componentes por entrada (200.000) para
                // tres juicios (255 bytes, «.»/«..», vacío)
                // que re-recorrían el array. Una pasada por
                // bytes con los mismos veredictos y el
                // mismo orden de errores: primero el de
                // 255, luego el de ruta que sale.
                // Componente que APFS no admite (r109,
                // 05-8): pasaba hasta crear la carpeta o
                // copiar y moría con el error genérico
                // del sistema, sin nombrar la ruta.
                var componenteLargo = false
                // r160 (06-10): hasPrefix("/") y, al canonizar,
                // contains("//")+hasSuffix("/") re-recorrían
                // el relativo por entrada (200.000) tras esta
                // pasada; primera/doble/última barra salen
                // de ella (relativo no vacío, guard de arriba).
                var rutaSale = false
                var hayComponente = false
                var largoParte = 0
                var puntosParte = 0
                var dobleBarra = false
                var ultimaBarra = false
                var esPrimero = true
                for byte in relativo.utf8 {
                    if esPrimero {
                        rutaSale = byte == 0x2F
                        esPrimero = false
                    }
                    if byte == 0x2F {
                        if ultimaBarra { dobleBarra = true }
                        ultimaBarra = true
                        if largoParte > 0 {
                            hayComponente = true
                            if largoParte <= 2,
                               puntosParte == largoParte {
                                rutaSale = true
                            }
                        }
                        largoParte = 0
                        puntosParte = 0
                    } else {
                        ultimaBarra = false // r160 (06-10)
                        largoParte += 1
                        if byte == 0x2E { puntosParte += 1 }
                        if largoParte > 255 {
                            componenteLargo = true
                        }
                    }
                }
                if largoParte > 0 {
                    hayComponente = true
                    if largoParte <= 2,
                       puntosParte == largoParte {
                        rutaSale = true
                    }
                }
                guard !componenteLargo else {
                    throw FalloMod(
                        texto: "trae un nombre de más de "
                            + "255 bytes en «" + zona + "/"
                            + textoSeguroAcotado(
                                relativo, maximo: 128)
                            + "»")
                }
                guard hayComponente, !rutaSale else {
                    throw FalloMod(
                        texto: "una ruta sale del mod: "
                            + textoSeguroAcotado(
                                nombre, maximo: 128))
                }
                // Ruta canónica (sin componentes vacíos):
                // «romfs//a» y «romfs/a» caen en el mismo
                // archivo y la clave/manifiesto con el
                // relativo crudo no lo veían duplicado ni
                // casaban con lo escenificado en disco.
                // Sin vacíos ni barra final, el relativo
                // ya es el canónico (r94): joined
                // copiaba cada ruta por archivo.
                // r158 (06-6): split+joined materializaba
                // los componentes y copiaba la ruta por
                // entrada (200.000); por bytes se colapsan
                // las barras y cae la final, que es lo que
                // split (sin vacíos) + joined hacía. La
                // barra es un byte ASCII: mismos bytes.
                let canonico: String = {
                    guard dobleBarra || ultimaBarra // r160 (06-10)
                    else { return relativo }
                    var salida: [UInt8] = []
                    salida.reserveCapacity(relativo.utf8.count)
                    var barraPrevia = true
                    for byte in relativo.utf8 {
                        if byte == 0x2F {
                            if barraPrevia { continue }
                            barraPrevia = true
                        } else {
                            barraPrevia = false
                        }
                        salida.append(byte)
                    }
                    if salida.last == 0x2F {
                        salida.removeLast()
                    }
                    return String(decoding: salida, as: UTF8.self)
                }()
                // Dos entradas a la misma ruta (también por
                // mayúsculas): la última pisaba a la primera
                // en silencio y la huella era de la otra.
                // r205 (06-1): var desde el principio;
                // abajo se redeclara como var para
                // withUTF8 y en el mismo ambito no
                // compilaba (invalid redeclaration).
                var claveDestino = ModKits.claveAPFS(
                    zona + "/" + canonico)
                // Archivo ancestro de otra entrada
                // o descendiente de un archivo
                // (r108, 05-8): romfs/a archivo con
                // romfs/a/b pasaba la clave exacta
                // y moría al crear la carpeta en
                // .nuevo-… con el error genérico.
                // r153 (06-1): split materializaba los
                // componentes de la clave y cada uno se
                // copiaba a Data, con otro Data([0x2F]) por
                // componente (200.000 entradas de hasta 64).
                // Una pasada por bytes, como ancestrosDe
                // del companion (r152, 05-5): componentes no
                // vacíos como split, unidos por una barra
                // (la que precede al componente), ancestro
                // todo componente menos el último no vacío.
                // Mismos prefijos hasheados y misma huella
                // final.
                var ancestrosClave: [UInt64] = []
                ancestrosClave.reserveCapacity(8)
                var contextoClave = SHA256()
                // r173 (06-1): Array(utf8) copiaba la
                // clave entera por entrada (200.000);
                // sobre el almacenamiento contiguo,
                // mismas huellas.
                // r205 (06-1): ya es var (arriba).
                var huellaDestino: UInt64 = 0
                claveDestino.withUTF8 { bytesClave in
                let ultimoUtilClave = bytesClave
                    .lastIndex(where: { $0 != 0x2F }) ?? -1
                var primeroClave = true
                var inicioClave = 0
                var iClave = 0
                // r204 (06-10): bytesClave.count se
                // releia en la condicion y en el juicio
                // de fin por byte de la clave (200.000
                // entradas); una vez, mismas huellas.
                let cuentaBytesClave = bytesClave.count
                while iClave <= cuentaBytesClave {
                    if iClave == cuentaBytesClave
                        || bytesClave[iClave] == 0x2F {
                        if iClave > inicioClave {
                            // r154 (06-9): el trozo aún se
                            // copiaba a Data por componente
                            // (200.000 entradas de hasta 64);
                            // update por puntero, mismos
                            // bytes hasheados.
                            contextoClave.update(
                                bufferPointer:
                                    UnsafeRawBufferPointer(
                                        UnsafeBufferPointer(
                                            rebasing: bytesClave[
                                                (primeroClave
                                                 ? inicioClave
                                                 : inicioClave - 1)
                                                    ..<iClave])))
                            primeroClave = false
                            if iClave <= ultimoUtilClave {
                                var copia = contextoClave
                                var huella: UInt64 = 0
                                for byte in copia.finalize()
                                    .prefix(8) {
                                    huella = huella << 8
                                        | UInt64(byte)
                                }
                                ancestrosClave.append(huella)
                            }
                        }
                        inicioClave = iClave + 1
                    }
                    iClave += 1
                }
                for byte in contextoClave.finalize()
                    .prefix(8) {
                    huellaDestino = huellaDestino << 8
                        | UInt64(byte)
                }
                }
                if ancestrosClave.contains(where: {
                       destinosArchivoHuella.contains($0)
                   }) || (!entrada.carpeta
                       && destinosAncestro
                           .contains(huellaDestino)) {
                    throw FalloMod(
                        texto: "trae «" + zona + "/"
                            + textoSeguroAcotado(
                                canonico, maximo: 128)
                            + "» como archivo "
                            + "y como carpeta a la vez")
                }
                // r203 (06-5): entrada.carpeta se
                // leia en el conflicto, el registro y
                // el juicio de archivo, por entrada
                // del zip; una vez.
                let esCarpetaEntrada = entrada.carpeta
                if let eraArchivo = destinosVistos[claveDestino] {
                    // Carpeta repetida en el zip (r106,
                    // 05-2): no es dos veces el mismo
                    // archivo; se salta. Contra un
                    // archivo sí es conflicto.
                    if esCarpetaEntrada, !eraArchivo {
                        continue
                    }
                    throw FalloMod(
                        texto: "trae dos veces " + zona + "/"
                            + textoSeguroAcotado(
                                canonico, maximo: 128))
                }
                destinosVistos[claveDestino] = !esCarpetaEntrada
                if !esCarpetaEntrada {
                    destinosArchivoHuella
                        .insert(huellaDestino)
                }
                destinosAncestro.formUnion(ancestrosClave)
                // r148 (06-4): appendPathComponent por
                // componente reconstruía la ruta entera cada
                // vez (componentes × longitud por archivo).
                // canonico ya es partes unidas sin vacíos ni
                // barra inicial/final: la ruta se construye
                // una vez, misma salida.
                let salida = URL(fileURLWithPath:
                    rutaDestinoTrabajo + zona + "/" + canonico)
                if entrada.carpeta || entrada.datos != nil
                    || entrada.archivo != nil {
                    zonasEscenificadas.insert(zona)
                    if zona == "exefs-patches",
                       !entrada.carpeta {
                        hayParchesExefs = true
                    }
                }
                // Carpetas ya creadas, en conjunto
                // (r94): createDirectory por archivo
                // recorría y stat-eaba la cadena de
                // carpetas 200.000 veces.
                let carpetaSalida = salida
                    .deletingLastPathComponent()
                // r156 (06-7): carpetaSalida.path y salida.path
                // se reconstruían dos veces por entrada (hasta
                // 200.000); una vez cada una.
                let rutaCarpetaSalida = carpetaSalida.path
                if carpetasCreadas.insert(
                    rutaCarpetaSalida).inserted {
                    // r147 (06-2): las rutas completas de
                    // carpeta se retenían sin presupuesto;
                    // con muchas ramas profundas el
                    // manifiesto de carpetas repetía el
                    // prefijo por línea y el sorted().joined
                    // lo materializaba entero sin tope.
                    bytesCarpetas += rutaCarpetaSalida.utf8.count
                    guard bytesCarpetas <= 64 << 20 else {
                        throw FalloMod(
                            texto: "trae demasiadas carpetas "
                                + "para escenificarlo")
                    }
                    try fm.createDirectory(
                        at: carpetaSalida,
                        withIntermediateDirectories: true)
                }
                if entrada.carpeta {
                    // Carpeta vacía (o no) del mod: se
                    // crea y su línea de manifiesto sale
                    // de carpetasCreadas al cerrar.
                    let rutaSalida = salida.path
                    if carpetasCreadas.insert(rutaSalida).inserted {
                        bytesCarpetas += rutaSalida.utf8.count
                        guard bytesCarpetas <= 64 << 20 else {
                            throw FalloMod(
                                texto: "trae demasiadas "
                                    + "carpetas para "
                                    + "escenificarlo")
                        }
                    }
                    try fm.createDirectory(
                        at: salida,
                        withIntermediateDirectories: true)
                    continue
                }
                if let datos = entrada.datos {
                    // r243 (06-2): sin .atomic en el
                    // .nuevo- recién creado, como la
                    // extracción companion: el
                    // temporal duplicaba la entrada
                    // mayor sobre el preflight (cada
                    // byte una vez) y llenaba el disco
                    // a mitad. Nadie lee el trabajo
                    // hasta el intercambio; un corte
                    // lo retira entero en el catch.
                    try datos.write(to: salida)
                    manifiesto.append(
                        "\(zona)/\(canonico)|\(datos.count)")
                } else if let archivo = entrada.archivo {
                    try fm.copyItem(at: archivo, to: salida)
                    // r118 (06-8): a size that could not be
                    // read went into the manifest as 0 -- the
                    // staged tree then never matched its own
                    // manifest and the cache/verification
                    // judged a good staging as damaged.
                    guard let bytes = (try? salida.resourceValues(
                        forKeys: [.fileSizeKey]))?.fileSize
                    else {
                        throw FalloMod(
                            texto: "no se pudo leer lo "
                                + "escenificado de «" + zona + "/"
                                + textoSeguroAcotado(
                                    canonico, maximo: 128)
                                + "»")
                    }
                    manifiesto.append("\(zona)/\(canonico)|\(bytes)")
                }
            }
            // Las marcas se cierran antes de guardarlas: el
            // .mncf y el exefs sin parches se marcaban después
            // de escribir la firma y la caché los olvidaba.
            if disposicion.tieneExefs, !disposicion.dlcSinExefs,
               !hayParchesExefs { // r148 (06-5)
                hecho.codigoBinario = true
            }
            // Sufijo por bytes (r89): lowercased()
            // copiaba entero cada nombre (hasta
            // 200.000 de 1 KiB) para mirar sus
            // últimos 5 bytes, y sin .mncf se
            // recorrían todos al escenificar.
            // r153 (06-4): el escaneo de .mncf recorría
            // los hasta 200.000 nombres también cuando
            // codigoBinario ya estaba puesto por el exefs
            // o un .nro; solo puede cambiar el veredicto
            // si aún es falso.
            if !hecho.codigoBinario,
               entradas.contains(where: {
                   tieneSufijoASCII($0.nombre, ".mncf")
               }) { // r181 (06-2): sin el array de nombres
                hecho.codigoBinario = true
            }
            // Líneas de carpeta del manifiesto (r106,
            // 05-2), también las intermedias creadas para
            // un archivo: la caché las exige todas en
            // disco. La raíz de cada zona no lleva línea.
            // r151 (06-4): el prefijo y su cuenta se reconstruían
            // por carpeta creada (hasta 200.000).
            let prefijoDestino = destinoTrabajo.path + "/"
            // r155 (06-10): prefijoDestino.utf8.count se
            // recontaba y el relativo se copiaba entero por
            // carpeta creada (hasta 200.000), también las
            // sin «/» que se descartan. Cuenta una vez y la
            // barra se mira en los bytes antes de copiar.
            let bytesPrefijoDestino = prefijoDestino.utf8.count
            for creada in carpetasCreadas {
                guard creada.hasPrefix(prefijoDestino)
                else { continue }
                let resto = creada.utf8
                    .dropFirst(bytesPrefijoDestino)
                if resto.contains(0x2F) {
                    manifiesto.append(
                        String(decoding: resto, as: UTF8.self)
                            + "/|") // r148 (06-7)
                }
            }
            try fm.createDirectory(at: destinoTrabajo,
                                   withIntermediateDirectories: true)
            let marcas = "\(hecho.codigoBinario ? 1 : 0)|"
                + "\(hecho.trucosDeMod ? 1 : 0)|"
                + "\(hecho.dlc ? 1 : 0)"
            // r147 (06-2): presupuesto del manifiesto antes
            // de ordenar y unir (la marca de caché ya se
            // lee con tope de 40 MiB; esto acota la memoria
            // de escribirla).
            let bytesManifiesto = manifiesto.reduce(
                0, { $0 + $1.utf8.count + 1 })
            guard bytesManifiesto <= 64 << 20 else {
                throw FalloMod(
                    texto: "trae demasiadas carpetas para "
                        + "escenificarlo")
            }
            // r152 (06-6): sorted().joined() copiaba el
            // manifiesto entero (hasta 64 MiB) y la suma con
            // firma/marcas otra vez antes de escribir. Data
            // con la capacidad ya contada; mismos bytes.
            var datosFirma = Data()
            datosFirma.reserveCapacity(
                firma.utf8.count + marcas.utf8.count + 2
                    + bytesManifiesto)
            // r154 (06-10): Data(linea.utf8) y Data([0x0A])
            // asignaban por línea del manifiesto (hasta
            // 200.000); anexar por el almacenamiento
            // contiguo y un salto compartido, mismos bytes.
            datosFirma.append(contentsOf: firma.utf8)
            datosFirma.append(contentsOf: [0x0A])
            datosFirma.append(contentsOf: marcas.utf8)
            datosFirma.append(contentsOf: [0x0A])
            // r162 (06-3): sorted() copiaba el manifiesto
            // entero (hasta 200.000 líneas) antes de
            // ordenar; en el sitio (es su último uso),
            // mismo orden y mismos bytes.
            manifiesto.sort()
            for (i, linea) in manifiesto.enumerated() {
                if i > 0 {
                    datosFirma.append(contentsOf: [0x0A])
                }
                if linea.utf8.withContiguousStorageIfAvailable({
                    datosFirma.append($0)
                }) == nil {
                    datosFirma.append(Data(linea.utf8))
                }
            }
            // r243 (06-2): idem el manifiesto (hasta
            // 64 MiB, fuera del preflight de bytes
            // de entradas): su temporal atómico
            // era otro tanto de pico en el
            // .nuevo- que nadie lee hasta cerrar.
            try datosFirma.write(
                to: destinoTrabajo
                    .appendingPathComponent(".peanuts-firma"))
        } catch {
            // Lo anterior sigue en su sitio: solo se tira
            // el trabajo a medias.
            try? fm.removeItem(at: destinoTrabajo)
            throw error
        }
        // Cambio al completar, con vuelta atrás: el staging
        // anterior se aparta, el nuevo entra por renombrado
        // y solo entonces se borra el apartado.
        let apartada = raiz.appendingPathComponent(
            ".viejo-\(mod.id)-\(UUID().uuidString)",
            isDirectory: true)
        do {
            if fm.fileExists(atPath: destino.path) {
                try fm.moveItem(at: destino, to: apartada)
            }
            do {
                try fm.moveItem(at: destinoTrabajo, to: destino)
            } catch {
                if fm.fileExists(atPath: apartada.path) {
                    try? fm.moveItem(at: apartada, to: destino)
                }
                throw error
            }
        } catch {
            try? fm.removeItem(at: destinoTrabajo)
            // r219 (05-2): «se queda lo anterior» solo
            // si sigue en su sitio; si la vuelta atrás
            // también falló, lo anterior quedó en el
            // apartado .viejo- y la limpieza de la
            // próxima sincronización lo devuelve (sin
            // destino, marcarNoAplicado no crea la
            // carpeta de la marca que lo bloquearía).
            let anteriorApartado =
                fm.fileExists(atPath: apartada.path)
                && !fm.fileExists(atPath: destino.path)
            throw FalloMod(texto: "no se pudo activar lo "
                + "escenificado"
                + (anteriorApartado
                   ? "; lo anterior quedó apartado y se "
                       + "recupera en la próxima "
                       + "sincronización"
                   : fm.fileExists(atPath: destino.path)
                       ? "; se queda lo anterior" : ""))
        }
        try? fm.removeItem(at: apartada)
        for (clave, carpeta) in [("romfs", "romfs"), ("sd", "sdcard"),
                                 ("exefs", "exefs-patches")] {
            let dir = destino.appendingPathComponent(
                carpeta, isDirectory: true)
            // Zona con solo carpetas vacías también se
            // emite (r106, 05-2), como en el acierto de
            // caché: tieneArchivos la dejaba fuera y el
            // romfs vacío no llegaba al motor.
            guard zonasEscenificadas.contains(carpeta)
            else { continue } // r148 (06-5)
            if clave == "romfs" { hecho.romfs = dir }
            if clave == "sd" { hecho.sd = dir }
            if clave == "exefs" { hecho.exefs = dir }
        }
        return hecho
    }

    /// ¿Termina en este sufijo ASCII, sin distinguir
    /// caja ASCII? Por bytes finales: lowercased()
    /// copiaba la cadena entera —un nombre guardado
    /// de megas de la lista vieja, en cada migración
    /// y registro— para mirar el sufijo (r89). Lo
    /// que lowercased() casa aquí es solo la caja
    /// ASCII de las letras del sufijo.
    /// ¿Extensión «zip» sin distinguir caja? r159
    /// (06-7): pathExtension.lowercased() bajaba la
    /// extensión entera en cada sitio que juzga un
    /// archivo/carpeta; solo una de 3 bytes puede ser
    /// «zip» al bajarla, como el «txt» de r158.
    static func esExtensionZip(_ url: URL) -> Bool {
        let ext = url.pathExtension
        // r171 (06-3): count contaba la extensión entera.
        return ext.utf8.prefix(4).count == 3
            && tieneSufijoASCII(ext, "zip")
    }

    static func tieneSufijoASCII(_ texto: String,
                                 _ sufijo: String) -> Bool {
        // r171 (06-3): bytes.count recorría el texto entero
        // (un nombre guardado de megas) para mirar su cola;
        // desde el final, solo los bytes del sufijo.
        var cola = texto.utf8.reversed().makeIterator()
        for buscado in sufijo.utf8.reversed() {
            guard let byte = cola.next() else { return false }
            let b = byte >= 65 && byte <= 90 ? byte + 32 : byte
            guard b == buscado else { return false }
        }
        return true
    }

    /// ¿Trae «..» como componente (separado por «/» o
    /// «\»)? Por bytes (r148, 06-6): replacingOccurrences
    /// copiaba cada nombre y split asignaba un substring
    /// por componente, hasta 200.000 nombres por zip.
    /// Mismo veredicto: componentes vacíos no cuentan.
    static func tieneComponentePuntoPunto(
        _ nombre: String) -> Bool {
        var puntos = 0
        var otro = false
        for byte in nombre.utf8 {
            if byte == 0x2F || byte == 0x5C {
                if puntos == 2 && !otro { return true }
                puntos = 0
                otro = false
            } else if byte == 0x2E {
                puntos += 1
            } else {
                otro = true
            }
        }
        return puntos == 2 && !otro
    }

    /// Nombre elegido sin el «.zip»: una carpeta o zip
    /// llamado como un DLC del juego lleva su romfs
    /// (pickAddOn del original, en ModKits.disposicion).
    static func nombreElegido(_ nombreArchivo: String) -> String {
        tieneSufijoASCII(nombreArchivo, ".zip")
            ? String(nombreArchivo.dropLast(4)) : nombreArchivo
    }

    // r172 (06-5): el array de sufijos se construía por
    // entrada (hasta 200.000) en esParche y en la puerta;
    // una vez, mismo veredicto.
    private static let sufijosParche = [
        ".ips", ".ips32", ".pchtxt"]
    private static let sufijosIps = [".ips", ".ips32"]

    private static func esParche(
        _ nombre: some StringProtocol) -> Bool {
        // Sufijo por la cola (r94), no plegar el
        // nombre entero por entrada.
        ModKits.algunSufijoPlegadoAPFS(
            nombre, sufijosParche)
    }


    /// Dónde van los parches de conjunto de esta
    /// disposición: el prefijo que ella declara
    /// (atmosphere/exefs_patches/, exefs_patches/ de la
    /// carpeta propia) o, en Ryujinx/Yuzu, el
    /// exefs_patches/ de su raíz. Un parche en otro
    /// sitio del paquete (exefs_patches/ a secas junto
    /// a atmosphere/, atmosphere/ junto a un envoltorio)
    /// el original no lo lee como parche: escenificarlo
    /// como tal aplicaba lo que allí es un archivo SD
    /// o nada, y la puerta de build rechazaba por un
    /// parche que el original ni mira. Solo-DLC de
    /// contents/Ryujinx/envoltorio: solo el prefijo
    /// declarado (atmosphere/), su raíz no aporta.
    static func prefijoParchesDe(
        _ disposicion: ModKits.Disposicion) -> String? {
        if let prefijo = disposicion.prefijoParches {
            return prefijo
        }
        if disposicion.dlcSinExefs || disposicion.raiz.isEmpty {
            return nil
        }
        return disposicion.raiz + "exefs_patches/"
    }

    /// La puerta de contenido de ModImporter, al
    /// registrar y al escenificar (un mod ya registrado
    /// o cambiado tras registrarlo no se salta la
    /// puerta): main.npdm de otro juego si ninguna
    /// carpeta con el title ID nombra el juego, código
    /// de 32 bits, y parches nombrados por build
    /// (.ips/.ips32 por el nombre, .pchtxt por su
    /// «@nsobid-») si ninguno es de un módulo de este
    /// juego. Con kit de mods no se juzgan los 32 bits
    /// ni el build (su receta lo convierte), pero el
    /// npdm de otro juego sí, como el original, que lo
    /// mira antes de buscar el port. Sin builds del
    /// pack no hay con qué comparar el build y no se
    /// lee ningún .pchtxt. `leer` trae por lotes todas
    /// las variantes del contenido (≤1 MiB cada una) de
    /// los nombres canónicos pedidos —en un zip pueden
    /// convivir dos entradas que canonicalizan al mismo
    /// nombre y hay que juzgar las dos— y declara si el
    /// tope de lectura cortó variantes legibles
    /// (`incompleto`): lo cortado no se da por juzgado.
    /// Lo que no trae no dice nada.
    /// Devuelve el motivo, o nil si pasa.
    static func rechazoContenidoMod(
        nombres: [String],
        canonicos: [String]? = nil,
        disposicion: ModKits.Disposicion,
        juegoID: String, conKit: Bool,
        buildsModulos: [String], buildPrincipal: String?,
        leer: ([String])
            -> (contenidos: [String: [Data]],
                incompleto: Bool)) -> String? {
        let canonicos = canonicos
            ?? ModKits.canonicosMod(nombres)
        // main.npdm en el exefs del mod, con la caja que
        // traiga el nombre: las carpetas estructurales ya
        // se canonicalizan (EXEFS/ es exefs/ en APFS y en
        // un zip de Windows), pero «MAIN.NPDM» quedaba
        // fuera de la puerta y un mod de otro juego o de
        // 32 bits con esa caja entraba y aplicaba su
        // romfs. Se juzgan todas las variantes que haya:
        // en un zip pueden convivir dos y al extraer en
        // APFS ganaría una cualquiera.
        if !disposicion.dlcSinExefs {
            let npdm = disposicion.raiz + "exefs/main.npdm"
            // Invariante plegado una vez y prefiltro
            // por bytes (r90): se plegaba el npdm por
            // cada nombre canónico (hasta 200.000) y
            // cada nombre entero aunque no pudiera
            // plegar a esa ruta —el plegado no borra
            // escalares, así que más de 4 bytes por
            // byte plegado nunca casa—.
            let npdmPlegado = ModKits.plegadoAPFS(npdm)
            // r154 (06-7): el límite se recalculaba por
            // nombre (hasta 200.000) y todo nombre corto
            // se plegaba entero aunque su cola no pudiera
            // ser «exefs/main.npdm». Límite una vez y
            // prefiltro por la cola plegada; la igualdad
            // entera sigue mandando.
            let limiteNpdm = 4 * npdmPlegado.utf8.count
            // Sin duplicados exactos de nombre: las
            // variantes de contenido de cada nombre ya
            // las trae todas `leer`.
            // r179 (06-1): filter copiaba los hasta 200.000
            // canonicos y sinDuplicados otra vez; una pasada
            // con deduplicacion, mismo orden y variantes.
            var variantes: [String] = []
            var variantesVistas: Set<String> = []
            variantes.reserveCapacity(min(canonicos.count, 1024))
            variantesVistas.reserveCapacity(min(canonicos.count, 1024))
            for nombre in canonicos
            where nombre.utf8.prefix(limiteNpdm + 1).count <= limiteNpdm
                && ModKits.sufijoPlegadoAPFS(
                    nombre, "exefs/main.npdm")
                && ModKits.plegadoAPFS(nombre) == npdmPlegado {
                if variantesVistas.insert(nombre).inserted {
                    variantes.append(nombre)
                }
            }
            if !variantes.isEmpty {
                // r166 (06-3): juegoID guardado se contaba entero
                // y se subía a mayúsculas por variante/datos;
                // título una vez con prefix, mismo veredicto.
                let tituloNpdm: String? =
                    juegoID.utf8.prefix(17).count == 16
                    ? mayusculasASCII(juegoID) : nil
                let lectura = leer(variantes)
                for variante in variantes {
                    for datos in lectura.contenidos[variante]
                        ?? [] {
                        // ASCII, como el equalsIgnoreCase de
                        // ModImporter: con uppercased() el
                        // npdm de «…FF» pasaba la puerta de
                        // un juegoID con ligadura (r54).
                        // Longitud real (r91): otro es
                        // hex16 y un juegoID guardado de
                        // megas se copiaba dos veces y
                        // salía entero en el aviso.
                        if !disposicion.porTitleID,
                           let otro = ModKits.titleIDDeNpdm(datos),
                           otro != tituloNpdm { // r166 (06-3)
                            return "es para otro juego: su "
                                + "exefs/main.npdm es del title ID "
                                + "\(otro), no de este "
                                + "(\(textoAcotado(juegoID, maximo: 64)))"
                        }
                        if !conKit, ModKits.npdmEs32(datos) {
                            return "su código es para una versión de "
                                + "32 bits del juego (lo dice su "
                                + "exefs/main.npdm) y aquí solo corren "
                                + "las de 64 bits"
                        }
                    }
                }
                if lectura.incompleto {
                    return "trae demasiadas variantes de "
                        + "exefs/main.npdm para juzgarlas "
                        + "todas; deja una sola"
                }
            }
        }
        guard !conKit, !buildsModulos.isEmpty else { return nil }
        let prefijoParches = prefijoParchesDe(disposicion)
        let prefijoExefs = disposicion.dlcSinExefs
            ? nil : disposicion.raiz + "exefs/"
        // Candidatos donde el original los mira: hijos
        // directos de exefs/ y de cada conjunto de
        // exefs_patches/ (<conjunto>/<archivo>, ni
        // suelto en exefs_patches/ ni más hondo), más
        // el parche suelto directo bajo la raíz del mod,
        // que esta app sí escenifica. Un .ips de datos
        // en el romfs o en
        // una carpeta de copias no juzga el mod.
        var stems: [String?] = []
        var pchtxts: [String] = []
        // r171 (06-4): reserva de 200.000 por lista y conjunto
        // SD entero (100.000 hashes) también sin un solo
        // parche candidato; reserva acotada y conjunto
        // perezoso al primer juicio que lo necesita.
        stems.reserveCapacity(min(canonicos.count, 1024))
        pchtxts.reserveCapacity(min(canonicos.count, 1024))
        // En conjunto, como al escenificar: buscar cada
        // parche en la lista SD entera era cuadrático con
        // 100.000 archivos SD y 100.000 parches en la raíz
        // (10^10 comparaciones al registrar, r65).
        var archivosSD: Set<String>?
        func esSD(_ nombre: String) -> Bool {
            if archivosSD == nil {
                archivosSD = Set(disposicion.archivosSD)
            }
            return archivosSD!.contains(nombre)
        }
        // r154 (06-8): los conteos de grafemas de los
        // prefijos se recalculaban por parche y los tres
        // juicios de sitio se evaluaban siempre; el de
        // conjunto partía el resto con split y el stem
        // partía la ruta entera para quedarse el último
        // componente (hasta 200.000 parches). Conteos una
        // vez, juicios en cortocircuito, componentes por
        // bytes y último componente por la última barra
        // (el sufijo ya casa, no hay barra final).
        let cuentaExefs = prefijoExefs?.count ?? 0
        let cuentaParches = prefijoParches?.count ?? 0
        let cuentaRaiz = disposicion.raiz.count
        for nombre in canonicos {
            // Sufijo por la cola (r94): se plegaba
            // cada nombre entero de la puerta.
            let esPchtxt = ModKits.sufijoPlegadoAPFS(
                nombre, ".pchtxt")
            guard esPchtxt
                    || ModKits.algunSufijoPlegadoAPFS(
                        nombre, sufijosIps)
            else { continue }
            let enExefs = prefijoExefs.map {
                nombre.hasPrefix($0)
                    && !nombre.dropFirst(cuentaExefs)
                        .contains("/")
            } ?? false
            let enConjunto = !enExefs
                && (prefijoParches.map { prefijo in
                    guard nombre.hasPrefix(prefijo)
                    else { return false }
                    var componentes = 0
                    var enComponente = false
                    for byte in nombre.dropFirst(
                        cuentaParches).utf8 {
                        if byte == 0x2F {
                            enComponente = false
                        } else if !enComponente {
                            enComponente = true
                            componentes += 1
                            if componentes > 2 {
                                return false
                            }
                        }
                    }
                    return componentes == 2
                } ?? false)
            // Directo bajo la raíz del mod, no solo con
            // raíz vacía: al escenificar, un parche suelto
            // bajo «MiMod/» (Yuzu), «mods/contents/<id>/
            // <mod>/» o «atmosphere/contents/<id>/» entra
            // en exefs-patches igual, pero la puerta no lo
            // juzgaba y un mod de otra versión aplicaba su
            // romfs sin rechazo. El que la disposición
            // registra como SD va a la tarjeta, no es
            // parche, y no juzga.
            let enRaiz = !enExefs && !enConjunto
                && nombre.hasPrefix(disposicion.raiz)
                && !nombre.dropFirst(cuentaRaiz)
                    .contains("/")
                && !esSD(nombre) // r171 (06-4)
            guard enExefs || enConjunto || enRaiz else { continue }
            if esPchtxt {
                stems.append(nil)
                pchtxts.append(nombre)
            } else {
                // Stem sin NSString (r94): último
                // componente sin su extensión, que
                // es lo que deletingPathExtension
                // más split sacaban copiando la
                // ruta. El sufijo ya casa (.ips/
                // .ips32, ſ incluida), así que el
                // último punto tras la última barra
                // es el de la extensión.
                let componente = nombre.lastIndex(of: "/")
                    .map { nombre[nombre.index(after: $0)...] }
                    ?? nombre[...]
                let stem = componente.lastIndex(of: ".")
                    .map { String(componente[..<$0]) }
                    ?? String(componente)
                stems.append(stem)
            }
        }
        func esHex8(_ texto: String) -> Bool {
            // r153 (06-10): utf8.count y allSatisfy eran
            // dos pasadas por stem (hasta 200.000); una,
            // contando y saliendo al primer no-hex.
            var cuenta = 0
            for byte in texto.utf8 {
                guard (byte >= 48 && byte <= 57)
                    || (byte >= 65 && byte <= 70)
                    || (byte >= 97 && byte <= 102)
                else { return false }
                cuenta += 1
            }
            return cuenta >= 8
        }
        // r181 (06-6): cadena construida directa, sin
        // array de bytes intermedio por build/stem.
        func buildRelleno(_ id: String, _ largo: Int)
            -> String {
            // Solo hex ASCII llega aquí (builds del
            // pack y stems esHex8): mayúsculas por
            // bytes y relleno sin contar grafemas
            // por cero (r94).
            var salida = ""
            salida.reserveCapacity(largo)
            var cuenta = 0
            for byte in id.utf8.prefix(largo) {
                salida.unicodeScalars.append(UnicodeScalar(
                    byte >= 97 && byte <= 122
                        ? byte - 32 : byte))
                cuenta += 1
            }
            while cuenta < largo {
                salida.append("0")
                cuenta += 1
            }
            return salida
        }
        func build32(_ id: String) -> String {
            buildRelleno(id, 32)
        }
        // Conjuntos precalculados: encaja recorría todos
        // los builds por cada stem (200.000 parches por
        // las ~14.000 filas que caben en pack.tsv era
        // cuadrático al registrar, r65). 16 dígitos son
        // los primeros 8 bytes del build, como el
        // original; otra longitud se rellena con ceros
        // hasta 32 y tiene que casar entera.
        // r151 (06-8): los dos conjuntos se construían enteros
        // (build32 y prefijo por build, ~14.000 filas) aunque
        // ningún stem llegara a juzgarse contra esa longitud.
        // Perezosos, una vez cada uno; mismos veredictos.
        var prefijos16Cache: Set<String>?
        var enteros32Cache: Set<String>?
        func encaja(_ stem: String) -> Bool {
            // Más de 32 hex no es el build de ningún
            // módulo (r107, 05-7): build32 truncaba
            // a 32 y un stem «<build><hex extra>»
            // encajaba por truncado, contra el
            // «tiene que casar entera» de arriba.
            // Los stems que llegan son hex ASCII
            // (esHex8 + mayusculasASCII): su cuenta de
            // grafemas es su cuenta de bytes, ya contada.
            let bytesStem = stem.utf8.count
            guard bytesStem <= 32 else { return false }
            if bytesStem == 16 {
                if prefijos16Cache == nil {
                    // r179 (06-10): builds32() materializaba
                    // el array (~14.000) y map otro para el
                    // conjunto de prefijos; directo, mismo set.
                    // r181 (06-6): prefijo de 16 directo, sin
                    // construir el build32 entero por build.
                    prefijos16Cache = Set(buildsModulos.lazy.map {
                        buildRelleno($0, 16)
                    })
                }
                return prefijos16Cache!.contains(stem)
            }
            if enteros32Cache == nil {
                // r181 (06-6): sin materializar el array
                // de ~14.000 builds32 antes del conjunto.
                enteros32Cache = Set(
                    buildsModulos.lazy.map(build32))
            }
            return enteros32Cache!.contains(build32(stem))
        }
        // r152 (06-7): compactMap+filter+map eran tres
        // pasadas y dos arrays intermedios sobre hasta
        // 200.000 stems. Una pasada, mismo orden.
        var nombrados: [String] = []
        // r172 (06-10): reserva de hasta 200.000 stems
        // aunque casi ninguno sea hex; acotada, mismo
        // resultado.
        nombrados.reserveCapacity(min(stems.count, 1024))
        for stem in stems {
            if let stem, esHex8(stem) {
                // r171 (06-5): un stem hex de megas se copiaba
                // entero en mayúsculas para que encaja lo
                // rechazara por >32 y el aviso usara 16; con
                // 33 basta para ambos juicios.
                nombrados.append(
                    mayusculasASCII(String(stem.prefix(33))))
            }
        }
        if nombrados.contains(where: encaja) { return nil }
        if !pchtxts.isEmpty {
            // El .pchtxt nombra su build dentro: sin
            // leerlo, un mod de otra versión solo con
            // .pchtxt entraba y se escenificaba igual.
            // Sin duplicados y en un solo lote de
            // hasta 4.096: cada leer de registrar
            // reconstruye el mapa de canónicos de
            // todos los nombres y reescanea el
            // directorio central entero del zip, así
            // que en lotes de 64 un zip artesanal de
            // ~64 MiB de central (65.535 entradas con
            // extra de relleno) y 4.096 .pchtxt
            // diminutos sin encaje leía ~4 GiB de
            // central y canonicalizaba 4,2 millones
            // de nombres en el hilo principal al
            // registrar (r70). La memoria no crece:
            // los tres leer acotan lo devuelto a
            // 64 MiB y declaran incompleto lo
            // cortado, que se rechaza con motivo
            // como el resto de topes de la puerta.
            let unicos = sinDuplicados(pchtxts)
            var desde = 0
            var bytesLeidos = 0
            while desde < unicos.count {
                // Tope total: 200.000 .pchtxt de 1 MiB
                // inflaban hasta 200 GiB al registrar
                // (r65). Como con las variantes de
                // main.npdm, lo que no se puede juzgar
                // entero se rechaza con motivo, no pasa
                // en silencio; un encaje dentro del
                // tope sí pasa.
                if desde >= 4096 || bytesLeidos >= 64 << 20 {
                    return "trae demasiados parches .pchtxt "
                        + "para juzgarlos todos; deja los de "
                        + "esta versión"
                }
                let lote = Array(
                    unicos[desde..<min(desde + 4096,
                                        unicos.count)])
                let lectura = leer(lote)
                var nuevos: [String] = []
                nuevos.reserveCapacity(min(lote.count, 1024)) // r180 (06-4): solo stems hex
                for nombre in lote {
                    for datos in lectura.contenidos[nombre]
                        ?? [] {
                        bytesLeidos += datos.count
                        let stem = ModKits.buildDePchtxt(datos)
                        guard esHex8(stem) else { continue }
                        // r171 (06-5): como los stems de arriba.
                        nuevos.append(
                            mayusculasASCII(String(stem.prefix(33))))
                    }
                }
                // r180 (06-3): la reserva exacta por lote
                // reasignaba y copiaba todos los nombrados
                // en cada lote; crecimiento geometrico.
                // r203 (06-6): nombrados.count y su
                // capacidad se releian en el juicio
                // y la reserva por lote; una vez.
                let cuentaNombrados = nombrados.count
                let capacidadNombrados = nombrados.capacity
                let necesariosNombrados =
                    cuentaNombrados + nuevos.count
                if capacidadNombrados < necesariosNombrados {
                    nombrados.reserveCapacity(max(
                        necesariosNombrados,
                        capacidadNombrados * 2))
                }
                nombrados.append(contentsOf: nuevos)
                // Solo los del lote: rejudgar todos los
                // nombrados tras cada lote era cuadrático
                // en el número de lotes.
                if nuevos.contains(where: encaja) {
                    return nil
                }
                if lectura.incompleto {
                    return "trae demasiadas variantes de "
                        + "parches .pchtxt para juzgarlas "
                        + "todas; deja una de cada"
                }
                desde += lote.count
            }
        }
        guard let primero = nombrados.first else { return nil }
        let build = buildPrincipal
            ?? String(buildsModulos[0].prefix(16))
        return "es para otro juego u otra versión: sus "
            + "parches son del build "
            + "\(String(primero.prefix(16))) y este juego "
            + "es el \(build); usa el mod de esta versión"
    }

    private static func tieneArchivos(_ dir: URL) -> Bool {
        // Incompleta o pasada del tope no es zona vacía:
        // la zona se emite igual y el manifiesto de la
        // caché ya marca especial si no cuadra.
        var lecturaIncompleta = false
        let enumerador = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, _ in
                lecturaIncompleta = true
                return false
            })
        if enumerador == nil { lecturaIncompleta = true } // r122 (06-5)
        var examinados = 0
        while let hijo = enumerador?.nextObject() as? URL {
            examinados += 1
            if examinados > 100_000 { return true }
            if (try? hijo.resourceValues(
                forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return true
            }
        }
        return lecturaIncompleta
    }

    /// Emite o retira nuestra línea de una clave en el entorno
    /// extra (se reconoce por root/mods-stage/<title ID>/); una
    /// manual para la misma clave manda y se anota en `manuales`.
    @discardableResult
    private static func emitir(clave: String, dirs: [String],
                               tienda: Tienda, juegoID: String,
                               manuales: inout [String],
                               lineas: inout [Substring],
                               cambio: inout Bool,
                               idsCache: inout Set<String>?) -> Bool {
        // r192 (06-3): lineas/cambio/cache vienen de la
        // pasada unica de sincronizarMods; el llamador
        // parte y reescribe el entorno una vez.
        var manual = false
        // Nuestra línea también con el id de antes de la
        // migración (SINID-… que pasó a title ID, o el
        // mismo id con otra caja): solo se reconocía el
        // juegoID de hoy, así que la línea vieja contaba
        // como manual, mandaba para siempre con el staging
        // del id retirado y la nueva nunca se emitía: los
        // mods de ese juego no se aplicaban más aunque la
        // pantalla dijera escenificados. Es nuestra si
        // TODAS sus carpetas son de mods-stage y cada una
        // es de este juego, de un SINID- o de un mod de la
        // lista de este juego; una mezclada con carpetas
        // ajenas es manual y no se toca.
        // Perezoso, como en la huella (r89/r90): se
        // plegaba el id de todos los mods del juego
        // —uno guardado de megas se copiaba entero y
        // quedaba retenido en el conjunto— en cada
        // emitir (tres claves por sincronización),
        // aunque el entorno extra no trajera línea
        // que juzgar. Y el juego plegado, una vez:
        // se plegaba por cada carpeta de la línea.
        func idsMods() -> Set<String> {
            if let idsCache { return idsCache } // r192 (06-3)
            // r178 (06-7): filter copiaba los ModJuego de
            // este juego (hasta 10.000) y map otro array por
            // emitir; una pasada, mismo conjunto.
            var ids: Set<String> = []
            ids.reserveCapacity(
                min(tienda.superficie.mods.count, 1024))
            for mod in tienda.superficie.mods
            where mod.juegoID == juegoID {
                // Resumida (r91): el id de megas se
                // plegaba entero y quedaba retenido.
                ids.insert(ModKits.claveAPFSResumida(mod.id))
            }
            idsCache = ids // r192 (06-3)
            return ids
        }
        // Acotado (r91): un juegoID guardado de
        // megas se plegaba entero en cada emitir;
        // su carpeta de staging no pasa de 255
        // bytes y un segmento manual de más de
        // 1.024 no nombra staging que exista: es
        // manual y no se retira.
        let juegoPlegado: String? =
            juegoID.utf8.prefix(1025).count <= 1024 // r165 (06-2)
            ? ModKits.plegadoAPFS(juegoID) : nil
        // La zona que esta clave emite: una línea manual a
        // mods-stage/<juego>/<mod>/otra-zona o a una
        // subcarpeta de romfs contaba como nuestra, se
        // retiraba al sincronizar y el overlay manual se
        // perdía diciendo «aplicado» lo escenificado.
        let zonaEsperada = clave == "DM_ROMFS_OVERLAY" ? "romfs"
            : clave == "DM_SDCARD_OVERLAY" ? "sdcard"
            : "exefs-patches"
        // r186 (06-8): zonaEsperada.utf8.count se
        // contaba dos veces por carpeta en cada
        // uno de los dos juicios; una vez.
        let bytesZonaEsperada = zonaEsperada.utf8.count
        // r202 (06-5): 4 * bytesZonaEsperada se
        // recalculaba en el prefijo y el tope de los
        // dos juicios de zona; una vez, mismo tope.
        let limiteZonaEsperada = 4 * bytesZonaEsperada
        func esNuestra(_ valor: String) -> Bool {
            // Trozos sin copiar (r95): una línea
            // manual de 1 MiB se copiaba entera
            // por carpeta, y otra vez por
            // segmento, para juzgarla.
            // Sin omitir vacíos (r109, 05-9): un
            // overlay manual con «:» final o «::»
            // contaba como nuestro y la línea se
            // retiraba como si la hubiéramos emitido.
            // r174 (06-5): los split materializaban el
            // array de carpetas (y el de segmentos del
            // resto) de una línea manual de megas antes
            // de juzgar la primera; corte a corte, con
            // los mismos vacíos y el mismo veredicto.
            func dirEsNuestra(_ dir: Substring) -> Bool {
                if dir.isEmpty { return false }
                // La marca en frontera de componente
                // (r110, 05-4): «copiaroot/mods-stage/…»
                // contaba como nuestra porque la marca
                // caía dentro del componente «copiaroot»,
                // y la línea manual se retiraba. Lo de
                // delante puede ser cualquier contenedor
                // (migración), pero «root» es componente.
                var marca: Range<Substring.Index>?
                var desde = dir.startIndex
                while let hallada = dir.range(
                    of: "root/mods-stage/",
                    range: desde..<dir.endIndex) {
                    if hallada.lowerBound == dir.startIndex
                        || dir[dir.index(
                            before: hallada.lowerBound)]
                            == "/" {
                        marca = hallada
                        break
                    }
                    desde = dir.index(
                        after: hallada.lowerBound)
                }
                guard let marca else { return false }
                // Sin omitir vacíos: barra final o doble
                // en el resto no es la forma emitida.
                // Tres segmentos corte a corte (r174).
                let restoTexto = dir[marca.upperBound...]
                guard let corte1 = restoTexto
                        .firstIndex(of: "/")
                else { return false }
                let seg0 = restoTexto[..<corte1]
                let tras1 = restoTexto[
                    restoTexto.index(after: corte1)...]
                guard let corte2 = tras1.firstIndex(of: "/")
                else { return false }
                let seg1 = tras1[..<corte2]
                let seg2 = tras1[tras1.index(after: corte2)...]
                let resto = (seg0, seg1, seg2)
                // Prefiltros por bytes (r91): se
                // plegaban los tres segmentos enteros
                // —uno manual puede ser de megas en
                // una línea del entorno— por carpeta;
                // la zona son ≤13 bytes y el plegado
                // no borra escalares.
                guard !resto.2.contains("/"),
                      !resto.0.isEmpty, !resto.1.isEmpty,
                      !resto.2.isEmpty,
                      // r164 (06-1): utf8.count recorría
                      // los segmentos enteros (de megas en
                      // una línea manual) para el tope.
                      resto.0.utf8.prefix(1025).count <= 1024,
                      resto.1.utf8.prefix(1025).count <= 1024,
                      resto.2.utf8.prefix(
                          limiteZonaEsperada + 1).count
                          <= limiteZonaEsperada, // r202 (06-5)
                      ModKits.plegadoAPFS(String(resto.2))
                          == zonaEsperada
                else { return false }
                // El id de mod solo ata la línea si lo de
                // delante no es el title ID de otro juego:
                // una línea al staging de aquel cuyo mod
                // comparte id con uno de este (id repetido
                // entre juegos) contaba como nuestra, se
                // retiraba y la limpieza de abajo borraba
                // la carpeta escenificada del otro juego.
                // Un SINID- sigue siendo nuestro siempre,
                // también si su mod ya no está en la lista.
                let otroTitulo = resto.0.utf8.prefix(17).count == 16 // r164 (06-1)
                    && resto.0.utf8.allSatisfy {
                        ($0 >= 48 && $0 <= 57)
                            || ($0 >= 65 && $0 <= 70)
                            || ($0 >= 97 && $0 <= 102)
                    }
                let resto0Plegado =
                    ModKits.plegadoAPFS(String(resto.0))
                return resto0Plegado == juegoPlegado
                    || resto0Plegado.hasPrefix("sinid-")
                    || (!otroTitulo
                        && idsMods().contains(
                            // r245 (06-5): misma clave
                            // resumida que construyó el
                            // conjunto, con su prefijo.
                            ModKits.claveAPFSResumida(
                                String(resto.1))))
            }
            var restoDirs = valor[...]
            while true {
                let corte = restoDirs.firstIndex(of: ":")
                let dir = corte.map { restoDirs[..<$0] }
                    ?? restoDirs[...]
                guard dirEsNuestra(dir) else {
                    return false
                }
                guard let corte else { return true }
                restoDirs = restoDirs[
                    restoDirs.index(after: corte)...]
            }
        }
        let lineasAntes = lineas.count
        // r267 (06-1): la linea propia exacta ya en su
        // sitio se repone en el, no al final, como la
        // de companion (r267 05-1): las tres claves de
        // mods, la de trucos y la de companion se
        // perseguian al final del entorno en cada
        // sincronizacion, reescribiendolo sin cambio.
        let lineaDeseada = dirs.isEmpty ? nil
            : "\(clave)=\(dirs.joined(separator: ":"))"
        var indiceLinea = 0
        var propias = 0
        var indiceExacta: Int?
        // r189 (06-4): clave juzgada una vez para todo el
        // bucle de lineas, no por linea en valorEnv.
        let claveValida = !clave.isEmpty
            && clave.unicodeScalars.allSatisfy({
                $0.value > 0x20 && $0 != "="
            })
        // r180 (06-2): filter copiaba el array de líneas
        // del entorno extra; en el sitio, mismo orden y
        // mismos efectos de la limpieza.
        func conservar(_ linea: Substring) -> Bool {
            defer { indiceLinea += 1 }
            // Sin quitar el BOM: una línea «\u{FEFF}DM_…»
            // no pasa lineasManuales al arrancar, manual
            // o nuestra; reconocerla aquí dejaba de
            // emitir la nuestra y corría lo de antes, o
            // retiraba una que nunca mandó (r45).
            let limpia = ModKits.recortarJavaTrozo(linea)
            guard claveValida,
                  let valor = valorEnvValidada(limpia,
                                               clave: clave)
            else { return true }
            if esNuestra(valor) {
                propias += 1 // r267 (06-1)
                if let lineaDeseada,
                   linea == Substring(lineaDeseada) {
                    indiceExacta = indiceLinea
                }
                // El staging del id retirado se va con su
                // línea: quedaba huérfano en disco (y si la
                // línea volvía a mano, servía mods viejos).
                // Solo la carpeta de cada mod de este juego
                // bajo ese id, reconstruida desde la base,
                // nunca la ruta absoluta de la línea.
                if let base = RutasJuego.base {
                    // r175 (06-7): gemelo de esNuestra (r174):
                    // split materializaba todas las carpetas de
                    // una linea de megas y el split del resto por
                    // carpeta antes de juzgar la primera; corte
                    // a corte, mismos vacios y mismo veredicto.
                    func limpiaDir(_ dir: Substring) {
                        // Marca en frontera (r110, 05-4),
                        // como esNuestra: sin esto la
                        // limpieza borraba staging por una
                        // línea manual «copiaroot/…».
                        var marca: Range<Substring.Index>?
                        var desde = dir.startIndex
                        while let hallada = dir.range(
                            of: "root/mods-stage/",
                            range: desde..<dir.endIndex) {
                            if hallada.lowerBound
                                == dir.startIndex
                                || dir[dir.index(
                                    before:
                                        hallada.lowerBound)]
                                    == "/" {
                                marca = hallada
                                break
                            }
                            desde = dir.index(
                                after: hallada.lowerBound)
                        }
                        guard let marca else { return }
                        let restoTexto = dir[marca.upperBound...]
                        guard let corte1 = restoTexto
                                .firstIndex(of: "/")
                        else { return }
                        let seg0 = restoTexto[..<corte1]
                        let tras1 = restoTexto[
                            restoTexto.index(after: corte1)...]
                        guard let corte2 = tras1
                                .firstIndex(of: "/")
                        else { return }
                        let resto = (seg0,
                                     tras1[..<corte2],
                                     tras1[tras1.index(
                                         after: corte2)...])
                        // Nunca el title ID de otro juego:
                        // su staging no se borra desde aquí
                        // aunque un mod comparta id.
                        // Componente antes de plegar
                        // (r91): componenteSeguro ya
                        // exige ≤255 bytes, pero se
                        // miraba tras plegar segmentos
                        // manuales de megas enteros.
                        // r165 (06-1): gemelo del de r164
                        // (06-1) en la limpieza del id
                        // retirado: los tres segmentos se
                        // contaban enteros (uno manual de
                        // megas) para juzgar el tope.
                        guard !resto.2.contains("/"),
                              resto.0.utf8.prefix(256).count
                                  <= 255,
                              resto.1.utf8.prefix(256).count
                                  <= 255,
                              resto.2.utf8.prefix(
                                  limiteZonaEsperada
                                      + 1).count
                                  <= limiteZonaEsperada // r202 (06-5)
                        else { return }
                        let resto0Plegado =
                            ModKits.plegadoAPFS(
                                String(resto.0))
                        guard ModKits.plegadoAPFS(
                                  String(resto.2))
                                  == zonaEsperada,
                              resto0Plegado != juegoPlegado,
                              resto0Plegado.hasPrefix("sinid-")
                                  || !(resto.0.utf8.prefix(17)
                                           .count == 16 // r165 (06-1)
                                      && resto.0.utf8
                                          .allSatisfy {
                                              ($0 >= 48
                                                  && $0 <= 57)
                                                  || ($0 >= 65
                                                      && $0 <= 70)
                                                  || ($0 >= 97
                                                      && $0 <= 102)
                                          }),
                              idsMods().contains(
                                  ModKits.claveAPFSResumida(
                                      String(resto.1))),
                              PartidasJuegoView
                                  .componenteSeguro(
                                      String(resto.0)),
                              PartidasJuegoView
                                  .componenteSeguro(
                                      String(resto.1))
                        else { return }
                        let vieja = base.appendingPathComponent(
                            "root/mods-stage/\(resto.0)/\(resto.1)",
                            isDirectory: true)
                        // Ancestros también: sincronizarMods
                        // mira root/, mods-stage/ y la raíz
                        // del juego de hoy, no la carpeta
                        // del id retirado; si esa era un
                        // enlace a otra carpeta, borrar
                        // «vieja» a través de él borraba el
                        // directorio apuntado con el nombre
                        // del mod. Solo se borra el staging
                        // de verdad, sin seguir enlaces.
                        if !PartidasJuegoView.esEnlace(vieja),
                           !PartidasJuegoView.esEnlace(
                               base.appendingPathComponent(
                                   "root/mods-stage/\(resto.0)",
                                   isDirectory: true)),
                           !PartidasJuegoView.esEnlace(
                               base.appendingPathComponent(
                                   "root/mods-stage",
                                   isDirectory: true)),
                           !PartidasJuegoView.esEnlace(
                               base.appendingPathComponent(
                                   "root", isDirectory: true)) {
                            try? FileManager.default
                                .removeItem(at: vieja)
                        }
                    }
                    var restoDirs = valor[...]
                    while true {
                        let corte = restoDirs
                            .firstIndex(of: ":")
                        let dir = corte.map {
                            restoDirs[..<$0]
                        } ?? restoDirs[...]
                        if !dir.isEmpty {
                            limpiaDir(dir)
                        }
                        guard let corte else { break }
                        restoDirs = restoDirs[
                            restoDirs.index(after: corte)...]
                    }
                }
                return false
            }
            manual = true
            return true
        }
        lineas.removeAll(where: { !conservar($0) })
        // Manual también fuera del entorno extra
        // (interruptores, env.txt, env-<title ID>.txt):
        // manda él y nuestra línea no se emite, también
        // sin mods activados (si no, el estado decía
        // «próximo arranque va sin mods» con el overlay
        // manual corriendo).
        if manualFueraDelEntornoExtra(
            clave: clave, tienda: tienda,
            juegoID: juegoID) != nil {
            manual = true
        }
        if manual {
            if lineas.count != lineasAntes { cambio = true }
            manuales.append(clave)
        } else if let lineaDeseada {
            if propias == 1, let indiceExacta {
                // Unica y exacta: vuelve a su indice
                // (todo lo anterior se conservo).
                lineas.insert(Substring(lineaDeseada),
                              at: indiceExacta)
            } else {
                lineas.append(Substring(lineaDeseada))
            }
            if lineas.count != lineasAntes { cambio = true }
            else if propias != 1 || indiceExacta == nil {
                cambio = true
            }
        } else if lineas.count != lineasAntes {
            cambio = true
        }
        return !manual && !dirs.isEmpty
    }

    // MARK: Trucos (archivo fusionado + puente en vivo)

    /// Marca de master en el código guardado (ver ModsJuegoView).
    static let marcaMaster = "{master}"

    static func esMaster(_ truco: TrucoJuego) -> Bool {
        // BOM inicial del código guardado (viejo o
        // tocado): importar ya lo quita del archivo,
        // pero guardado escondía la marca {master}
        // —el principal pasaba a depender del
        // interruptor—.
        // Sin quitar el BOM copiando (r87): con
        // dropFirst, un código guardado de megas
        // con BOM se copiaba entero en cada esMaster
        // (los filtros de fusión/huella lo llaman
        // dos veces por truco antes del tope de
        // codigoLimpio). Mirar el prefijo basta.
        guard let codigo = truco.codigo else { return false }
        // r143 (06-1): bastaba el prefijo, así que un código
        // guardado artesanal «{master}foo\n04000000…» era
        // master siempre activo aunque la marca no va en su
        // línea: codigoSinMarca no la quita (no hay salto
        // tras ella) y codigoLimpio descarta esa primera
        // línea y conserva el código. La marca vale como la
        // guarda importar, «{master}» y salto (o fin), que
        // es lo que codigoSinMarca reconoce.
        var resto = codigo[...]
        if resto.hasPrefix("\u{FEFF}") {
            resto = resto.dropFirst()
        }
        guard resto.hasPrefix(marcaMaster) else { return false }
        resto = resto.dropFirst(8) // r185 (06-9): "{master}" son 8
        return resto.isEmpty || resto.hasPrefix("\n")
            || resto.hasPrefix("\r")
    }

    /// Masters primero en una pasada, con su marca
    /// ya calculada (r94): la fusión, las claves
    /// en vivo y la huella Local hacían dos filter
    /// y una concatenación —tres copias de la
    /// lista— y esMaster tres o cuatro veces por
    /// truco en cada sincronización/render.
    static func mastersPrimero(
        _ trucos: [TrucoJuego]
    ) -> [(truco: TrucoJuego, esMaster: Bool)] {
        var masters: [(TrucoJuego, Bool)] = []
        var normales: [(TrucoJuego, Bool)] = []
        // r172 (06-10): cada lista reservaba la entrada
        // entera (el doble en total) por sincronización;
        // acotada, mismo orden.
        masters.reserveCapacity(min(trucos.count, 1024))
        normales.reserveCapacity(min(trucos.count, 1024))
        for truco in trucos {
            if esMaster(truco) {
                masters.append((truco, true))
            } else {
                normales.append((truco, false))
            }
        }
        // r195 (06-8): masters+normales copiaba las dos
        // listas a una tercera por sincronizacion.
        masters.append(contentsOf: normales)
        return masters
    }

    static func codigoSinMarca(_ truco: TrucoJuego) -> String {
        guard let crudo = truco.codigo else { return "" }
        // Substring: quitar el BOM no copia el resto
        // (r87, como esMaster); sin marca ni BOM se
        // devuelve tal cual. El BOM se quita también
        // en un truco normal: si no, codigoLimpio
        // descartaba su primera línea de código.
        var codigo = crudo[...]
        let teniaBOM = codigo.hasPrefix("\u{FEFF}")
        if teniaBOM { codigo = codigo.dropFirst() }
        // También CRLF/CR tras la marca: con solo "\n"
        // la marca viajaba en el código y la clave de
        // «ya estaba» no casaba al reimportar.
        if codigo.hasPrefix(marcaMaster) {
            let resto = codigo.dropFirst(8) // r185 (06-9)
            if resto.hasPrefix("\r\n") {
                return String(resto.dropFirst(2))
            }
            if resto.hasPrefix("\n") || resto.hasPrefix("\r") {
                return String(resto.dropFirst())
            }
            if resto.isEmpty { return "" }
        }
        return teniaBOM ? String(codigo) : crudo
    }

    /// Solo líneas de código hex, como las que importar
    /// acepta. El código guardado se escribía tal cual en el
    /// archivo fusionado y en lo exportado: un código viejo
    /// o tocado con «{otro}» dentro inyectaba un master
    /// siempre activo que nadie importó ni ve en la lista.
    /// Nombre de truco cortado como lo corta el motor:
    /// 127 BYTES UTF-8 sin partir un carácter
    /// (hle_cheats.c CHEAT_NAME_MAX). Cortar a 127
    /// caracteres dejaba nombres Unicode que el motor
    /// truncaba y su clave en .enabled no coincidía:
    /// el truco nunca se encendía.
    static func nombreTrucoCorto(_ nombre: String,
                                 maximo: Int = 127) -> String {
        // r183 (06-4): un nombre que ya cabe (y sin grafema
        // de más de 128 escalares, imposible con ≤128 bytes)
        // se recorría grafema a grafema y se copiaba entero
        // por clave/exportación; tal cual, mismo texto.
        let topeRapido = min(maximo, 128)
        if topeRapido >= 0,
           nombre.utf8.prefix(topeRapido + 1).count
               <= topeRapido {
            return nombre
        }
        var salida = ""
        salida.reserveCapacity(min(max(maximo, 0), 128))
        var bytes = 0
        for caracter in nombre {
            // Bytes y escalares contados sin
            // String(caracter) por grafema (r94),
            // parando en el escalar 129.
            var n = 0
            var escalares = 0
            for escalar in caracter.unicodeScalars {
                escalares += 1
                if escalares > 128 { break }
                let v = escalar.value
                n += v < 0x80 ? 1 : v < 0x800 ? 2
                    : v < 0x10000 ? 3 : 4
            }
            if escalares > 128 { break }
            if bytes + n > maximo { break }
            salida.append(caracter)
            bytes += n
        }
        return salida
    }

    /// Nombre que se enseña sin caracteres de formato
    /// invisibles (bidi U+202A–202E/U+2066–2069, marcas
    /// U+200B–200F, U+2060–2064, U+FEFF, U+00AD, U+061C)
    /// ni controles: un truco/mod/sala de un archivo o un
    /// par en la red se pintaba como otro nombre y el
    /// jugador encendía/entrababa en el que no era.
    /// Lista común r50/r51 entera (r52, asignado de UI):
    /// faltaban rellenos hangul U+115F/U+1160, FVS
    /// mongoles U+180B–180D, formato obsoleto
    /// U+206A–206F y anotación interlineal
    /// U+FFF9–FFFB, y un nombre de usuario/Mii/sala con
    /// eso se pintaba disfrazado pese a que kit, packer
    /// y catálogo ya los paraban. Los selectores de
    /// variación U+FE00–FE0F/U+E0100–E01EF siguen aquí
    /// aunque la lista común los deja fuera: en un
    /// nombre visible o clave de truco solo disfrazan.
    static func esInvisible(_ escalar: UnicodeScalar) -> Bool {
        let v = escalar.value
        // r171 (06-2): once rangos por escalar ASCII (el caso
        // común en nombres y claves); bajo 0x034F solo U+00AD.
        if v < 0x034F { return v == 0x00AD }
        return (0x200B...0x200F).contains(v)
            || (0x202A...0x202E).contains(v)
            || (0x2060...0x2064).contains(v)
            || (0x2066...0x2069).contains(v)
            || (0x180B...0x180D).contains(v)
            || (0x206A...0x206F).contains(v)
            || (0xFFF9...0xFFFB).contains(v)
            || (0xFE00...0xFE0F).contains(v)
            || (0xE0100...0xE01EF).contains(v)
            || (0xE0020...0xE007F).contains(v)
            || v == 0xFEFF || v == 0x00AD || v == 0x061C
            || v == 0x2028 || v == 0x2029 || v == 0x180E
            || v == 0x034F || v == 0x17B4 || v == 0x17B5
            || v == 0x3164 || v == 0xFFA0 || v == 0xE0001
            || v == 0x115F || v == 0x1160
    }

    static func nombreVisibleSeguro(_ texto: String) -> String {
        // Una pasada (r85): map(String(escalar)).joined()
        // asignaba una cadena por escalar; con un nombre
        // guardado de megas (truco/kit) eran millones de
        // asignaciones en cada exportación/render.
        // r171 (06-2): ASCII sin CharacterSet (controles
        // ASCII: <0x20 y 0x7F; invisible: ninguno).
        func esMalo(_ escalar: UnicodeScalar) -> Bool {
            let v = escalar.value
            return v < 0x80
                ? (v < 0x20 || v == 0x7F)
                : esInvisible(escalar)
                    || CharacterSet.controlCharacters
                        .contains(escalar)
        }
        // r172 (06-8): se copiaba el nombre entero escalar
        // a escalar aunque viniera limpio (el caso común,
        // por render); limpio se devuelve tal cual, mismo
        // texto.
        // r194 (06-5): con algun malo se recorria el texto
        // dos veces (allSatisfy y la copia); una pasada y
        // la salida solo nace en el primer malo, con el
        // prefijo limpio tal cual. Mismo texto.
        var salida: String?
        var indice = texto.unicodeScalars.startIndex
        while indice < texto.unicodeScalars.endIndex {
            let escalar = texto.unicodeScalars[indice]
            if esMalo(escalar) {
                if salida == nil {
                    salida = String(
                        texto.unicodeScalars[..<indice])
                    // r171 (06-1): reserva acotada a 8192.
                    salida?.reserveCapacity(
                        texto.utf8.prefix(8192).count)
                }
                salida?.unicodeScalars.append(" ")
            } else {
                salida?.unicodeScalars.append(escalar)
            }
            indice = texto.unicodeScalars.index(after: indice)
        }
        return salida ?? texto
    }

    /// La clave de un truco en el archivo fusionado: sin
    /// corchetes ni controles (un nombre guardado con salto
    /// inyectaba otra cabecera y otra clave en .enabled),
    /// cortada a 127 bytes y única sin distinguir
    /// mayúsculas («Foo»/«foo» son el mismo interruptor en
    /// el motor), con el sufijo « #2» dentro de los 127.
    /// La huella Local la usa igual para contar los bytes
    /// del archivo como la fusión.
    static func claveTruco(nombre: String,
                           usados: [String]) -> String {
        claveTruco(nombre: nombre, usados: Set(usados))
    }

    // r147 (06-6): Set(usados) se reconstruía por llamada;
    // con miles de trucos que no entran en la fusión (la
    // clave se calcula antes de juzgar el código) eran
    // miles de conjuntos de hasta 256 en cada
    // sincronización y llamada en vivo. Quien itera lleva
    // el conjunto; la forma con array queda para el resto.
    static func claveTruco(nombre: String,
                           usados: Set<String>) -> String {
        claveTrucoConBaja(nombre: nombre, usados: usados).clave
    }

    // r173 (06-5): quien fusiona bajaba la clave otra
    // vez por truco (256 por sincronización y llamada
    // en vivo) aunque aquí ya se calculó para juzgar
    // duplicados; se devuelve también, misma clave.
    static func claveTrucoConBaja(
        nombre: String, usados: Set<String>
    ) -> (clave: String, baja: String) {
        // En flujo y parando a los 127 bytes: un nombre
        // guardado enorme se transformaba entero (varias
        // copias) en cada sincronización y en cada huella,
        // aunque la clave solo usa sus primeros 127 bytes.
        // Sin String(escalar) ni array literal por
        // escalar (r94): cada nombre asignaba una
        // cadena por carácter y el recorte final
        // copiaba la clave. Lo que trimmingCharacters
        // quitaba al final solo pueden ser los « »
        // puestos aquí: todo escalar de .whitespaces
        // es esEspacio y ya entró como « ».
        var limpio = ""
        limpio.reserveCapacity(128) // r183 (06-5): la clave no pasa de 127 bytes
        var bytes = 0
        var examinados = 0
        for escalar in nombre.unicodeScalars {
            examinados += 1
            if examinados > 8192 { break }
            // r171 (06-2): ASCII sin CharacterSet (blancos y
            // controles ASCII: <=0x20 y 0x7F; invisible: no).
            let vEspacio = escalar.value
            let esEspacio = vEspacio < 0x80
                ? (vEspacio <= 0x20 || vEspacio == 0x7F)
                : CharacterSet.whitespaces.contains(escalar)
                    || CharacterSet.controlCharacters.contains(escalar)
                    || esInvisible(escalar)
            if limpio.isEmpty, esEspacio { continue }
            if esEspacio {
                limpio.append(" ")
                bytes += 1
            } else if vEspacio == 91
                || vEspacio == 93
                || vEspacio == 123
                || vEspacio == 125 {
                // r200 (06-9): escalar.value se releia
                // en los cuatro corchetes y en el
                // tamano, ya ligado como vEspacio.
                limpio.append("_")
                bytes += 1
            } else {
                limpio.unicodeScalars.append(escalar)
                let v = vEspacio
                bytes += v < 0x80 ? 1 : v < 0x800 ? 2
                    : v < 0x10000 ? 3 : 4
            }
            if bytes > 127 { break }
        }
        while limpio.hasSuffix(" ") {
            limpio.removeLast()
        }
        if limpio.isEmpty { limpio = "Truco" }
        limpio = nombreTrucoCorto(limpio)
        // Un primer grafema de más de 128 escalares deja
        // el corte vacío: la cabecera salía «[]» y su
        // código se pegaba al truco anterior en el archivo
        // fusionado (o se perdía), con la clave vacía en
        // .enabled.
        if limpio.isEmpty { limpio = "Truco" }
        var clave = limpio
        var n = 2
        // r151 (06-5): el recorte solo cambia cuando el sufijo
        // gana un dígito; se recortaba en cada candidato (hasta
        // 256 con el mismo nombre).
        // r158 (06-7): y la clave entera se bajaba a
        // minúsculas en cada candidato; el recorte bajo
        // se cachea con el recorte (el sufijo « #n» ya
        // va en minúsculas y el espacio corta cualquier
        // contexto, como la sigma final).
        // r195 (06-8): el diccionario nacia tambien sin
        // duplicado que recortar (el caso comun).
        var cortoCache: [Int: (String, String)]?
        var claveBaja = clave.lowercased()
        while usados.contains(claveBaja) {
            let sufijo = " #\(n)"
            let maximo = 127 - sufijo.utf8.count
            let (corto, cortoBajo): (String, String)
            if let guardado = cortoCache?[maximo] {
                (corto, cortoBajo) = guardado
            } else {
                let c = nombreTrucoCorto(limpio, maximo: maximo)
                (corto, cortoBajo) = (c, c.lowercased())
                if cortoCache == nil { cortoCache = [:] }
                cortoCache?[maximo] = (corto, cortoBajo)
            }
            clave = corto + sufijo
            claveBaja = cortoBajo + sufijo
            n += 1
        }
        return (clave, claveBaja)
    }

    /// Palabras de código de un truco ya limpio. Sin
    /// partir en subcadenas: se cuenta por cada truco en
    /// cada sincronización y en cada clave en vivo.
    static func palabrasCodigo(_ codigo: String) -> Int {
        // Por bytes (r94): el código limpio es hex
        // ASCII y separadores; contar grafemas
        // segmentaba hasta 73 KiB por truco en
        // cada sincronización y huella. «\r\n»
        // como dos separadores suma lo mismo.
        var total = 0
        var largo = 0
        for byte in codigo.utf8 {
            if byte == 32 || byte == 9
                || byte == 10 || byte == 13 {
                total += largo / 8
                largo = 0
                // r150 (06-1): quien llama solo juzga <= 8192
                // (fusión, claves en vivo y huella Local); contar
                // las ~32.000 palabras de un código de 256 KiB
                // entero por truco que no entra era trabajo
                // regalado. El veredicto es el mismo.
                if total > 8192 { return total }
            } else {
                largo += 1
            }
        }
        return total + largo / 8
    }

    /// Palabras de un código limpio como enteros, en orden.
    private static func palabrasEnteras(_ codigo: String)
        -> [UInt32] {
        // Por bytes (r94): split en subcadenas y
        // UInt32(radix:) por trozo de 8, dos veces
        // por truco (nulo y no soportado). El
        // código limpio es hex ASCII; un trozo con
        // algo no hex no parseaba entero y se
        // saltaba, igual aquí: el grupo de 8 con
        // un byte no hex no entra.
        var salida: [UInt32] = []
        // r183 (06-7): 1.024 fijas (4 KiB) también para un
        // código de una palabra, por truco y sincronización;
        // reserva según el prefijo acotado (una palabra por
        // cada 8 bytes como mucho), mismo resultado.
        salida.reserveCapacity(min(
            1024, codigo.utf8.prefix(8192).count / 8 + 1))
        var valor: UInt32 = 0
        var digitos = 0
        var grupoValido = true
        func cierraGrupo() {
            if digitos > 0, grupoValido {
                salida.append(valor)
            }
            valor = 0
            digitos = 0
            grupoValido = true
        }
        for byte in codigo.utf8 {
            if byte == 32 || byte == 9
                || byte == 10 || byte == 13 {
                cierraGrupo()
                continue
            }
            let digito: UInt32?
            switch byte {
            case 48...57: digito = UInt32(byte - 48)
            case 65...70: digito = UInt32(byte - 55)
            case 97...102: digito = UInt32(byte - 87)
            default: digito = nil
            }
            if let digito {
                valor = (valor << 4) | digito
            } else {
                grupoValido = false
            }
            digitos += 1
            if digitos == 8 { cierraGrupo() }
        }
        cierraGrupo()
        return salida
    }

    /// Solo palabras de fin/else (opcode 2): la cabecera de
    /// grupo de cheatslips ([Item/Misc] sobre 20000000 y su
    /// gemela de cierre sobre 20000001), no un truco
    /// (CheatFile.noop). Entraba como interruptor, ocupaba
    /// una de las 256 plazas del archivo fusionado y su
    /// huella Local no casaba con la del original, que lo
    /// deja fuera de la fusión: con muchos grupos, trucos
    /// de verdad se quedaban fuera por el tope.
    static func esCodigoNulo(_ codigo: String) -> Bool {
        esCodigoNulo(palabras: palabrasEnteras(codigo))
    }

    private static func esCodigoNulo(
        palabras: [UInt32]) -> Bool {
        !palabras.isEmpty
            && palabras.allSatisfy { $0 >> 28 == 2 }
    }

    /// «Restore Code» y afines (CheatFile.restore): el
    /// original lo deja fuera de la fusión porque el motor
    /// pone el código original de vuelta al apagar un
    /// truco. Aquí entraba como interruptor y encenderlo
    /// con los demás encendidos deshacía su código.
    static func esNombreRestaurar(_ nombre: String) -> Bool {
        // \s de Java ([ \t\n\x0B\f\r]), como el patrón
        // RESTORE del original: un nombre guardado
        // «Restore\nCode» entraba en la fusión aquí.
        // Caja solo ASCII: el (?i) de Java no casa
        // «ſ» con «s» y el caseInsensitive de ICU sí,
        // así que un truco «Reſtore Code» se quedaba
        // fuera de la fusión aquí y en el original
        // entra.
        // Sin regex (r93): se compilaba el patrón y
        // se copiaban hasta 8.192 escalares a String
        // por truco en cada sincronización y huella
        // (10.000 trucos). Escáner sobre los mismos
        // 8.192 escalares que claveTruco examina
        // (r83): una frase tras ese punto ni entra
        // en la clave que lee el motor.
        // Alternativas del patrón, sin anclar:
        // restore s+ (the s+)? (original s+)? codes,
        // original s+ codes, codes s+ restore, con
        // codes = code + s opcional.
        // r171 (06-7): dos arrays (escalares y valores) por
        // truco y sincronización; uno, mismos valores.
        var v: [UInt32] = []
        // r183 (06-6): 64 fijas reasignaban copiando hasta
        // los 8.192 escalares por nombre largo; reserva
        // según los bytes acotados, mismos valores.
        v.reserveCapacity(min(
            8192, nombre.utf8.prefix(8192).count))
        for escalar in nombre.unicodeScalars.prefix(8192) {
            v.append(escalar.value)
        }
        func letra(_ i: Int, _ esperada: UInt32) -> Bool {
            guard i < v.count else { return false }
            let c = v[i]
            return c == esperada
                || (c >= 65 && c <= 90 && c + 32 == esperada)
        }
        func palabra(_ i: Int, _ texto: String) -> Int? {
            var j = i
            for b in texto.utf8 {
                guard letra(j, UInt32(b)) else { return nil }
                j += 1
            }
            return j
        }
        func blancos(_ i: Int) -> Int? {
            var j = i
            // r187 (06-8): el array de blancos se construía
            // por carácter juzgado; \s de Java es espacio
            // o 0x09-0x0D, mismo conjunto.
            while j < v.count,
                  v[j] == 0x20 || (0x09...0x0D).contains(v[j]) {
                j += 1
            }
            return j > i ? j : nil
        }
        func codes(_ i: Int) -> Bool {
            return palabra(i, "code") != nil
        }
        func trasRestore(_ i: Int) -> Bool {
            // (the s+)? (original s+)? codes, probando
            // las combinaciones como el backtracking.
            var inicios = [i]
            if let j = palabra(i, "the"),
               let k = blancos(j) {
                inicios.append(k)
            }
            for inicio in inicios {
                if codes(inicio) { return true }
                if let j = palabra(inicio, "original"),
                   let k = blancos(j), codes(k) {
                    return true
                }
            }
            return false
        }
        for i in v.indices {
            // r187 (06-7): las tres alternativas se
            // probaban en cada escalar (hasta 8.192 por
            // truco, 10.000 trucos) y dos morían siempre
            // en la primera letra; manda esa letra (caja
            // ASCII, como letra), mismas alternativas.
            let primera = v[i]
            let bajaPrimera = primera >= 65 && primera <= 90
                ? primera + 32 : primera
            if bajaPrimera == 114, // r
               let j = palabra(i, "restore"),
               let k = blancos(j), trasRestore(k) {
                return true
            }
            if bajaPrimera == 111, // o
               let j = palabra(i, "original"),
               let k = blancos(j), codes(k) {
                return true
            }
            if bajaPrimera == 99, // c
               let j = palabra(i, "code") {
                // codes: la s opcional puede ser la
                // que abre el hueco o parte de la
                // palabra; «codes restore» y
                // «code restore» valen, «codesrestore»
                // no (sin blancos tras codes).
                let conS = letra(j, 115) ? j + 1 : j
                if let k = blancos(conS),
                   palabra(k, "restore") != nil {
                    return true
                }
            }
        }
        return false
    }

    /// Un opcode, ancho, condición u operando que el motor
    /// no corre (CheatFile.classify, el ins_dec del host):
    /// el original lo deja fuera del archivo fusionado y
    /// aquí ocupaba plaza de las 256 y su interruptor no
    /// hacía nada en silencio. Solo el veredicto, sin la
    /// clase: longitudes y rechazos tal cual classify.
    static func esCodigoNoSoportado(_ codigo: String) -> Bool {
        esCodigoNoSoportado(palabras: palabrasEnteras(codigo))
    }

    private static func esCodigoNoSoportado(
        palabras p: [UInt32]) -> Bool {
        func anchoVale(_ t: UInt32) -> Bool {
            t == 1 || t == 2 || t == 4 || t == 8
        }
        var i = 0
        while i < p.count {
            let w = p[i]
            var op = Int(w >> 28)
            if op >= 0xC { op = (op << 4) | Int((w >> 24) & 0xF) }
            if op >= 0xF0 { op = (op << 4) | Int((w >> 20) & 0xF) }
            let t = (w >> 24) & 0xF
            var len = 1
            var malo = false
            switch op {
            case 0:
                if !anchoVale(t) { malo = true }
                len = t == 8 ? 4 : 3
            case 1:
                let c = (w >> 16) & 0xF
                if !anchoVale(t) || c < 1 || c > 6 { malo = true }
                len = t == 8 ? 4 : 3
            case 2:
                break
            case 3:
                len = ((w >> 24) & 0xF) != 0 ? 1 : 2
            case 4:
                len = 3
            case 5:
                if !anchoVale(t) || ((w >> 12) & 0xF) > 3 {
                    malo = true
                }
                len = 2
            case 6:
                if !anchoVale(t) { malo = true }
                len = 3
            case 7:
                if !anchoVale(t) || ((w >> 12) & 0xF) > 4 {
                    malo = true
                }
                len = 2
            case 8:
                break
            case 9:
                if !anchoVale(t) { malo = true }
                if ((w >> 8) & 0xF) != 0 { len = t == 8 ? 3 : 2 }
            case 0xA:
                let o = (w >> 8) & 0xF
                if !anchoVale(t) || o > 5 { malo = true }
                len = o == 2 || o == 4 || o == 5 ? 2 : 1
            case 0xC0:
                let tt = (w >> 20) & 0xF
                let c = (w >> 16) & 0xF
                let o = (w >> 8) & 0xF
                if !anchoVale(tt) || c < 1 || c > 6 { malo = true }
                if o == 0 || o == 2 { len = 2 }
                else if o == 4 { len = tt == 8 ? 3 : 2 }
                else if o == 1 || o == 3 || o == 5 { len = 1 }
                else { malo = true }
            case 0xC1, 0xC2, 0xC3:
                break
            case 0xC4:
                len = 3
            default:
                malo = true
            }
            if malo || len > p.count - i { return true }
            i += len
        }
        return false
    }

    /// Si un truco entra en el archivo fusionado (y en la
    /// huella y la clave en vivo, que cuentan ese archivo):
    /// un master siempre, como en la fusión del original;
    /// un normal no si es cabecera de grupo, «Restore Code»
    /// o no soportado.
    static func entraEnFusion(nombre: String, codigo: String,
                              esMaster: Bool) -> Bool {
        if esMaster { return true }
        if esNombreRestaurar(nombre) { return false }
        // Palabras parseadas una vez (r94): nulo y
        // no soportado parseaban el código entero
        // cada uno, por truco y sincronización.
        let palabras = palabrasEnteras(codigo)
        return !esCodigoNulo(palabras: palabras)
            && !esCodigoNoSoportado(palabras: palabras)
    }

    static func codigoLimpio(_ truco: TrucoJuego) -> String {
        // Más que un archivo de trucos entero (256 KiB al
        // importar) no es un truco que corra (8192 palabras
        // son ~73 KiB): limpiarlo línea a línea en cada
        // sincronización/huella congelaba con un código
        // guardado de megas.
        let bytesCodigo = truco.codigo?
            .utf8.prefix(256 * 1024 + 1).count ?? 0
        guard bytesCodigo <= 256 * 1024 // r165 (06-4): código guardado contado entero
        else { return "" }
        // En una pasada y sin copiar cada línea: con miles
        // de trucos guardados, sincronizar limpiaba el
        // código de todos (split/map/filter/joined, varias
        // copias por truco) en cada toque de interruptor.
        // Si ya venía limpio se devuelve tal cual.
        let sinMarca = codigoSinMarca(truco)
        var lineas: [Substring] = []
        // r169 (06-8): la reserva contaba los saltos
        // recorriendo el código entero (hasta 256 KiB por
        // truco) antes de recorrerlo otra vez por líneas;
        // la capacidad no cambia el resultado.
        // r181 (06-7): reserva segun el tamano ya juzgado
        // del codigo; 64 fijas reasignaban con miles de
        // lineas en cada sincronizacion/huella.
        lineas.reserveCapacity(
            min(8192, max(64, bytesCodigo / 16)))
        var bytesLineas = 0 // r181 (06-7): capacidad de la salida
        // CRLF/CR no es «intacto»: devolverlo tal cual
        // dejaba el salto de Windows en el archivo
        // fusionado (bytes de más contra el tope de
        // 4 MiB) y en la huella Local, que parte por
        // espacios y contaba «\\r\\n» dentro de una
        // palabra: dos dispositivos con el mismo truco
        // se rechazaban por el salto de línea guardado.
        // r171 (06-8): contains("\r") recorría el código
        // entero (256 KiB por truco) y trozosFisicos lo
        // repetía; un juicio y el mismo corte que él hace.
        let tieneCR = sinMarca.contains("\r")
        var intacto = !tieneCR
        // CRLF: split(separator: "\n") no corta y el
        // código guardado con saltos de Windows salía
        // vacío entero (ningún truco corría).
        // Trozos sin copiar cada línea (r94):
        // lineasFisicas copiaba cada línea a String
        // y aquí se volvía a envolver en Substring.
        // r172 (06-6): dos replacingOccurrences copiaban
        // el código entero (hasta 256 KiB por truco) para
        // pasar CR/CRLF a LF; una pasada por bytes, mismos
        // bytes. r172 (06-7): split materializaba todas
        // las líneas; corte a corte, mismas líneas
        // (vacías incluidas).
        let textoLineas: String
        if tieneCR {
            var bytes: [UInt8] = []
            // r183 (06-8): 8.192 fijas recopiando al crecer
            // hasta los 256 KiB del código con CR; el tamaño
            // ya juzgado es la cota de la salida.
            bytes.reserveCapacity(bytesCodigo)
            // r202 (06-6): la vista utf8 y su fin se
            // pedian por byte del codigo con CR (hasta
            // 256 KiB por truco) en el bucle, el avance
            // y el juicio CRLF; una vez, mismos bytes.
            let vistaUTF8 = sinMarca.utf8
            let finUTF8 = vistaUTF8.endIndex
            var i = vistaUTF8.startIndex
            while i < finUTF8 {
                let byte = vistaUTF8[i]
                i = vistaUTF8.index(after: i)
                if byte == 0x0D {
                    bytes.append(0x0A)
                    if i < finUTF8,
                       vistaUTF8[i] == 0x0A {
                        i = vistaUTF8.index(after: i)
                    }
                } else {
                    bytes.append(byte)
                }
            }
            textoLineas = String(decoding: bytes,
                                 as: UTF8.self)
        } else {
            textoLineas = sinMarca
        }
        for cruda in sequence(
            state: textoLineas[...] as Substring?) { resto in
            guard let actual = resto else { return nil }
            if let corte = actual.firstIndex(of: "\n") {
                resto = actual[actual.index(after: corte)...]
                return actual[..<corte]
            }
            resto = nil
            return actual
        } {
            var linea = cruda
            var recortada = false
            while let primero = linea.first,
                  primero == " " || primero == "\t"
                      || primero == "\r" {
                linea = linea.dropFirst()
                recortada = true
            }
            while let ultimo = linea.last,
                  ultimo == " " || ultimo == "\t"
                      || ultimo == "\r" {
                linea = linea.dropLast()
                recortada = true
            }
            // Sin contar grafemas (r91): linea solo
            // pierde espacios/tabs/CR de los extremos
            // de cruda, así que recortada o no es lo
            // mismo que el count de antes sin
            // segmentar la línea entera por truco.
            if recortada { intacto = false }
            var palabras = 0
            var largo = 0
            var bytesLinea = 0 // r181 (06-7)
            var valida = !linea.isEmpty
            // Por bytes (r94): una línea válida es
            // hex ASCII y espacios/tabs; un byte no
            // ASCII la invalida igual que el grafema
            // no hex de antes, marca combinante
            // incluida.
            for byte in linea.utf8 {
                bytesLinea += 1
                if byte == 32 || byte == 9 {
                    if largo > 0 {
                        if largo % 8 != 0 { valida = false; break }
                        palabras += 1
                        largo = 0
                    }
                } else if (byte >= 48 && byte <= 57)
                    || (byte >= 65 && byte <= 70)
                    || (byte >= 97 && byte <= 102) {
                    largo += 1
                } else {
                    valida = false
                    break
                }
            }
            if valida {
                if largo == 0 || largo % 8 != 0 {
                    valida = false
                } else {
                    palabras += 1
                }
            }
            if valida, palabras > 0 {
                lineas.append(linea)
                bytesLineas += bytesLinea
            } else {
                intacto = false
            }
        }
        if intacto { return sinMarca }
        // r181 (06-7): salida con la capacidad sumada de
        // las lineas conservadas, sin joined sin reserva.
        var salida = ""
        salida.reserveCapacity(
            bytesLineas + max(0, lineas.count - 1))
        for (i, linea) in lineas.enumerated() {
            if i > 0 { salida.append("\n") }
            salida.append(contentsOf: linea)
        }
        return salida
    }

    /// Handle del proceso, abierto una vez: dlopen en
    /// cada toque de interruptor sin dlclose sumaba una
    /// referencia por llamada (como KitsPnk.proceso).
    nonisolated(unsafe) private static let procesoDlopen:
        UnsafeMutableRawPointer? = Darwin.dlopen(nil, RTLD_NOW)

    /// Puente real en vivo: nxhost_cheat_set del motor
    /// (hle_cheats.c dm_cheat_set, el panel del original).
    /// 1 = aplicado en vivo; 0 = no es un truco con interruptor
    /// (master, roto o apagado en tiempo de ejecución);
    /// -1 = sin esa clave cargada o sin símbolo.
    // r189 (06-3): dlsym por clave aplicada en vivo (hasta
    // 256 al apagar/encender en marcha); el simbolo del
    // proceso no cambia, como en CompanionRuntime.
    private typealias FnCheatSet = @convention(c)
        (UnsafePointer<CChar>?, Int32) -> Int32
    private static let fnCheatSet: FnCheatSet? =
        procesoDlopen
            .flatMap { Darwin.dlsym($0, "nxhost_cheat_set") }
            .map { unsafeBitCast($0, to: FnCheatSet.self) }

    static func aplicarTrucoEnVivo(nombre: String,
                                   activado: Bool) -> Int32 {
        guard let funcion = fnCheatSet else { return -1 }
        return nombre.withCString { funcion($0, activado ? 1 : 0) }
    }

    /// La clave con la que un truco quedó en el archivo
    /// fusionado (limpia, cortada a 127 bytes y única con
    /// « #2»), o nil si no entra en él (otro build, sin
    /// código, pasado un tope del motor). El puente en
    /// vivo recibía el nombre crudo guardado: dos trucos
    /// «A[B» y «A_B» se fusionan como «A_B» y «A_B #2»,
    /// y tocar el segundo en juego encendía el primero
    /// en vivo; uno con corchetes o más de 127 bytes no
    /// se encontraba nunca. Sin clave no se llama al
    /// puente: mandar el nombre crudo puede tocar otro.
    @MainActor // r205 (06-9): lee Tienda (@MainActor)
    static func claveEnVivo(trucoID: String, tienda: Tienda,
                            juegoID: String) -> String? {
        clavesEnVivo(tienda: tienda, juegoID: juegoID)[trucoID]
    }

    /// La clave de una fila concreta por su índice global
    /// (r106, 05-3): con un id repetido en el mismo juego
    /// el diccionario por id daba la clave del primero y
    /// tocar el segundo encendía el primero en vivo.
    @MainActor // r205 (06-9)
    static func claveEnVivo(indiceGlobal: Int, tienda: Tienda,
                            juegoID: String) -> String? {
        clavesEnVivoDetalle(tienda: tienda,
                            juegoID: juegoID,
                            que: .porIndice).porIndice[indiceGlobal]
    }

    /// Todas las claves por indice en una pasada
    /// (r192, 05-1): «Apagar todos» del menu en juego
    /// pedia claveEnVivo por truco y cada una
    /// reescaneaba los hasta 10.000 trucos y releia el
    /// build del pack (cuadratico al tocar). Mismas
    /// claves por indice.
    @MainActor // r205 (06-9)
    static func clavesEnVivoPorIndice(
        tienda: Tienda, juegoID: String) -> [Int: String] {
        clavesEnVivoDetalle(tienda: tienda,
                            juegoID: juegoID,
                            que: .porIndice).porIndice
    }

    /// Todas las claves en vivo en una pasada: apagar
    /// «Trucos activados» en marcha las pide todas y
    /// buscarlas una a una era cuadrático con miles de
    /// trucos guardados. `todas` lleva una clave por
    /// truco que entra en la fusión (sin principales):
    /// el diccionario por id pierde la segunda fila
    /// con id repetido y apagar todos en vivo dejaba
    /// ese truco encendido, aplicando dos veces la
    /// clave del primero. `conEstado` lleva además el
    /// interruptor de cada una (r104): al volver a
    /// encender «Trucos activados» en marcha se
    /// re-aplica lo que la lista marca activado.
    @MainActor // r205 (06-9)
    private static func clavesEnVivo(tienda: Tienda,
                                     juegoID: String)
        -> [String: String] {
        clavesEnVivoDetalle(tienda: tienda,
                            juegoID: juegoID, que: .porID).porID
    }

    // r190 (06-1): se construian los cuatro contenedores
    // (y se hasheaba/copiaba el id guardado, sin cota, en
    // porID) pidiera el llamador solo uno: apagar en
    // marcha solo usa `todas`, un interruptor solo su
    // indice. Solo se llena lo pedido, mismas claves.
    private struct QueClavesEnVivo: OptionSet {
        let rawValue: Int
        static let porID = QueClavesEnVivo(rawValue: 1)
        static let todas = QueClavesEnVivo(rawValue: 2)
        static let conEstado = QueClavesEnVivo(rawValue: 4)
        static let porIndice = QueClavesEnVivo(rawValue: 8)
    }

    @MainActor // r205 (06-9)
    private static func clavesEnVivoDetalle(
        tienda: Tienda, juegoID: String, que: QueClavesEnVivo
    ) -> (porID: [String: String], todas: [String],
          conEstado: [(clave: String, activado: Bool)],
          porIndice: [Int: String]) {
        // r170 (06-9): sin trucos de este juego no hace falta
        // leer el build del pack para devolver vacío.
        guard tienda.superficie.trucos.contains(
                  where: { $0.juegoID == juegoID }),
              let build = buildTrucos(tienda: tienda,
                                      juegoID: juegoID)
        else { return ([:], [], [], [:]) }
        // Una pasada (r137, 06-2): los dos filter+map
        // llamaban esMaster dos veces por truco y copiaban
        // la lista cuatro veces en cada llamada en vivo.
        // r169 (06-7): conIndice copiaba los hasta 10.000
        // trucos para repartirlos después en ordenados/
        // normales; el reparto va en la misma pasada, con
        // su índice global (r106, 05-3). Mismo orden.
        // r170 (06-10): índices, no copias de TrucoJuego
        // (nombre/código) de los hasta 10.000 trucos.
        var ordenados: [(indice: Int, esMaster: Bool)] = []
        // r175 (06-10): cada lista reservaba los hasta 10.000
        // trucos (el doble en total) por llamada en vivo, como
        // mastersPrimero antes de r172; acotada, mismo orden.
        // r200 (06-10): la reserva acotada y la
        // lista de trucos se releian en las dos
        // reservas y el recorrido en vivo.
        let trucosEnVivo = tienda.superficie.trucos
        let reservaTrucos = min(trucosEnVivo.count, 1024)
        ordenados.reserveCapacity(reservaTrucos)
        var normales: [(indice: Int, esMaster: Bool)] = []
        normales.reserveCapacity(reservaTrucos)
        // r195 (06-4): buildDeclarado parseaba el mismo
        // archivo por truco en cada llamada en vivo (r194
        // lo cerro solo en sincronizarTrucos); por archivo.
        for (i, truco) in trucosEnVivo.enumerated()
        where truco.juegoID == juegoID {
            var declarado: String?
            if let nombre = truco.nombreArchivo {
                if let guardado = declaradoPorArchivo[nombre] {
                    declarado = guardado
                } else {
                    declarado = buildDeclarado(
                        nombreArchivo: nombre)
                    declaradoPorArchivo[nombre] =
                        .some(declarado)
                }
            }
            if let declarado, declarado != build { continue }
            if esMaster(truco) {
                ordenados.append((i, true))
            } else {
                normales.append((i, false))
            }
        }
        // r181 (06-8): sin concatenar normales sobre
        // ordenados copiando las tuplas; dos pasadas
        // sobre las listas ya repartidas (masters y
        // luego normales), mismas claves y orden.
        // r179 (06-7): usados solo se contaba (el conjunto
        // manda); retenia hasta 256 claves por llamada.
        var usadosCuenta = 0
        var usadosSet: Set<String> = [] // r147 (06-6)
        var bytesArchivo = 0
        var claves: [String: String] = [:]
        var todas: [String] = []
        var conEstado: [(clave: String, activado: Bool)] = []
        var porIndice: [Int: String] = [:]
        // r137 (06-3): el bucle para en 256 usados
        // r181 (06-8): reserva inicial acotada en los
        // cuatro contenedores; muchos trucos quedan
        // fuera por codigo vacio, palabras o bytes.
        let plazas = min(256, ordenados.count
                         + normales.count)
        let reservaPlazas = min(plazas, 64)
        // r196 (06-7): que.contains se juzgaba hasta
        // cuatro veces por truco en cada llamada en
        // vivo; ligados una vez, mismas salidas.
        let pidePorID = que.contains(.porID)
        let pideTodas = que.contains(.todas)
        let pideConEstado = que.contains(.conEstado)
        let pidePorIndice = que.contains(.porIndice)
        if pidePorID {
            claves.reserveCapacity(reservaPlazas)
        }
        if pideTodas {
            todas.reserveCapacity(reservaPlazas)
        }
        if pideConEstado {
            conEstado.reserveCapacity(reservaPlazas)
        }
        if pidePorIndice {
            porIndice.reserveCapacity(reservaPlazas)
        }
        func procesa(_ indice: Int, _ esMaster: Bool)
            -> Bool {
            // r202 (06-7): procesa reindexaba la
            // superficie por truco en vivo teniendo
            // trucosEnVivo ya ligado (r200); la misma
            // lista, mismas claves.
            let truco = trucosEnVivo[indice]
            // Sin plazas no entra ninguno más (r111, 05-8):
            // seguir calculaba la clave y el código limpio de
            // cada truco restante en cada llamada en vivo.
            guard usadosCuenta < 256 else { return false } // r179 (06-7)
            // r195 (06-7): clave solo si el truco entra.
            let codigo = codigoLimpio(truco)
            guard !codigo.isEmpty,
                  palabrasCodigo(codigo) <= 8192
            else { return true }
            let (clave, bajaTruco) = claveTrucoConBaja(
                nombre: truco.nombre, usados: usadosSet)
            // r150 (06-1): palabras y bytes antes de
            // entraEnFusion, que parsea el código entero a
            // palabras: un truco pasado de 8192 palabras o del
            // archivo de 4 MiB se parseaba entero para luego
            // quedarse fuera por el tope. Mismos veredictos.
            // r196 (06-8): la cabecera se construia y se
            // contaba solo para su tamano (clave + 2).
            let bytesBloque = clave.utf8.count + 2 + 1
                + codigo.utf8.count + 1
            guard bytesArchivo + bytesBloque <= 4 << 20,
                  entraEnFusion(nombre: truco.nombre,
                                codigo: codigo,
                                esMaster: esMaster)
            else { return true }
            if pidePorID, claves[truco.id] == nil {
                claves[truco.id] = clave
            }
            if pidePorIndice {
                porIndice[indice] = clave
            }
            if !esMaster {
                if pideTodas {
                    todas.append(clave)
                }
                if pideConEstado {
                    conEstado.append((clave, truco.activado))
                }
            }
            bytesArchivo += bytesBloque
            // r151 (06-5): la clave se bajaba dos veces por truco.
            let baja = bajaTruco // r173 (06-5)
            usadosCuenta += 1 // r179 (06-7)
            usadosSet.insert(baja)
            return true
        }
        pasadas: for lista in [ordenados, normales] {
            for entrada in lista {
                if !procesa(entrada.indice,
                            entrada.esMaster) {
                    break pasadas
                }
            }
        }
        return (claves, todas, conEstado, porIndice)
    }

    /// Builds principales del pack (pack.tsv, filas
    /// build/mod_build main=<id>, y pack/cheats/<build>.txt),
    /// en el orden en que aparecen en pack.tsv: el primero
    /// es el mismo que lee Local (RoomCompat.mainBuild, la
    /// primera fila main=). Antes mandaba siempre la fila
    /// build aunque mod_build viniera antes, y la fusión
    /// nombraba el archivo con un build y la huella Local
    /// contaba los trucos con el otro: dos dispositivos
    /// iguales se rechazaban, o entraban trucos excluidos.
    /// Sin pack construido,
    /// vacío: el build de un truco importado no vale como
    /// build del juego (antes sí, y un truco de otro build
    /// definía el nombre del archivo fusionado).
    private static let cerrojoBuildsPack = NSLock()
    // r189 (06-6): gemelo del sello env (06-5): dos sellos
    // String con cuatro Double interpolados por llamada a
    // buildsPack (cada sincronizacion/registro); valores,
    // misma igualdad.
    private struct SelloBuildsPack: Equatable {
        let tamanoTsv: Int
        let modificadoTsv: Double
        let creadoTsv: Double
        let tamanoCheats: Int
        let modificadoCheats: Double
        let creadoCheats: Double
    }
    nonisolated(unsafe) private static var cacheBuildsPack: // r205 (06-5): solo bajo cerrojoBuildsPack
        [String: (sello: SelloBuildsPack, builds: [String],
                  modulos: [String], firma: String)] = [:]

    /// Firma de los builds de modulos (ordenados, separados
    /// por comas): la misma cadena que construia la
    /// sincronizacion en cada pasada (r182, 06-5).
    private static func firmaBuildsModulos(
        _ modulos: [String]) -> String {
        var firma = ""
        firma.reserveCapacity(modulos.reduce(0) {
            $0 + $1.utf8.count + 1
        })
        for (i, indice) in modulos.indices
            .sorted(by: { modulos[$0] < modulos[$1] })
            .enumerated() {
            if i > 0 { firma += "," }
            firma += modulos[indice]
        }
        return firma
    }

    @MainActor // r205 (06-8): lee Tienda (@MainActor)
    static func buildsDelPack(tienda: Tienda,
                              juegoID: String) -> [String] {
        buildsPack(tienda: tienda, juegoID: juegoID).builds
    }

    /// Builds completos de todos los módulos del pack
    /// (filas build/mod_build <módulo>=<id> de pack.tsv,
    /// no solo main= ni el de pack/cheats/): contra
    /// ellos se juzgan los parches IPS de un mod, como
    /// gameBuilds del original. Solo con el de main, un
    /// parche para otro módulo del mismo juego se
    /// rechazaba como de otra versión, y con el de
    /// cheats/ se rechazaba sin build de verdad.
    @MainActor // r205 (06-8)
    static func buildsModulosDelPack(tienda: Tienda,
                                     juegoID: String) -> [String] {
        buildsPack(tienda: tienda, juegoID: juegoID).modulos
    }

    /// Builds y módulos en una llamada (r94):
    /// registrar pedía los dos por separado y
    /// cada llamada repetía stats de pack/
    /// pack.tsv/cheats y la clave de caché.
    @MainActor // r205 (06-8)
    static func buildsYModulosDelPack(
        tienda: Tienda, juegoID: String
    ) -> (builds: [String], modulos: [String],
          firma: String) {
        buildsPack(tienda: tienda, juegoID: juegoID)
    }

    @MainActor // r205 (06-8)
    private static func buildsPack(tienda: Tienda,
                                   juegoID: String)
        -> (builds: [String], modulos: [String],
            firma: String) {
        func esHex(_ texto: some StringProtocol,
                   minimo: Int, maximo: Int) -> Bool {
            // Bytes (r91): contar grafemas recorría
            // un id de pack.tsv de hasta 1 MiB por
            // fila; el válido es hex ASCII. Rango,
            // no Array(16...64) creado por fila
            // (r94).
            // r166 (06-1): utf8.count recorría el id entero (de
            // hasta 1 MiB en una fila de pack.tsv) para juzgar el
            // tope; prefix, mismo juicio.
            let n = texto.utf8.prefix(maximo + 1).count
            // r169 (06-5): allSatisfy recorría el id entero
            // (hasta 1 MiB) también pasado el tope, donde
            // el veredicto ya es falso. Mismo juicio.
            guard n >= minimo, n <= maximo else { return false }
            return texto.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57)
                    || ($0 >= 65 && $0 <= 70)
                    || ($0 >= 97 && $0 <= 102)
            }
        }
        var salida: [String] = []
        var modulos: [String] = []
        // Conjuntos paralelos, orden intacto: deduplicar
        // con contains lineal era cuadrático con los
        // 100.000 candidatos <build>.txt que admite
        // pack/cheats/ (5·10^9 comparaciones) y con las
        // ~14.000 filas de módulo de pack.tsv, en cada
        // sincronización que cambiara el sello (r65).
        var salidaVista: Set<String> = []
        var modulosVistos: Set<String> = []
        // Ids ya validados hex ASCII: mayúsculas
        // por bytes, no el uppercased Unicode
        // (r94).
        func anade(_ id: some StringProtocol) {
            let corto = mayusculasASCII(
                String(id.prefix(16)))
            if salidaVista.insert(corto).inserted {
                salida.append(corto)
            }
        }
        func anadeModulo(_ id: some StringProtocol) {
            let entero = mayusculasASCII(String(id))
            if modulosVistos.insert(entero).inserted {
                modulos.append(entero)
            }
        }
        guard let pack = RutasJuego.pack(titleID: juegoID)
        else { return ([], [], "") }
        // r171 (06-9): pack.tsv/cheats se reconstruían tres y
        // dos veces por llamada; una URL cada una.
        let packTsv = pack.appendingPathComponent("pack.tsv")
        let cheatsDir = pack.appendingPathComponent(
            "cheats", isDirectory: true)
        // Gemelo de ofreceLocal/archivoEnPack (r80):
        // pack, ancestro, pack.tsv o cheats/ como
        // enlace daba los builds de otra carpeta a
        // la fusión de trucos y la puerta IPS, antes
        // de que preparar rechazara el pack enlazado.
        guard RutasJuego.packSinEnlaces(pack),
              !PartidasJuegoView.esEnlace(packTsv),
              !PartidasJuegoView.esEnlace(cheatsDir)
        else { return ([], [], "") }
        // Cacheado por el sello de pack.tsv y de la
        // carpeta cheats/: importar 500 archivos de
        // trucos lo pedía 500 veces y cada vez releía
        // pack.tsv (hasta 1 MiB) y enumeraba cheats/.
        func selloDe(_ url: URL)
            -> (tamano: Int, modificado: Double,
                creado: Double) {
            // Creación también (r83): pack.tsv/cheats
            // restaurados con tamaño/mtime servían los
            // builds anteriores a trucos y puerta IPS.
            let v = try? url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey,
                .creationDateKey])
            return (v?.fileSize ?? -1,
                    v?.contentModificationDate?
                        .timeIntervalSince1970 ?? 0,
                    v?.creationDate?
                        .timeIntervalSince1970 ?? 0)
        }
        let selloTsv = selloDe(packTsv) // r171 (06-9)
        let selloCheats = selloDe(cheatsDir)
        let sello = SelloBuildsPack(
            tamanoTsv: selloTsv.tamano,
            modificadoTsv: selloTsv.modificado,
            creadoTsv: selloTsv.creado,
            tamanoCheats: selloCheats.tamano,
            modificadoCheats: selloCheats.modificado,
            creadoCheats: selloCheats.creado)
        cerrojoBuildsPack.lock()
        if let guardado = cacheBuildsPack[pack.path],
           guardado.sello == sello {
            cerrojoBuildsPack.unlock()
            return (guardado.builds, guardado.modulos,
                    guardado.firma)
        }
        cerrojoBuildsPack.unlock()
        // Acotado: pack.tsv vive en Documents, visible en
        // Archivos, y se lee en cada sincronización.
        let textoCrudo = packTsv // r171 (06-9)
            .datosSiNoPasaDe(1 << 20)
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        // BOM: la primera fila build/main= se perdía y
        // no había build para trucos ni puerta de parches.
        let texto = textoCrudo.hasPrefix("\u{FEFF}")
            ? String(textoCrudo.dropFirst()) : textoCrudo
        // r138 (06-2): cada módulo es un hex de >=16 en el texto real.
        // r169 (06-5): texto.utf8.count se contaba cuatro
        // veces (hasta 1 MiB) para las reservas; una vez.
        let cotaBuilds = texto.utf8.count / 16 + 1
        // r176 (06-7): cuatro reservas segun el tamano
        // de pack.tsv (hasta ~65.537) para un punado de
        // builds reales; acotadas, mismo contenido.
        let reservaBuilds = min(cotaBuilds, 1024)
        modulos.reserveCapacity(reservaBuilds)
        modulosVistos.reserveCapacity(reservaBuilds)
        salida.reserveCapacity(reservaBuilds)
        salidaVista.reserveCapacity(reservaBuilds)
        var primeraFilaMain = true
        var mainRoto = false
        // CRLF: split(separator: "\n") no corta y el
        // pack.tsv entero era una fila inválida, sin
        // build para trucos ni puerta de parches.
        for linea in TrozosFisicosPerezosos(texto) { // r174 (06-4)
            // La fila main= exacta de RoomCompat.mainBuild,
            // como en Local (r48): prefijo literal y el id
            // es todo lo que sigue al primer «=», recortado
            // con trim() de Java. Partir por tabs omitiendo
            // vacíos aceptaba «build\t\tmain=<id>» (que el
            // original salta) y «build\tmain=<id>\textra»
            // (que lo invalida y manda), y un NBSP tras el
            // id se recortaba aquí y allí lo invalida: la
            // fusión nombraba el archivo con un build que
            // Local no veía.
            if linea.hasPrefix("build\tmain=")
                || linea.hasPrefix("mod_build\tmain=") {
                let id = linea.firstIndex(of: "=").map {
                    ModKits.recortarJavaTrozo(
                        linea[linea.index(after: $0)...])
                } ?? ""
                if esHex(id, minimo: 16, maximo: 64) {
                    anadeModulo(id)
                    if !mainRoto { anade(id) }
                } else if primeraFilaMain {
                    mainRoto = true
                }
                primeraFilaMain = false
                continue
            }
            // maxSplits (r66): solo se usan los dos
            // primeros campos; el segundo queda exacto
            // y los extra no se materializan.
            // Sin copiar campos (r94): split+map
            // copiaba cada campo de cada fila de
            // pack.tsv antes de saber si era build.
            // r143 (06-2): sin omitir vacíos, como la fila
            // main exacta de arriba: omitiéndolos,
            // «build\t\tfoo=<id>» y «\tbuild\tfoo=<id>»
            // declaraban un build de módulo que el
            // original salta, y «build\t=<id>» (módulo
            // vacío) también entraba en los builds que
            // juzgan la puerta IPS.
            // r159 (06-10): split materializaba los
            // campos de cada fila de pack.tsv antes de
            // juzgar el primero; solo «build\t» o
            // «mod_build\t» puede dar partes[0] válido
            // con un segundo campo.
            guard linea.hasPrefix("build\t")
                    || linea.hasPrefix("mod_build\t")
            else { continue }
            let partes = linea.split(separator: "\t",
                                     maxSplits: 2,
                                     omittingEmptySubsequences: false)
            guard partes.count >= 2,
                  partes[0] == "build" || partes[0] == "mod_build",
                  let igual = partes[1].firstIndex(of: "=")
            else { continue }
            let modulo = partes[1][..<igual]
            // Una fila main que no es la exacta (tab vacío
            // antes de main=) no es la fila main del
            // original: no manda ni bloquea a la siguiente.
            guard !modulo.isEmpty, modulo != "main" else { continue }
            let id = ModKits.recortarJavaTrozo(
                partes[1][partes[1].index(after: igual)...])
            guard esHex(id, minimo: 16, maximo: 64)
            else { continue }
            anadeModulo(id)
        }
        // Solo candidatos <build>.txt, filtrados al
        // enumerar: con el tope sobre todos los archivos,
        // 4.096 notas antes que el <build>.txt en el orden
        // de enumeración lo dejaban fuera y la fusión
        // corría sin build (r44). El tope de examinados
        // acota una carpeta patológica sin esconder el
        // build tras archivos que no son candidatos.
        var candidatos: [String] = []
        // r181 (06-3): reserva inicial acotada; sin ella
        // crecia duplicando y copiando cadenas hasta
        // 100.000 en cada lectura sin cache de builds.
        candidatos.reserveCapacity(8192)
        var examinados = 0
        let enumeradorCheats = FileManager.default.enumerator(
            at: cheatsDir,
            includingPropertiesForKeys: [.isRegularFileKey])
        while examinados < 100_000,
              let archivo = enumeradorCheats?.nextObject() as? URL {
            examinados += 1
            enumeradorCheats?.skipDescendants()
            // Carpeta «<build>.txt» tapaba el real (r57).
            // r158 (06-8): la extensión se bajaba entera
            // por archivo examinado (100.000) para casar
            // «txt»; solo una de 3 bytes puede casar,
            // como r157 (06-9).
            let extensionCruda = archivo.pathExtension
            // r163 (06-7): lowercased() copiaba la
            // extensión por archivo examinado (100.000)
            // para casar «txt»; ASCII por bytes y el
            // resto por la vía original, mismo veredicto.
            guard extensionCruda.utf8.prefix(4).count == 3, // r165 (06-10)
                  extensionCruda.utf8.allSatisfy({ $0 < 0x80 })
                    ? extensionCruda.utf8.lazy.map({
                        $0 >= 65 && $0 <= 90 ? $0 + 32 : $0
                      }).elementsEqual("txt".utf8)
                    : extensionCruda.lowercased() == "txt",
                  !PartidasJuegoView.esEnlace(archivo),
                  (try? archivo.resourceValues(
                      forKeys: [.isRegularFileKey]))?
                      .isRegularFile == true
            else { continue }
            // r171 (06-9): deletingPathExtension+componente
            // copiaban la ruta por candidato (100.000); la
            // extensión ya juzgada son los 4 bytes finales.
            // r175 (06-8): el stem se copiaba antes de juzgar
            // largo/hex; sobre la vista, y solo entra copiado
            // el candidato que casa. Mismo veredicto que esHex
            // con largo 16/32.
            let stemBytes = archivo.lastPathComponent.utf8
                .dropLast(4)
            let bytesStem = stemBytes.prefix(33).count
            if bytesStem == 16 || bytesStem == 32,
               stemBytes.allSatisfy({
                   ($0 >= 48 && $0 <= 57)
                       || ($0 >= 65 && $0 <= 70)
                       || ($0 >= 97 && $0 <= 102)
               }) {
                candidatos.append(String(
                    decoding: stemBytes, as: UTF8.self))
            }
        }
        // Ordenados por nombre: sin fila main= manda el
        // primero de pack/cheats/ y el orden de enumerar
        // no es un orden; Local (buildDelPack) elige el
        // mismo o la huella contaba unos trucos y la
        // fusión corría otros.
        // r138 (06-3): a lo sumo un build nuevo por candidato.
        // r176 (06-7): reserva para los 100.000
        // candidatos aunque casi ninguno sea build.
        salida.reserveCapacity(
            salida.count + min(candidatos.count, 1024))
        salidaVista.reserveCapacity(
            salidaVista.count + min(candidatos.count, 1024))
        // r163 (06-2): sorted() copiaba los hasta
        // 100.000 candidatos; en el sitio (último uso).
        candidatos.sort()
        for stem in candidatos { anade(stem) }
        // r130 (06-8): the entry count was capped (64) but
        // not an entry's size -- salida can hold the 100.000
        // <build>.txt candidates and modulos ~14.000 rows,
        // so 65 pathological packs retained hundreds of MB
        // of strings for the life of the process. Past a
        // generous size it is parsed each time and not
        // cached, as cacheEnvManual already does past
        // 8192 keys; a real pack's builds are a handful.
        let firma = firmaBuildsModulos(modulos) // r182 (06-5)
        if salida.count + modulos.count <= 8192 {
            cerrojoBuildsPack.lock()
            if cacheBuildsPack.count > 64 {
                cacheBuildsPack.removeAll()
            }
            cacheBuildsPack[pack.path] = (sello, salida,
                                          modulos, firma)
            cerrojoBuildsPack.unlock()
        }
        return (salida, modulos, firma)
    }

    /// El build que un archivo de trucos declara, como
    /// Cheats.buildOf: el nombre <build>.txt (16 o 32 hex)
    /// o su primera línea no vacía «build <id>». Nil si no
    /// declara ninguno.
    static func buildDeclarado(nombreArchivo: String?,
                               texto: String? = nil) -> String? {
        // Nombre de longitud real (r90): el guardado
        // puede ser de megas y se bajaba a minúsculas
        // entero y se contaba en grafemas por truco
        // en la huella, las claves en vivo, la fusión
        // y la exportación, aunque un «<build>.txt»
        // que declara son 20 o 36 bytes hex ASCII y
        // uno más largo no puede declarar por el
        // nombre (sigue pudiendo por el texto).
        if let nombreArchivo,
           nombreArchivo.utf8.prefix(37).count <= 36 { // r165 (06-10)
            // Solo «<build>.txt» declara por el nombre, como
            // Cheats.buildOf: quitar cualquier extensión
            // hacía declarar a un «<otro build>.dat» con su
            // línea «build» correcta, y se rechazaba o se
            // excluía de la fusión por un build que el
            // archivo no decía.
            // r162 (06-6): lowercased() copiaba el nombre,
            // stem.count contaba grafemas y uppercased()
            // copiaba el build, por truco. Por bytes: lo
            // que baja a «.txt» es ASCII en cualquier caja
            // y un stem hex ASCII de 16/32 grafemas son
            // 16/32 bytes hex; mismos bytes devueltos.
            // r173 (06-10): dos Array copiaban el
            // nombre y el stem por truco; la vista
            // utf8 basta, mismo veredicto.
            let bytesNombre = nombreArchivo.utf8
            // r190 (06-8): Array(suffix(4)) copiaba la cola
            // por truco juzgado (fusion/claves/exportacion,
            // hasta 10.000); la vista basta, mismo juicio.
            let colaNombre = bytesNombre.suffix(4)
            let esTxt = colaNombre.count == 4
                && nombreArchivo.utf8.prefix(5).count > 4
                && zip(colaNombre,
                       [UInt8(46), 116, 120, 116])
                    .enumerated().allSatisfy { i, par in
                        i == 0 ? par.0 == 46
                            : (par.0 | 32) == par.1
                    }
            // r233 (06-1): sin «.txt» el stem era el
            // nombre entero y un «<build>» a secas
            // (16/32 hex) declaraba, contra el
            // «solo <build>.txt» de arriba.
            let stem = bytesNombre.dropLast(4)
            if esTxt,
               stem.count == 16 || stem.count == 32,
               stem.allSatisfy({ b in
                   (48...57).contains(b)
                       || (65...70).contains(b)
                       || (97...102).contains(b)
               }) {
                // r184 (06-10): map materializaba los 16 bytes.
                return String(decoding: stem.prefix(16).lazy.map {
                    $0 >= 97 && $0 <= 122 ? $0 - 32 : $0
                }, as: UTF8.self)
            }
        }
        guard let textoCrudo = texto else { return nil }
        // BOM: «build <id>» en la primera línea no se
        // veía si el llamador no lo quitó antes.
        // Substring: quitarlo no copia el archivo.
        var resto = textoCrudo[...]
        if resto.hasPrefix("\u{FEFF}") {
            resto = resto.dropFirst()
        }
        // Solo la primera línea no vacía manda y
        // lineasFisicas materializaba el archivo
        // entero línea a línea (r90); se corta por
        // CRLF/CR/LF como ella, parando en esa línea.
        while true {
            let corte = resto.firstIndex(where: {
                $0 == "\n" || $0 == "\r" || $0 == "\r\n"
            })
            // r171 (06-10): la línea se copiaba a String y el
            // recorte la copiaba otra vez (una primera línea
            // de megas, por truco); trozo y recorte en trozo.
            let linea = corte.map { resto[..<$0] } ?? resto[...]
            // trim() y \s de Java, como Cheats.buildOf:
            // con VT/FF antes de «build» o entre «build»
            // y el id, el original lo lee y aquí el
            // archivo no declaraba build.
            let limpia = ModKits.recortarJavaTrozo(linea)
            if !limpia.isEmpty {
                // Sin copiar las partes: un token de
                // la primera línea se copiaba entero
                // antes de contarlas, y «build» en
                // minúsculas solo puede salir de ≤20
                // bytes (5 escalares de salida).
                // r158 (06-9): split materializaba todos
                // los tokens de la línea para exigir que
                // fueran dos; con maxSplits 2 el tercero
                // ya declara que hay más, mismo veredicto
                // y mismos dos primeros si solo hay dos.
                let partes = limpia.split(
                    maxSplits: 2,
                    whereSeparator: {
                        $0 == " " || $0 == "\t" || $0 == "\u{0B}"
                            || $0 == "\u{0C}" || $0 == "\r"
                    })
                // r164 (06-7): utf8.count recorría el id
                // entero dos veces y uppercased() copiaba
                // el prefijo hex ya juzgado.
                // r169 (06-6): el prefijo del id se contaba
                // dos veces y allSatisfy segmentaba el id
                // entero también pasado el techo de 64.
                let bytesID = partes.count == 2
                    ? partes[1].utf8.prefix(65).count : 0
                guard partes.count == 2,
                      partes[0].utf8.prefix(21).count <= 20,
                      partes[0].lowercased() == "build",
                      bytesID >= 16,
                      // r144 (06-1): sin máximo, un id de
                      // cientos de hex declaraba por su
                      // prefijo de 16; pack.tsv acota sus
                      // ids a 16-64 y por el nombre solo
                      // valen 16/32. Mismo techo que allí.
                      bytesID <= 64,
                      partes[1].allSatisfy({
                          $0.isASCII && $0.isHexDigit
                      })
                else { return nil }
                return String(decoding: partes[1].utf8.prefix(16).lazy.map {
                    ($0 >= 97 && $0 <= 102) ? $0 - 32 : $0
                }, as: UTF8.self) // r164 (06-7)
            }
            guard let corte else { return nil }
            resto = resto[resto.index(after: corte)...]
        }
    }

    @MainActor // r205 (06-10): lee Tienda via buildsDelPack
    private static func buildTrucos(tienda: Tienda,
                                    juegoID: String) -> String? {
        buildsDelPack(tienda: tienda, juegoID: juegoID).first
    }

    /// Escribe el archivo fusionado y su .enabled en
    /// root/cheats/<title ID>/ y emite DM_CHEATS=<esa carpeta> en
    /// el entorno extra del juego (lo último gana al arrancar).
    /// Un DM_CHEATS escrito a mano por el jugador no se pisa: se
    /// dice. Con «Trucos activados» apagado, sin trucos o sin
    /// build, la línea nuestra se retira y el estado lo declara.
    /// Lo llaman la pantalla de mods y el menú en juego al tocar
    /// un interruptor: el archivo queda siempre sincronizado.
    @MainActor // r205 (06-7): toca Tienda (@MainActor)
    static func sincronizarTrucos(tienda: Tienda,
                                  juegoID: String) -> String {
        // Igual que en mods: el juegoID nombra la carpeta y
        // ahí se borran .txt/.enabled de otros builds.
        guard PartidasJuegoView.componenteSeguro(juegoID) else {
            return "El identificador de este juego no es válido: "
                + "los trucos no se escriben."
        }
        // Con este juego en marcha no se escribe la pareja:
        // el motor reescribe <build>.enabled desde su cola
        // de archivos al tocar un truco en vivo (y al
        // dispararse uno de una pasada), con el estado que
        // cargó al arrancar. Esa escritura encolada podía
        // aterrizar DESPUÉS de la nuestra y resucitar
        // interruptores apagados aquí (o borrar los de
        // trucos importados tras arrancar, o encender otro
        // por clave «#2» tras reordenar): «Apagar todos» en
        // el panel dejaba trucos encendidos al próximo
        // arranque aunque la lista dijera apagados. El
        // cambio queda guardado en la lista y la
        // sincronización de antes de jugar (tras reabrir
        // Peanuts, como los mods) escribe la pareja antes
        // de que el motor la lea; en vivo manda el puente.
        guard ArranqueJuego.juegoEnMarchaID != juegoID else {
            // Apagar «Trucos activados» en marcha sí tiene
            // efecto en vivo: sin esto el interruptor decía
            // apagado y cada truco encendido seguía
            // corriendo (y tocar uno lo encendía en vivo)
            // hasta reabrir Peanuts. Se apagan por el
            // puente; los principales no tienen interruptor
            // en vivo y quedan hasta el próximo arranque.
            if tienda.ajustesDeJuego(id: juegoID)?
                .wrappedValue.trucosActivados != true {
                var apagados = 0
                // r244 (05-1): el código del puente se
                // tragaba para los que no apagaban y la
                // nota solo contaba aciertos, como si el
                // resto también hubiera quedado apagado
                // en vivo (igual en «Apagar todos», cuya
                // nota final es esta sincronización).
                var noApagados = 0
                // Una clave por truco de la fusión, no
                // por id: con id repetido el diccionario
                // apagaba dos veces el primero y el
                // segundo seguía encendido en vivo.
                for clave in clavesEnVivoDetalle(
                    tienda: tienda, juegoID: juegoID,
                    que: .todas).todas {
                    if aplicarTrucoEnVivo(
                        nombre: clave, activado: false) == 1 {
                        apagados += 1
                    } else {
                        noApagados += 1
                    }
                }
                return "«Trucos activados» está apagado: "
                    + textoCantidad(apagados, "truco", "trucos")
                    + (apagados == 1
                       ? " se ha apagado en vivo "
                       : " se han apagado en vivo ")
                    + "por el puente del motor"
                    + (noApagados > 0
                       ? "; " + textoCantidad(
                           noApagados, "truco", "trucos")
                           + (noApagados == 1
                              ? " no se ha podido apagar "
                              : " no se han podido apagar ")
                           + "en vivo (el motor no los tiene "
                           + "cargados o no admiten interruptor) "
                           + (noApagados == 1
                              ? "y queda como esté hasta el "
                              : "y quedan como estén hasta el ")
                           + "próximo arranque"
                       : "")
                    + "; los principales, "
                    + "si los hay, quedan hasta el próximo "
                    + "arranque. El archivo se sincroniza al "
                    + "jugar tras reabrir Peanuts."
            }
            // Simetría en vivo (r104): encenderlo en
            // marcha re-aplica por el puente lo que la
            // lista marca activado (y apaga lo demás);
            // antes caía en el aviso genérico y ningún
            // truco corría hasta reabrir, con el
            // interruptor y cada truco diciendo encendido.
            var encendidos = 0
            var noAplicados = 0 // r244 (05-1): idem
            for entrada in clavesEnVivoDetalle(
                tienda: tienda, juegoID: juegoID,
                que: .conEstado).conEstado {
                if aplicarTrucoEnVivo(
                    nombre: entrada.clave,
                    activado: entrada.activado) == 1 {
                    if entrada.activado {
                        encendidos += 1
                    }
                } else {
                    noAplicados += 1
                }
            }
            return "«Trucos activados» está encendido: "
                + textoCantidad(encendidos, "truco", "trucos")
                + (encendidos == 1
                   ? " se ha encendido en "
                   : " se han encendido en ")
                + "vivo por el puente del motor"
                + (noAplicados > 0
                   ? "; " + textoCantidad(
                       noAplicados, "truco", "trucos")
                       + (noAplicados == 1
                          ? " no se ha podido aplicar "
                          : " no se han podido aplicar ")
                       + "en vivo (el motor no los tiene "
                       + "cargados o no admiten interruptor) "
                       + (noAplicados == 1
                          ? "y manda desde el próximo arranque"
                          : "y mandan desde el próximo arranque")
                   : "")
                + "; los "
                + "principales no tienen interruptor en "
                + "vivo. El archivo se sincroniza al jugar "
                + "tras reabrir Peanuts."
        }
        guard let base = RutasJuego.base else {
            return "Sin carpeta de datos: los trucos no se pueden "
                + "escribir para el motor."
        }
        let carpeta = base.appendingPathComponent(
            "root/cheats/\(juegoID)", isDirectory: true)
        // Carpeta de trucos como enlace: ahí se escriben el
        // .txt/.enabled y se borran los de otros builds;
        // apuntando a otra carpeta borraba sus .txt.
        guard !PartidasJuegoView.esEnlace(carpeta),
              !PartidasJuegoView.esEnlace(
                  base.appendingPathComponent(
                      "root/cheats", isDirectory: true)),
              !PartidasJuegoView.esEnlace(
                  base.appendingPathComponent(
                      "root", isDirectory: true)) else {
            return "No se pudieron escribir los trucos para el "
                + "motor: la carpeta de trucos es un enlace "
                + "simbólico."
        }
        // El fusionado se rehace desde la lista guardada
        // en cada sincronización: fuera de la copia de
        // seguridad (la lista sí va en el estado). Se
        // marca también la carpeta que ya hubiera de
        // antes, aunque esta vez no se escriba nada
        // (apagado, sin trucos o sin build).
        // r192 (06-8): la segunda exclusion tras crear
        // solo hace falta si la carpeta no existia; si ya
        // estaba, esta primera ya la marco y la segunda
        // repetia stat/enlace/lectura por sincronizacion.
        let carpetaExistia = RutasJuego.excluirDeCopia(carpeta)
        let ajustes = tienda.ajustesDeJuego(id: juegoID)
        let encendidos = ajustes?.wrappedValue.trucosActivados ?? false
        // r170 (06-9/06-10): sin trucos del juego no se lee
        // el build del pack ni se copian los TrucoJuego.
        // r195 (06-6): indices del juego en una pasada y
        // filtro de build en otra sobre ellos; contains
        // para en el primer truco del juego y el filtro
        // va en la pasada unica, mismos indices/excluidos.
        let build = tienda.superficie.trucos.contains(
            where: { $0.juegoID == juegoID })
            ? buildTrucos(tienda: tienda, juegoID: juegoID)
            : nil
        // Un truco guardado que declara otro build (de una
        // versión anterior del juego, o importado antes de
        // esta puerta) no se fusiona en el archivo de este
        // build: escribiría en las direcciones de otra
        // versión. Sin build declarado no se puede saber y
        // se queda, como hasta ahora.
        // r142 (06-3): una pasada, sin filtrar dos veces
        // (por juego y por build) copiando los hasta
        // 10.000 trucos en cada sincronización.
        // r202 (06-8): la lista de trucos se releia en
        // la reserva, el recorrido por juego/build y
        // las dos pasadas de fusion (10.000); una vez
        // tras leer el build (CoW), mismos indices.
        let trucosSuperficie = tienda.superficie.trucos
        var indicesTrucos: [Int] = []
        indicesTrucos.reserveCapacity(
            min(trucosSuperficie.count, 1024))
        var excluidos = 0
        // r194 (06-4): buildDeclarado parseaba el mismo
        // nombre de archivo por truco (hasta 10.000 de un
        // mismo .txt) en cada sincronizacion; por archivo.
        var declaradoPorArchivo: [String: String?] = [:]
        for (indice, truco) in trucosSuperficie
            .enumerated() where truco.juegoID == juegoID { // r202 (06-8)
            var declarado: String?
            if build != nil, let nombre = truco.nombreArchivo {
                if let guardado = declaradoPorArchivo[nombre] {
                    declarado = guardado
                } else {
                    declarado = buildDeclarado(
                        nombreArchivo: nombre)
                    declaradoPorArchivo[nombre] =
                        .some(declarado)
                }
            }
            if let build, let declarado,
               declarado != build {
                excluidos += 1
            } else {
                indicesTrucos.append(indice)
            }
        }
        var quitarLinea = true
        var estado: String
        if !encendidos {
            // r249 (05-2): acotado a la lista; con un
            // DM_CHEATS manual mandando, «ningún truco se
            // aplica» era falso (lo suyo sí corre).
            estado = "«Trucos activados» está apagado: DM_CHEATS no se "
                + "emite desde la lista y ningún truco de la lista "
                + "(ni los principales) se aplica desde el "
                + "próximo arranque."
        // trucos, no trucosActuales (r93): ese nombre
        // solo existía en la vista y aquí no
        // compilaba; el vacío que manda es el de la
        // fusión ya filtrada por build.
        } else if indicesTrucos.isEmpty {
            estado = excluidos > 0
                ? "Los trucos guardados son de otro build del "
                    + "juego: no se aplican a este."
                : "Sin trucos importados: DM_CHEATS no se emite "
                    + "desde la lista." // r249 (05-2)
        } else if build == nil {
            estado = "Trucos guardados, pero aún no se aplican: falta "
                + "el build del pack (construye el juego) para nombrar "
                + "el archivo que el motor busca."
        } else if let build {
            do {
                try FileManager.default.createDirectory(
                    at: carpeta, withIntermediateDirectories: true)
                if !carpetaExistia { // r192 (06-8)
                    RutasJuego.excluirDeCopia(carpeta)
                }
                // Masters primero, como la fusión del original;
                // claves únicas «Nombre #2» también para datos viejos.
                var usadosCuenta = 0 // r179 (06-7): solo se contaba
                var usadosSet: Set<String> = [] // r147 (06-6)
                // r176 (06-4): las lineas (hasta 4 MiB)
                // se retenian enteras y luego se copiaban
                // a Data; el Data se construye al aceptar
                // cada truco, mismos bytes.
                var nuevoTxt = Data()
                // r196 (06-9): las claves activas se
                // retenian en un array y luego se copiaban
                // a nuevoEnabled; directo, mismos bytes.
                var nuevoEnabled = Data()
                var fueraPorTope = 0
                var bytesArchivo = 0
                // r170 (06-10): masters primero por índice,
                // sin copiar los TrucoJuego otra vez.
                var ordenados: [(indice: Int,
                                 esMaster: Bool)] = []
                var normales: [(indice: Int,
                                esMaster: Bool)] = []
                // r203 (06-7): min(indicesTrucos.count,
                // 1024) se recalculaba en las dos
                // reservas al sincronizar; una vez.
                let reservaIndicesTrucos =
                    min(indicesTrucos.count, 1024)
                ordenados.reserveCapacity(
                    reservaIndicesTrucos) // r175 (06-10)
                normales.reserveCapacity(
                    reservaIndicesTrucos)
                for indice in indicesTrucos {
                    if esMaster(
                        trucosSuperficie[indice]) { // r202 (06-8)
                        ordenados.append((indice, true))
                    } else {
                        normales.append((indice, false))
                    }
                }
                // r183 (06-1): sin concatenar normales sobre
                // ordenados copiando las tuplas (como clavesEnVivo
                // en r181); dos pasadas, mismo orden.
                // r138 (06-4): tope de 256 trucos por archivo.
                var procesados = 0
                pasadas: for lista in [ordenados, normales] {
                for (indice, esMaster) in lista {
                    // r183 (06-1): pasado el tope se recorrían
                    // los hasta 10.000 restantes copiando cada
                    // TrucoJuego solo para contarlos fuera; el
                    // resto se cuenta de una vez, mismo aviso.
                    guard usadosCuenta < 256 else {
                        fueraPorTope += ordenados.count
                            + normales.count - procesados
                        break pasadas
                    }
                    procesados += 1
                    let truco =
                        trucosSuperficie[indice] // r202 (06-8)
                    // Topes del motor (hle_cheats.c): 256
                    // trucos por archivo y 8192 palabras por
                    // truco. Pasados, el motor saltaba el
                    // resto en silencio (o las líneas que
                    // sobraban, dejando medio truco corriendo)
                    // y la lista enseñaba interruptores que
                    // no hacían nada. Fuera y dicho. El de 256
                    // va antes de limpiar el código: con
                    // miles de trucos guardados se limpiaba el
                    // código de todos en cada sincronización.
                    // r195 (06-7): la clave se calculaba antes
                    // de saber si el truco entraba (codigo
                    // vacio o pasado de palabras).
                    let codigo = codigoLimpio(truco)
                    // Sin código hex no es un truco: una
                    // cabecera vacía en el archivo y su clave
                    // en .enabled fingían un interruptor.
                    // Y una cabecera de grupo, un «Restore
                    // Code» o un no soportado tampoco entra
                    // (entraEnFusion): ocupaban plaza de
                    // las 256 y trucos de verdad se quedaban
                    // fuera por el tope.
                    // r150 (06-1): como en clavesEnVivo, el tope
                    // de palabras se juzga abajo antes de parsear;
                    // aquí solo el vacío, que no parsea nada. El
                    // entraEnFusion va tras los topes.
                    guard !codigo.isEmpty else { continue }
                    guard palabrasCodigo(codigo) <= 8192 else {
                        fueraPorTope += 1
                        continue
                    }
                    let (clave, bajaTruco) = claveTrucoConBaja(
                        nombre: truco.nombre, usados: usadosSet)
                    // Y 4 MiB el archivo entero (FILE_MAX):
                    // más grande no es un archivo de trucos
                    // para el motor y no corre ninguno,
                    // aunque cada importado pese 256 KiB y
                    // entre varios se pase del tope.
                    // r196 (06-8): cabecera construida y
                    // contada por truco; tamano directo y
                    // anexado por partes abajo, mismos bytes.
                    let bytesCabecera = clave.utf8.count + 2
                    let bytesBloque = bytesCabecera + 1
                        + codigo.utf8.count + 1
                    guard bytesArchivo + bytesBloque <= 4 << 20
                    else {
                        fueraPorTope += 1
                        continue
                    }
                    guard entraEnFusion(
                              nombre: truco.nombre,
                              codigo: codigo,
                              esMaster: esMaster)
                    else { continue }
                    bytesArchivo += bytesBloque
                    // r151 (06-5): como en clavesEnVivo.
                    let baja = bajaTruco // r173 (06-5)
                    usadosCuenta += 1 // r179 (06-7)
                    usadosSet.insert(baja)
                    // r183 (06-2): nuevoTxt crecía recopiendo
                    // hasta los 4 MiB del archivo en cada
                    // sincronización; reserva al primer bloque
                    // aceptado, mismos bytes.
                    if nuevoTxt.isEmpty {
                        nuevoTxt.reserveCapacity(min(
                            1 << 20, bytesBloque + 4096))
                    }
                    nuevoTxt.append(contentsOf: [
                        esMaster ? 0x7B : 0x5B]) // { o [
                    nuevoTxt.append(contentsOf: clave.utf8)
                    nuevoTxt.append(contentsOf: [
                        esMaster ? 0x7D : 0x5D, 0x0A]) // } o ]
                    nuevoTxt.append(contentsOf: codigo.utf8)
                    nuevoTxt.append(contentsOf: [0x0A])
                    if !esMaster, truco.activado {
                        if nuevoEnabled.isEmpty {
                            nuevoEnabled.reserveCapacity(min(
                                256 << 10, bytesCabecera + 4096))
                        }
                        nuevoEnabled.append(
                            contentsOf: clave.utf8)
                        nuevoEnabled.append(contentsOf: [0x0A])
                    }
                }
                }
                // Sin ningún truco que entre (p. ej. el
                // único guardado pasa de 8192 palabras, que
                // importar admite: 8193 palabras son 73 KiB
                // de los 256 KiB del archivo) no es un fallo
                // de escritura: se escribe la pareja vacía
                // y no se emite DM_CHEATS, sin bloquear el
                // arranque. Antes lanzaba y el estado «No
                // se pudieron escribir…» impedía jugar
                // aunque el truco estuviera apagado (r72).
                // Los dos archivos van juntos: si .enabled
                // falla tras escribir .txt, el motor leía
                // trucos nuevos con interruptores viejos y el
                // aviso decía que no se había escrito nada.
                let urlTxt = carpeta
                    .appendingPathComponent("\(build).txt")
                let urlEnabled = carpeta
                    .appendingPathComponent("\(build).enabled")
                // El anterior solo para reponerlo si algo
                // falla, y acotado a lo que el motor lee
                // (4 MiB el .txt, 256 claves el .enabled):
                // cargarlo a 64 MiB por archivo en cada
                // sincronización (abrir la pantalla, tocar
                // un interruptor en juego, jugar) era memoria
                // regalada en LiveContainer. Uno mayor no
                // corre en el motor: no se toca ninguno
                // de los dos (r108, 05-10, abajo).
                let txtAnterior = urlTxt.datosSiNoPasaDe(4 << 20)
                let enabledAnterior = urlEnabled
                    .datosSiNoPasaDe(256 << 10)
                // Existe pero no se pudo guardar
                // para la vuelta atrás (r108,
                // 05-10): un .txt de más de 4 MiB o
                // un .enabled de más de 256 KiB
                // leía nil como si no existiera y
                // el rollback borraba el anterior.
                // No se toca ninguno de los dos.
                func existeSinLeer(_ url: URL,
                                   _ anterior: Data?)
                    -> Bool {
                    anterior == nil
                        && (FileManager.default
                                .fileExists(atPath: url.path)
                            || PartidasJuegoView
                                .esEnlace(url))
                }
                if existeSinLeer(urlTxt, txtAnterior)
                    || existeSinLeer(urlEnabled,
                                     enabledAnterior) {
                    throw NSError(
                        domain: "Partidas", code: 14,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "el archivo de trucos que "
                                + "ya hay pasa del tope "
                                + "que el motor lee o no "
                                + "es un archivo regular: "
                                + "no se ha tocado; "
                                + "revísalo en Archivos"])
                }
                // r195 (06-5): la igualdad del .txt (hasta
                // 4 MiB) se juzgaba dos veces por sincronizacion.
                let txtCambia = txtAnterior != nuevoTxt
                do {
                    // Solo lo que cambió: tocar un interruptor
                    // reescribía el .txt entero (hasta 4 MiB)
                    // aunque solo cambiara el .enabled, y
                    // abrir la pantalla o jugar reescribía los
                    // dos sin haber tocado nada.
                    if txtCambia {
                        // Corte entre los dos archivos: con el
                        // .enabled viejo sobre el .txt nuevo,
                        // una clave repetida («Nombre #2» al
                        // reordenar o reimportar) encendía
                        // otro truco en el próximo arranque.
                        // Vaciarlo antes deja, si la app muere
                        // a mitad, trucos sin encender en vez
                        // de trucos cambiados; los master no
                        // dependen del .enabled.
                        if enabledAnterior != Data() {
                            try Data().write(to: urlEnabled,
                                             options: .atomic)
                        }
                        try nuevoTxt.write(to: urlTxt,
                                           options: .atomic)
                    }
                    if enabledAnterior != nuevoEnabled
                        || txtCambia {
                        try nuevoEnabled.write(to: urlEnabled,
                                               options: .atomic)
                    }
                } catch {
                    // r217 (06-1): la vuelta atrás ignoraba
                    // sus propios fallos y reponía el
                    // .enabled viejo aunque el .txt nuevo
                    // se hubiera quedado (su reposición
                    // falló): la pareja mezclada que el
                    // vaciado previo existía para evitar,
                    // con claves que encienden otro truco.
                    // El .enabled anterior solo vuelve si
                    // el .txt en disco es otra vez el
                    // anterior (releído: si la escritura
                    // original falló, el viejo seguía ahí
                    // y la reposición sobraba); si no, el
                    // .enabled queda vacío, trucos sin
                    // encender en vez de trucos cambiados.
                    let txtRepuesto: Bool
                    if let txtAnterior {
                        try? txtAnterior.write(
                            to: urlTxt, options: .atomic)
                        txtRepuesto = urlTxt
                            .datosSiNoPasaDe(4 << 20)
                            == txtAnterior
                    } else {
                        // Solo archivo: una carpeta
                        // «<build>.txt» plantada se borraba
                        // recursiva en el rollback (r56,
                        // gemelo r55-ui).
                        txtRepuesto =
                            borrarSoloArchivo(urlTxt)
                    }
                    if txtRepuesto {
                        if let enabledAnterior {
                            try? enabledAnterior.write(
                                to: urlEnabled,
                                options: .atomic)
                        } else {
                            _ = borrarSoloArchivo(
                                urlEnabled)
                        }
                    } else if (try? Data().write(
                            to: urlEnabled,
                            options: .atomic)) == nil {
                        _ = borrarSoloArchivo(urlEnabled)
                    }
                    // r228 (06-2): con la pareja anterior
                    // repuesta y verificada, quitarLinea
                    // seguia true y la linea DM_CHEATS se
                    // retiraba igual: los trucos que ya
                    // funcionaban dejaban de aplicarse en
                    // silencio tras un fallo de escritura.
                    // Solo se conserva si el .txt anterior
                    // (no vacio) y su .enabled estan otra
                    // vez en disco tal cual; si la vuelta
                    // quedo a medias, la linea se retira
                    // como hasta ahora.
                    if txtRepuesto,
                       let txtAnterior, !txtAnterior.isEmpty {
                        let enabledRepuesto: Bool
                        if let enabledAnterior {
                            enabledRepuesto = urlEnabled
                                .datosSiNoPasaDe(256 << 10)
                                == enabledAnterior
                        } else {
                            enabledRepuesto =
                                !FileManager.default.fileExists(
                                    atPath: urlEnabled.path)
                                && !PartidasJuegoView
                                    .esEnlace(urlEnabled)
                        }
                        if enabledRepuesto {
                            quitarLinea = false
                        }
                    }
                    throw error
                }
                // Los de otro build se van, como Cheats.merge:
                // un .enabled viejo resucitaba al volver el
                // build anterior.
                let enumeradorCarpeta = FileManager.default
                    .enumerator(at: carpeta,
                                includingPropertiesForKeys: nil)
                // Hijos recogidos antes de borrar (r106,
                // 05-5, como el staging de r105): mutar
                // durante la enumeración puede saltar un
                // .enabled de otro build, que resucita al
                // volver ese build.
                // r175 (06-9): se retenian las hasta 100.001 URL
                // de todos los hijos aunque casi ninguno fuera
                // candidato; el filtro (extension/clave/tallo,
                // sin mutar) va al enumerar y solo se recogen
                // los borrables. Mismo tope de examinados.
                var candidatosBorrar: [URL] = []
                var examinadosCarpeta = 0
                // El actual se reconoce plegado, como
                // APFS: creado como «<build>.TXT» o con
                // el build en minúsculas es el mismo
                // archivo que urlTxt/urlEnabled, y con
                // el nombre exacto la limpieza lo
                // borraba tras no reescribirlo por
                // «solo lo que cambió», emitiendo
                // DM_CHEATS sin su .txt/.enabled (r64).
                // Claves una sola vez y extensión antes
                // que resourceValues: por hijo se plegaban
                // tres nombres y se hacía stat aunque no
                // fuera .txt/.enabled. Y el tope sube a
                // 100.000 examinados, como el resto de
                // enumeraciones: con 4.096, un .enabled
                // de otro build tras miles de archivos
                // ajenos quedaba sin borrar y resucitaba
                // al volver ese build (r65).
                let claveTxt = ModKits.claveAPFS("\(build).txt")
                let claveEnabled = ModKits.claveAPFS(
                    "\(build).enabled")
                while examinadosCarpeta < 100_000,
                      let hijo = enumeradorCarpeta?
                          .nextObject() as? URL {
                    enumeradorCarpeta?.skipDescendants()
                    examinadosCarpeta += 1
                    // r157 (06-9): la extensión se bajaba
                    // entera por hijo (100.000) para casar
                    // txt/enabled; solo 3/7 bytes pueden
                    // serlo, como r153.
                    let extensionCruda = hijo.pathExtension
                    // r163 (06-7): al ternario le faltaba
                    // su cadena vacía (no compilaba, como
                    // r151) y lowercased() copiaba por hijo
                    // (100.000); ASCII por bytes y el resto
                    // por la vía original, mismo veredicto.
                    let bytesExtension = extensionCruda.utf8.prefix(8).count // r165 (06-10): solo 3/7 casan
                    let esTxtOEnabled: Bool = {
                        guard bytesExtension == 3
                                || bytesExtension == 7
                        else { return false }
                        if extensionCruda.utf8
                            .allSatisfy({ $0 < 0x80 }) {
                            return extensionCruda.utf8.lazy.map({
                                $0 >= 65 && $0 <= 90
                                    ? $0 + 32 : $0
                            }).elementsEqual(
                                (bytesExtension == 3
                                    ? "txt" : "enabled").utf8)
                        }
                        let baja = extensionCruda.lowercased()
                        return baja == "txt" || baja == "enabled"
                    }()
                    guard esTxtOEnabled else { continue }
                    // r186 (06-3): lastPathComponent
                    // dos veces por candidato (clave y
                    // tallo); nombre una vez.
                    let nombreHijo = hijo.lastPathComponent
                    let claveHijo = ModKits.claveAPFS(
                        nombreHijo)
                    guard claveHijo != claveTxt,
                          claveHijo != claveEnabled
                    else { continue }
                    // Solo archivos de build nuestros
                    // (r109, 05-10): se borraba todo
                    // .txt/.enabled regular de la
                    // carpeta, también uno puesto a
                    // mano que no nombra ningún build.
                    // r175 (06-9): tallo por la vista, sin
                    // deletingPathExtension+componente.
                    let talloBytes = nombreHijo
                        .utf8.dropLast(bytesExtension + 1)
                    guard talloBytes.prefix(17).count == 16,
                          talloBytes.allSatisfy({
                              ($0 >= 48 && $0 <= 57)
                                  || ($0 >= 65 && $0 <= 70)
                                  || ($0 >= 97 && $0 <= 102)
                          }) else { continue }
                    candidatosBorrar.append(hijo)
                }
                for hijo in candidatosBorrar {
                    // Solo archivos regulares que no sean
                    // enlace: una carpeta «otro.txt» se
                    // borraba recursiva entera por extensión.
                    let valoresHijo = try? hijo.resourceValues(
                        forKeys: [.isRegularFileKey,
                                  .isSymbolicLinkKey])
                    if valoresHijo?.isRegularFile == true,
                       valoresHijo?.isSymbolicLink != true {
                        try? FileManager.default.removeItem(at: hijo)
                    }
                }
                // Con la pareja vacía nuestra línea se
                // retira (quitarLinea sigue true) y un
                // DM_CHEATS manual ya no resucita la
                // pareja vieja de esta carpeta.
                quitarLinea = nuevoTxt.isEmpty
                estado = nuevoTxt.isEmpty
                    ? "Ningún truco guardado entra en el archivo "
                        + "del motor (sin código aplicable o fuera "
                        + "de los topes): DM_CHEATS no se emite."
                    : "DM_CHEATS apunta a los trucos de este juego "
                        + "(build \(build)): el motor los lee al "
                        + "arrancar, desde el próximo arranque."
                if fueraPorTope > 0 {
                    estado += " "
                        + textoCantidad(fueraPorTope,
                                        "truco", "trucos")
                        + (fueraPorTope == 1
                           ? " no entra: " : " no entran: ")
                        + "el motor admite 256 por archivo, 8.192 " // r265-08.2
                        + "palabras por truco y 4 MiB el archivo."
                }
            } catch {
                estado = "No se pudieron escribir los trucos para el "
                    + "motor: \(motivoErrorArchivo(error))"
                if !quitarLinea { // r228 (06-2)
                    estado += " Los trucos de antes quedan "
                        + "como estaban y DM_CHEATS sigue "
                        + "apuntando a ellos."
                }
            }
        } else {
            estado = "Los trucos no se emiten al motor."
        }
        // La línea en el entorno extra: la nuestra se reconoce por
        // acabar en root/cheats/<title ID> (la ruta del contenedor
        // puede cambiar); otra DM_CHEATS es manual y manda.
        if let ajustes {
            // Solo «\n» como en emitir (r70).
            var lineas = ModKits.trozosEnv(
                ajustes.wrappedValue.entornoExtra)
            var manual = false
            // Plegado del juego una vez (r90): se
            // plegaba por línea DM_CHEATS, y el
            // segmento —que puede ser de megas en una
            // línea manual— hasta cuatro veces.
            // Acotado (r91), como en emitir: un
            // juegoID/segmento de megas se plegaba
            // entero por línea DM_CHEATS; la carpeta
            // de trucos no pasa de 255 bytes.
            let juegoPlegado: String? =
                juegoID.utf8.prefix(1025).count <= 1024 // r165 (06-2)
                ? ModKits.plegadoAPFS(juegoID) : nil
            let lineasAntes = lineas.count
            // r267 (06-1): idem emitir/companion: la
            // linea propia exacta se repone en su
            // indice, no al final en cada sincronizacion.
            let lineaDeseada = "DM_CHEATS=\(carpeta.path)"
            var indiceLinea = 0
            var propias = 0
            var indiceExacta: Int?
            // r180 (06-2): gemelo del de emitir, en el sitio.
            func conservar(_ linea: Substring) -> Bool {
                defer { indiceLinea += 1 }
                // Sin quitar el BOM, como en emitir: esa
                // línea no manda al arrancar (r45).
                let limpia = ModKits.recortarJavaTrozo(linea)
                // r189 (06-4): «DM_CHEATS» ya es clave
                // valida; sin revalidarla por linea.
                guard let valor = valorEnvValidada(
                        limpia, clave: "DM_CHEATS")
                else { return true }
                // Nuestra también con el id de antes de la
                // migración (SINID-… u otra caja), como en
                // emitir: si no, contaba como manual y los
                // trucos de ese juego no se emitían nunca
                // más, con la carpeta del id retirado
                // mandando al arrancar.
                // Marca en frontera de componente
                // (r110, 05-4): «copiaroot/cheats/<juego>»
                // contaba como nuestra y la línea manual
                // se retiraba. La última en frontera, como
                // antes la última sin más.
                // r174 (06-6): String(sufijo) copiaba el
                // resto de la línea por cada marca
                // «root/cheats/» en frontera —cuadrático
                // con una línea manual artesanal—; el
                // segmento queda en trozo y solo se copia
                // acotado a 1.024 al plegarlo/juzgarlo.
                var segmento: Substring?
                var desde = valor.startIndex
                while let hallada = valor.range(
                    of: "root/cheats/",
                    range: desde..<valor.endIndex) {
                    if hallada.lowerBound == valor.startIndex
                        || valor[valor.index(
                            before: hallada.lowerBound)]
                            == "/" {
                        segmento = valor[hallada.upperBound...]
                    }
                    desde = valor.index(
                        after: hallada.lowerBound)
                }
                // SINID- como componente único: una manual
                // a root/cheats/SINID-…/subcarpeta contaba
                // como nuestra por el prefijo y se retiraba.
                let segmentoPlegado = segmento.flatMap {
                    $0.utf8.prefix(1025).count <= 1024 // r165 (06-2)
                        ? ModKits.plegadoAPFS(String($0)) : nil
                }
                if let segmento, let segmentoPlegado {
                    // r187 (06-10): hasPrefix("sinid-") y
                    // componenteSeguro(String(segmento)) —con su
                    // copia del segmento— se juzgaban dos veces
                    // por línea manual; el prefijo una vez y el
                    // componente perezoso, mismos veredictos.
                    let esSinid = segmentoPlegado
                        .hasPrefix("sinid-")
                    var seguroCache: Bool?
                    func segmentoSeguro() -> Bool {
                        if let seguroCache { return seguroCache }
                        let valor = PartidasJuegoView
                            .componenteSeguro(String(segmento))
                        seguroCache = valor
                        return valor
                    }
                    if segmentoPlegado == juegoPlegado
                        || (esSinid && segmentoSeguro()) {
                    // Nunca el id vivo: un SINID-… puede
                    // ser el juegoID de hoy (sin title ID
                    // detectado) y borrar su carpeta se
                    // llevaba el <build>.txt/.enabled
                    // recién escritos, emitiendo DM_CHEATS
                    // a una carpeta ya borrada. Misma
                    // guarda que emitir con el staging.
                    if esSinid,
                       segmentoPlegado != juegoPlegado,
                       segmentoSeguro() {
                        let vieja = base.appendingPathComponent(
                            "root/cheats/\(segmento)",
                            isDirectory: true)
                        if !PartidasJuegoView.esEnlace(vieja) {
                            try? FileManager.default
                                .removeItem(at: vieja)
                        }
                    }
                    propias += 1 // r267 (06-1)
                    if linea == Substring(lineaDeseada) {
                        indiceExacta = indiceLinea
                    }
                    return false
                }
                }
                manual = true
                return true
            }
            lineas.removeAll(where: { !conservar($0) })
            // Manual fuera del entorno extra también manda
            // (interruptores/env.txt antes, env-<title
            // ID>.txt después): sin esto nuestra línea lo
            // pisaba o era pisada diciendo «apunta a los
            // trucos de este juego».
            if manualFueraDelEntornoExtra(
                clave: "DM_CHEATS", tienda: tienda,
                juegoID: juegoID) != nil {
                manual = true
            }
            if manual, !quitarLinea {
                // Acotado (r91): el estado retenía y
                // enseñaba un juegoID de megas entero.
                estado = "Trucos escritos en root/cheats/"
                    + "\(textoAcotado(juegoID, maximo: 64)), "
                    + "pero tu DM_CHEATS manual (entorno extra, "
                    + "interruptores o archivo env) manda al "
                    + "arrancar y no se ha pisado."
            } else if manual {
                estado += " Tu DM_CHEATS manual (entorno extra, "
                    + "interruptores o archivo env) manda al "
                    + "arrancar y no se ha pisado."
            }
            var cambio = lineas.count != lineasAntes
            if !manual, !quitarLinea {
                if propias == 1, let indiceExacta {
                    lineas.insert(Substring(lineaDeseada),
                                  at: indiceExacta)
                    cambio = lineas.count != lineasAntes
                } else {
                    lineas.append(Substring(lineaDeseada))
                    cambio = true
                }
            }
            if let nuevo = ModKits.reescribirEnv(
                lineas, cambio: cambio,
                original: ajustes.wrappedValue.entornoExtra) {
                ajustes.wrappedValue.entornoExtra = nuevo
            }
        } else if !quitarLinea {
            estado = "Trucos escritos, pero este juego no está en la "
                + "biblioteca y no hay entorno extra donde emitir "
                + "DM_CHEATS: aún no se aplican."
        }
        if excluidos > 0, !indicesTrucos.isEmpty {
            estado += " "
                + textoCantidad(excluidos, "truco guardado",
                                "trucos guardados")
                + (excluidos == 1
                   ? " de otro build no se aplica a este."
                   : " de otro build no se aplican a este.")
        }
        return estado
    }
}

/// Mods y trucos por juego, traducción de `mods/*` del original: añadir
/// desde archivo/zip/carpeta con su disposición detectada (Atmosphère,
/// Yuzu/Eden, Ryujinx, SD, DLC; `.pchtxt`, IPS, `.mncf`, trucos),
/// interruptor por mod, orden (cuál gana) por arrastre, trucos con
/// interruptores (los {master} siempre activos, duplicados como
/// «Nombre #2», tope de 256 KiB por archivo, como el original),
/// «Obtener mods» (la página del mod en el navegador; la app nunca
/// descarga un mod) y kits de mods firmados solo con permiso. Los
/// trucos se escriben fusionados en root/cheats/<title ID>/ y se
/// emiten al motor con DM_CHEATS en el entorno extra del juego; si
/// falta el build del pack o hay un DM_CHEATS manual, la pantalla lo
/// dice en vez de prometer que se aplican.
struct ModsJuegoView: View {
    @EnvironmentObject var tienda: Tienda
    // Tema y tamaño de texto (r264-08.1/08.4):
    // captions en el texto tranquilo del tema y
    // filas de mod/truco en columna en tamaños
    // accesibles, como el resto de la app.
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto
    // Foco al comprobar kits (r264-08.5): el botón
    // se apaga al tocarlo y el foco caía al
    // principio hasta el aviso del final.
    @AccessibilityFocusState
    private var focoKitsMods: String?
    /// Foco VoiceOver al borrar (r268-08.1): la
    /// fila de mod/truco borrada desaparece sin
    /// diálogo y el foco caía al principio; va a
    /// «Añadir mod»/«Importar trucos», que quedan
    /// siempre en su sección.
    @AccessibilityFocusState
    private var focoVozMods: String?
    let juegoID: String
    @State private var selector: SelectorMods?
    enum SelectorMods { case mods, trucos, kit }
    @State private var aviso: String?
    @State private var kitsPermitidos = ModKits.permitido
    @State private var estadoTrucos: String?
    @State private var estadoMods: String?
    @State private var comprobandoKits = false
    @State private var exportandoTrucos = false
    // Sin valor inicial con IO: el inicializador de
    // @State se evalúa en cada init de la vista y
    // libroGuardado lee y analiza la lista (hasta 1 MiB)
    // aunque SwiftUI descarte el valor. Se carga una vez
    // al aparecer.
    @State private var libroKits: ModKits.Libro?
    // Qué juego se está viendo con este estado: SwiftUI
    // reutiliza el @State al salir de un juego y entrar
    // en otro en la misma posición, y la comprobación de
    // kits en curso del juego anterior pintaba su
    // catálogo y su aviso en el nuevo al terminar.
    @State private var juegoVisibleID: String?
    // Catálogo y kits en disco, calculados al aparecer y
    // al comprobar: en el cuerpo, cada render reanalizaba
    // la lista (regex por entrada) y leía/hasheaba cada
    // kit para decir si está aquí.
    @State private var entradasCatalogo: [ModKits.EntradaCatalogo] = []
    // r191 (06-10): URL(string:) y host por entrada y
    // render; calculados al refrescar el catalogo,
    // alineados por indice. Mismo enlace y texto.
    @State private var urlsCatalogo:
        [(url: URL, host: String)?] = []
    @State private var kitsAqui: Set<String> = []
    // Kits de este juego, calculados al refrescar
    // (r94): la sección filtraba el libro entero
    // —miles de kits— en cada render.
    @State private var kitsDeEsteJuego: [ModKits.Kit] = []

    // r169 (06-10): había un `mods` calculado que nadie
    // leía (las filas salen de indicesMod, r93) y filtraba
    // copiando los hasta 10.000 mods si se tocaba; fuera.
    var body: some View {
        // Índices globales por posición una vez: el get
        // de cada interruptor recorría la lista entera
        // (10.000 filas × 10.000 en cada render). Por
        // posición y no por id: con un id repetido en
        // este juego (datos viejos), el interruptor y
        // el valor de la segunda fila enseñaban y
        // tocaban la primera, así que encender el
        // segundo mod/truco encendía el otro. La
        // identidad del ForEach también es la posición,
        // que con id repetido SwiftUI reutilizaba la
        // fila equivocada.
        // r202 (06-9): las listas de mods y trucos se
        // releian en reserva, recorrido y cada fila
        // por render (10.000); una vez cada una
        // (CoW). globalMod/globalTruco y los get/set
        // siguen en vivo en tienda.
        let modsSuperficie = tienda.superficie.mods
        let trucosSuperficie = tienda.superficie.trucos
        var indicesMod: [Int] = []
        // r178 (06-1): reservaba los 10.000 mods y trucos
        // por render aunque solo entren los de este juego.
        indicesMod.reserveCapacity(
            min(modsSuperficie.count, 1024))
        for (i, mod) in modsSuperficie.enumerated()
        where mod.juegoID == juegoID {
            indicesMod.append(i)
        }
        var indicesTruco: [Int] = []
        indicesTruco.reserveCapacity(
            min(trucosSuperficie.count, 1024)) // r178 (06-1)
        for (i, truco) in trucosSuperficie.enumerated()
        where truco.juegoID == juegoID {
            indicesTruco.append(i)
        }
        // Sin copias por render (r93): r92 dejó una
        // pasada, pero map copiaba los hasta 10.000
        // mods y trucos a arrays nuevos y el
        // ForEach los volvía a copiar enumerados;
        // las filas salen de los índices globales.
        // Y «trucos.isEmpty» de abajo refiltraba los
        // 10.000 pese a tener indicesTruco.
        func globalMod(_ posicion: Int) -> Int? {
            guard posicion >= 0,
                  posicion < indicesMod.count else { return nil }
            let i = indicesMod[posicion]
            return tienda.superficie.mods.indices.contains(i)
                && tienda.superficie.mods[i].juegoID == juegoID
                ? i : nil
        }
        // r249 (05-4): sin title ID hex16 el catálogo y
        // los kits no pueden casar nada; decir «no tiene
        // mods probados / no trae kit» fingía haber
        // mirado la lista para este juego.
        let esTitleID = juegoID.utf8.prefix(17).count == 16
            && juegoID.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57)
                    || ($0 >= 65 && $0 <= 70)
                    || ($0 >= 97 && $0 <= 102)
            }
        func globalTruco(_ posicion: Int) -> Int? {
            guard posicion >= 0,
                  posicion < indicesTruco.count else { return nil }
            let i = indicesTruco[posicion]
            return tienda.superficie.trucos.indices.contains(i)
                && tienda.superficie.trucos[i].juegoID == juegoID
                ? i : nil
        }
        return Form {
            Section {
                if let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                    Toggle("Trucos activados", isOn: ajustes.trucosActivados)
                        .onChange(of: ajustes.wrappedValue.trucosActivados) {
                            _, _ in
                            tienda.guardarEstadoAhora() // r206 (06-9)
                            sincronizarTrucos()
                        }
                }
                if let estadoTrucos {
                    Text(estadoTrucos)
                        .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                }
            }
            Section("Mods (en orden: el de arriba gana)") {
                if indicesMod.isEmpty {
                    Text("Ningún mod añadido todavía.")
                        .foregroundStyle(tema.texto2) // r264-08.4
                }
                ForEach(indicesMod.indices,
                        id: \.self) { posicion in
                    let mod = modsSuperficie[indicesMod[posicion]] // r202 (06-9)
                    // r185 (06-2): nombre seguro dos veces por
                    // fila y render; una vez, mismo texto.
                    let nombreSeguroMod = textoSeguroAcotado(
                        mod.nombre, maximo: 128)
                    // En columna en tamaños
                    // accesibles (r264-08.1):
                    // nombre, detalle y el
                    // interruptor se aplastaban.
                    let disposicionMod =
                        tamanoTexto.isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout())
                    disposicionMod {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(nombreSeguroMod)
                            Text(detalleMod(mod))
                                .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                        }
                        if !tamanoTexto.isAccessibilitySize {
                            Spacer()
                        }
                        Toggle("", isOn: Binding<Bool>(
                            get: { globalMod(posicion).map {
                                tienda.superficie.mods[$0].activado
                            } ?? false },
                            set: { nuevo in
                                if let i = globalMod(posicion) {
                                    tienda.superficie.mods[i]
                                        .activado = nuevo
                                }
                                // r206 (06-9): registro
                                // durable antes de
                                // reescenificar/emitir.
                                tienda.guardarEstadoAhora()
                                sincronizarMods()
                            }))
                        .labelsHidden()
                        .accessibilityLabel("Activar mod \(nombreSeguroMod)")
                    }
                }
                .onDelete { indices in
                    // Solo las filas elegidas: borrar por id
                    // se llevaba también un mod de otro
                    // juego con el id repetido en datos
                    // viejos, sin que el gesto lo dijera.
                    // remove(atOffsets:) (r94):
                    // remove(at:) por fila desplazaba
                    // la lista entera por cada borrado.
                    // r179 (06-5): se enumeraban los hasta
                    // 10.000 mods pese a indicesMod ya hecho.
                    var globales = IndexSet()
                    for posicion in indices
                    where posicion < indicesMod.count {
                        globales.insert(indicesMod[posicion])
                    }
                    // Nombres de ahora para el anuncio
                    // (r268-08.1), antes de borrar.
                    let nombresBorrados = globales.map {
                        textoSeguroAcotado(
                            tienda.superficie.mods[$0]
                                .nombre,
                            maximo: 128)
                    }
                    tienda.superficie.mods
                        .remove(atOffsets: globales)
                    // r206 (06-9): el borrado se vuelca
                    // antes de que la limpieza retire su
                    // staging (ver sincronizarMods, 06-1).
                    tienda.guardarEstadoAhora()
                    sincronizarMods()
                    if !nombresBorrados.isEmpty {
                        focoVozMods = "anadir-mod"
                        AccessibilityNotification
                            .Announcement(
                                nombresBorrados.count == 1
                                ? "Mod \(nombresBorrados[0]) "
                                    + "borrado."
                                : "\(numeroEspanol(nombresBorrados.count)) "
                                    + "mods borrados.")
                            .post()
                    }
                }
                .onMove { origen, destino in moverMods(origen, destino) }
                Button("Añadir mod (archivo, zip o carpeta)") {
                    selector = .mods
                }
                .accessibilityFocused(
                    $focoVozMods,
                    equals: "anadir-mod") // r268-08.1
                if let estadoMods {
                    Text(estadoMods)
                        .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                }
                Text("Formatos comunes: Atmosphère (romfs/exefs), parches "
                     + ".pchtxt, IPS y .mncf. El romfs y la SD de los "
                     + "mods activados se escenifican y el motor los "
                     + "lee al arrancar (DM_ROMFS_OVERLAY/"
                     + "DM_SDCARD_OVERLAY, el de arriba gana), desde "
                     + "el próximo arranque. El código (exefs o "
                     + "plugin .nro/skyline) no entra en el arranque "
                     + "normal: necesita construcción "
                     + "con mods, como en el original. Nada se "
                     + "descarga sin tu permiso.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
            }
            Section("Trucos") {
                if indicesTruco.isEmpty {
                    Text("Sin trucos. Importa un archivo de trucos y cada "
                         + "sección [Nombre] entra con su interruptor; las "
                         + "{Nombre} principales entran siempre activos.")
                        .foregroundStyle(tema.texto2) // r264-08.4
                }
                ForEach(indicesTruco.indices,
                        id: \.self) { posicion in
                    let truco = trucosSuperficie[indicesTruco[posicion]] // r202 (06-9)
                    let esPrincipal = esMaster(truco)
                    // r185 (06-3): nombre seguro hasta tres
                    // veces por fila y render; una vez.
                    let nombreSeguroTruco = textoSeguroAcotado(
                        truco.nombre, maximo: 128)
                    // En columna en tamaños
                    // accesibles (r264-08.1):
                    // nombre, campo Valor e
                    // interruptor en una fila
                    // dejaban el nombre en una
                    // franja.
                    let disposicionTruco =
                        tamanoTexto.isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout())
                    disposicionTruco {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(nombreSeguroTruco)
                            if esPrincipal {
                                Text("Principal: siempre activo con "
                                     + "«Trucos activados»")
                                    .font(.caption)
                                    .foregroundStyle(tema.texto2) // r264-08.4
                            } else if let archivo = truco.nombreArchivo {
                                Text(textoSeguroAcotado(archivo, maximo: 128))
                                    .font(.caption)
                                    .foregroundStyle(tema.texto2) // r264-08.4
                            }
                        }
                        if !tamanoTexto.isAccessibilitySize {
                            Spacer()
                        }
                        if esPrincipal {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(tema.texto2) // r264-08.4
                                .accessibilityHidden(true) // r264-08.1: «Principal» ya va en el texto
                        } else {
                            TextField("Valor", text: Binding<String>(
                                get: { globalTruco(posicion).map {
                                    tienda.superficie.trucos[$0]
                                        .valorNumerico
                                } ?? "" },
                                set: { nuevo in
                                    if let i = globalTruco(posicion) {
                                        tienda.superficie.trucos[i]
                                            .valorNumerico =
                                            textoAcotado(nuevo,
                                                         maximo: 64)
                                    }
                                }))
                            // Valor tal cual: el autocorrector
                            // y la mayúscula inicial reescribían
                            // un valor hex/texto al teclearlo
                            // (r84); los demás campos de valor
                            // ya iban así.
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityLabel(
                                "Valor del truco \(nombreSeguroTruco)")
                            .frame(width:
                                tamanoTexto.isAccessibilitySize
                                ? 160 : 64) // r264-08.1
                            .multilineTextAlignment(.trailing)
                            Toggle("", isOn: Binding<Bool>(
                                get: { globalTruco(posicion).map {
                                    tienda.superficie.trucos[$0]
                                        .activado
                                } ?? false },
                                set: { nuevo in
                                    if let i = globalTruco(posicion) {
                                        tienda.superficie.trucos[i]
                                            .activado = nuevo
                                    }
                                    tienda.guardarEstadoAhora() // r206 (06-9)
                                    sincronizarTrucos()
                                }))
                            .labelsHidden()
                            .accessibilityLabel(
                                "Activar truco \(nombreSeguroTruco)")
                        }
                    }
                }
                .onDelete { indices in
                    // Solo las filas elegidas, como en mods:
                    // por id caía también un truco de otro
                    // juego con el id repetido.
                    // r179 (06-5): idem con indicesTruco.
                    var globales = IndexSet()
                    for posicion in indices
                    where posicion < indicesTruco.count {
                        globales.insert(indicesTruco[posicion])
                    }
                    let nombresBorrados = globales.map {
                        textoSeguroAcotado(
                            tienda.superficie.trucos[$0]
                                .nombre,
                            maximo: 128)
                    }
                    tienda.superficie.trucos
                        .remove(atOffsets: globales)
                    tienda.guardarEstadoAhora() // r206 (06-9)
                    sincronizarTrucos()
                    // Foco y anuncio (r268-08.1), como
                    // en mods.
                    if !nombresBorrados.isEmpty {
                        focoVozMods = "importar-trucos"
                        AccessibilityNotification
                            .Announcement(
                                nombresBorrados.count == 1
                                ? "Truco \(nombresBorrados[0]) "
                                    + "borrado."
                                : "\(numeroEspanol(nombresBorrados.count)) "
                                    + "trucos borrados.")
                            .post()
                    }
                }
                Button("Importar trucos (archivo .txt)") {
                    selector = .trucos
                }
                .accessibilityFocused(
                    $focoVozMods,
                    equals: "importar-trucos") // r268-08.1
                if !indicesTruco.isEmpty {
                    // Bajo demanda: ShareLink(item:) construía
                    // la exportación entera en cada render.
                    Button {
                        exportandoTrucos = true
                    } label: {
                        Label("Exportar trucos (formato Atmosphère)",
                              systemImage: "square.and.arrow.up")
                    }
                    Button("Apagar todos los trucos") {
                        // r189 (06-9): recorria los hasta
                        // 10.000 trucos de todos los juegos
                        // con indicesTruco ya hecho en el
                        // body; solo los de este, mismos.
                        // r191 (06-1): cada asignacion
                        // publicaba la superficie entera y
                        // rearmaba el guardado (hasta 10.000
                        // renders al tocar); se apagan en
                        // local y entran de una vez, mismos
                        // trucos y mismo orden.
                        var trucosApagados = tienda.superficie.trucos
                        var huboCambio = false
                        for i in indicesTruco
                        where trucosApagados.indices.contains(i) {
                            // r202 (06-10): la fila se
                            // reindexaba en juego, activado
                            // y master por truco al apagar
                            // todos; una vez, mismos trucos.
                            let trucoApagado = trucosApagados[i]
                            guard trucoApagado.juegoID == juegoID,
                                  trucoApagado.activado,
                                  !esMaster(trucoApagado)
                            else { continue }
                            trucosApagados[i].activado = false
                            huboCambio = true
                        }
                        if huboCambio {
                            tienda.superficie.trucos = trucosApagados
                            tienda.guardarEstadoAhora() // r206 (06-9)
                        }
                        sincronizarTrucos()
                        // Fin anunciado (r264-08.3):
                        // los interruptores de arriba
                        // cambiaban en silencio, y
                        // sin ninguno encendido el
                        // botón no decía nada.
                        AccessibilityNotification
                            .Announcement(
                                huboCambio
                                ? "Todos los trucos apagados."
                                : "No había trucos "
                                    + "encendidos que apagar.")
                            .post()
                    }
                }
                Text("Se escriben fusionados como <build>.txt + "
                     + "<build>.enabled y el motor los lee al arrancar "
                     + "por DM_CHEATS (en el entorno extra del juego). "
                     + "El campo Valor solo se guarda: aún no se sustituye "
                     + "en el código. Los trucos del perfil en "
                     + "pack/cheats aún no se fusionan con estos.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
            }
            Section("Obtener mods") {
                if entradasCatalogo.isEmpty {
                    Text(libroKits == nil
                         ? "Sin lista de kits de mods todavía: el catálogo viene "
                           + "en esa lista firmada. Permite las descargas y "
                           + "comprueba una vez."
                         : !esTitleID // r249 (05-4)
                         ? "Este juego aún no tiene title ID, así que el "
                           + "catálogo no puede casar mods probados con él."
                         : "El catálogo no tiene mods probados para este juego.")
                        .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                }
                ForEach(entradasCatalogo.indices,
                        id: \.self) { indiceEntrada in
                    let entrada = entradasCatalogo[indiceEntrada]
                    VStack(alignment: .leading, spacing: 4) {
                        // Una parada por entrada
                        // (r264-08.2): nombre, autor
                        // y cada estado eran paradas
                        // sueltas antes del enlace,
                        // como la fila del feed de
                        // r262-08.5. El enlace queda
                        // aparte, con su nombre.
                        VStack(alignment: .leading, spacing: 4) {
                        Text(entrada.nombre).font(.subheadline.bold())
                        Text("De \(entrada.por)"
                             + (entrada.kit != nil
                                ? " · se convierte con su kit de mods" : ""))
                            .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                        ForEach(entrada.estados.indices,
                                id: \.self) { indiceEstado in
                            let estado =
                                entrada.estados[indiceEstado]
                            Text("\(estado.mod) en el juego \(estado.juego): "
                                 + "\(textoEstadoCatalogo(estado.estado)) — "
                                 + "\(estado.dice) (\(estado.dispositivo), "
                                 + "\(ModKits.fechaVisibleLista(estado.fecha)))")
                                .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                        }
                        }
                        .accessibilityElement(children: .combine)
                        // Solo web (r94): la URL viene del
                        // catálogo y Link abría cualquier
                        // esquema (tel:, otra app) con el
                        // anfitrión vacío disfrazado de
                        // «otro sitio».
                        // r189 (06-7): url.host se pedia en
                        // el juicio y otra vez en el texto,
                        // por entrada y render; una vez.
                        // r191 (06-10): y la URL entera se
                        // construia por render; viene del
                        // refresco, alineada por indice.
                        let pagina = indiceEntrada
                            < urlsCatalogo.count
                            ? urlsCatalogo[indiceEntrada] : nil
                        if let pagina {
                            // Con el anfitrión a la vista: el
                            // texto solo no decía a qué sitio
                            // manda el catálogo.
                            Link("Obtener (página del mod en "
                                 + "\(pagina.host))",
                                 destination: pagina.url)
                            // Con el mod (r262-08.2):
                            // en el rotor todos los
                            // «Obtener» del mismo
                            // anfitrión eran iguales.
                            .accessibilityLabel(
                                "Obtener \(entrada.nombre) "
                                + "(página del mod en "
                                + "\(pagina.host))")
                            .accessibilityHint(
                                "Abre su página en tu "
                                + "navegador; Peanuts no "
                                + "descarga el mod.")
                        }
                    }
                    .padding(.vertical, 2)
                }
                Text("Peanuts nunca descarga un mod: «Obtener» abre su "
                     + "página en tu navegador y el archivo vuelve por "
                     + "«Añadir mod», como el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
            }
            Section("Kits de mods") {
                Toggle("Descargar kits de mods", isOn: $kitsPermitidos)
                    .onChange(of: kitsPermitidos) { _, nuevo in
                        ModKits.permitido = nuevo
                    }
                Button(comprobandoKits ? "Comprobando…" : "Comprobar ahora") {
                    comprobarKits()
                }
                .disabled(!kitsPermitidos || comprobandoKits)
                // Apagado con su motivo
                // (r262-08.1), como r258-08.1:
                // sin permiso o comprobando solo
                // se oía el título en gris.
                .accessibilityLabel(
                    comprobandoKits
                    ? "Comprobar kits de mods "
                        + "ahora: ya se está "
                        + "comprobando"
                    : !kitsPermitidos
                    ? "Comprobar kits de mods "
                        + "ahora: enciende "
                        + "«Descargar kits de mods» "
                        + "primero"
                    : "Comprobar ahora")
                .accessibilityFocused(
                    $focoKitsMods,
                    equals: "comprobar-kits-mods") // r264-08.5
                if comprobandoKits {
                    // Progreso con foco
                    // (r264-08.5), como «Buscando
                    // kits» de Ajustes: el botón
                    // apagado perdía el foco y
                    // hasta el aviso no se oía
                    // que se está comprobando.
                    let disposicionComprobando =
                        tamanoTexto.isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout(
                            spacing: 8))
                    disposicionComprobando {
                        ProgressView()
                        Text("Comprobando la lista de kits de mods…")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "Comprobando la lista de kits de mods")
                    .accessibilityFocused(
                        $focoKitsMods,
                        equals: "comprobando-kits-mods")
                }
                Button("Usar un archivo de kit…") { selector = .kit }
                if libroKits != nil {
                    let deEsteJuego = kitsDeEsteJuego
                    if deEsteJuego.isEmpty {
                        Text(esTitleID // r249 (05-4)
                             ? "La lista firmada no trae kit de mods para este juego."
                             : "Este juego aún no tiene title ID, así que la "
                               + "lista firmada no puede casar kits con él.")
                            .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
                    }
                    ForEach(deEsteJuego) { kit in
                        LabeledContent(
                            "Kit de mods \(kit.port) \(kit.version)",
                            value: !kit.corre
                                ? "necesita una app más nueva"
                                : kitsAqui.contains(kit.sha256)
                                    ? "en este iPhone" : "sin descargar")
                    }
                }
                Text("Un kit de mods convierte un mod hecho para otra versión "
                     + "del juego; trae solo la receta, nunca el mod. La "
                     + "lista va firmada y cada kit se comprueba por su "
                     + "huella antes de guardarse.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-08.4
            }
        }.temaFormulario()
        // Desplazar pliega el teclado (r91): este Form
        // tiene campos y no lo hacía.
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Mods y trucos")
        .toolbar { EditButton() }
        .onAppear {
            // r194 (06-1): tres @State se reasignaban en
            // cada onAppear aunque no cambiaran.
            if juegoVisibleID != juegoID {
                juegoVisibleID = juegoID
            }
            migrarLegado()
            // Siempre, no solo la primera vez: la lista y
            // el permiso pueden haber cambiado en la
            // pantalla de otro juego (o en otra ventana)
            // y esta enseñaba el catálogo y el interruptor
            // de antes. El libro va cacheado por sello.
            libroKits = ModKits.libroGuardado()
            // r203 (06-9): permitido (UserDefaults) y
            // actualizandoAhora (cerrojo) se leian dos
            // veces en cada onAppear si cambiaban;
            // una vez cada uno.
            let permitidoKits = ModKits.permitido
            if kitsPermitidos != permitidoKits {
                kitsPermitidos = permitidoKits
            }
            let actualizandoKits = ModKits.actualizandoAhora
            if comprobandoKits != actualizandoKits {
                comprobandoKits = actualizandoKits
            }
            refrescarCatalogo()
            sincronizarMods()
            sincronizarTrucos()
        }
        .sheet(isPresented: $exportandoTrucos) {
            NavigationStack {
                Form {
                    ShareLink(item: textoTrucos()) {
                        Label("Compartir trucos exportados",
                              systemImage: "square.and.arrow.up")
                    }
                }.temaFormulario()
                .navigationTitle("Exportar trucos")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Cerrar") {
                            exportandoTrucos = false
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .fileImporter(isPresented: Binding(
                        get: { selector != nil },
                        set: { if !$0 { selector = nil } }),
                      allowedContentTypes: selector == .mods
                          ? [.item, .folder, .zip] : [.item],
                      // El kit es uno: con selección múltiple
                      // se importaba solo el primero y el
                      // resto se perdía en silencio.
                      allowsMultipleSelection: selector != .kit) { resultado in
            let destino = selector
            selector = nil
            let urls: [URL]
            switch resultado {
            case .success(let elegidas): urls = elegidas
            case .failure(let error):
                // Cancelar no avisa; un fallo real del selector, sí.
                aviso = mensajeErrorSelector(error, que: destino == .kit ? "el kit" : destino == .mods ? "el mod" : "los trucos")
                return
            }
            let omitidas = max(0, urls.count - 500)
            if destino == .kit {
                if let url = urls.first {
                    importarKit(url)
                } else {
                    aviso = "El selector no devolvió ningún "
                        + "archivo. Inténtalo de nuevo."
                }
            } else if destino == .mods {
                if urls.isEmpty {
                    aviso = "El selector no devolvió ningún "
                        + "archivo. Inténtalo de nuevo."
                    return
                }
                // El aviso de cada mod (rechazo o kit) se
                // recoge antes de sincronizar: el estado
                // de la sincronización lo pisaba siempre
                // y un mod rechazado por otro juego o
                // sin disposición desaparecía sin motivo.
                // r181 (06-5): primeros 20 y conteo del
                // resto, mismo texto de aviso.
                var avisosMods: [String] = []
                var avisosModsTotal = 0
                avisosMods.reserveCapacity(min(20, urls.count))
                // r191 (06-4/5): cada archivo del lote
                // reescaneaba los hasta 10.000 mods plegando
                // su nombre para el duplicado, pedia los
                // builds del pack y publicaba la superficie
                // al entrar; indice de claves, builds y
                // altas una vez por lote, mismos veredictos
                // (la clave resumida casa igual que el
                // escaneo: exacto implica misma clave) y
                // mismo orden. Con un solo archivo no se
                // indexa, como antes.
                var clavesPresentes: Set<String>?
                if urls.count > 1 {
                    var claves: Set<String> = []
                    claves.reserveCapacity(min(
                        tienda.superficie.mods.count, 1024))
                    for mod in tienda.superficie.mods
                    where mod.juegoID == juegoID {
                        if let nombreArchivo = mod.nombreArchivo {
                            claves.insert(ModKits
                                .claveAPFSResumida(nombreArchivo))
                        }
                    }
                    clavesPresentes = claves
                }
                let buildsLote = ModsYTrucosAplicados
                    .buildsYModulosDelPack(tienda: tienda,
                                           juegoID: juegoID)
                var modsNuevos: [ModJuego] = []
                modsNuevos.reserveCapacity(min(urls.count, 500))
                var cuentaMods = tienda.superficie.mods.count
                for url in urls.prefix(500) {
                    // r192 (06-2): aviso es @State y se
                    // escribia (nil + rechazo) por archivo
                    // del lote (hasta 500 renders del
                    // formulario); registrarMod devuelve su
                    // aviso y solo se publica el final.
                    if let aviso = registrarMod(
                        url,
                        clavesPresentes: &clavesPresentes,
                        builds: buildsLote,
                        nuevos: &modsNuevos,
                        cuentaMods: &cuentaMods) {
                        avisosModsTotal += 1
                        if avisosMods.count < 20 {
                            avisosMods.append(aviso)
                        }
                    }
                }
                if !modsNuevos.isEmpty {
                    tienda.superficie.mods
                        .append(contentsOf: modsNuevos)
                    // r206 (06-8): altas durables antes de
                    // escenificar; morir con el registro en
                    // la pausa de guardado dejaba el staging
                    // huérfano y la limpieza siguiente lo
                    // borraba sin mod que lo reclamara.
                    tienda.guardarEstadoAhora()
                }
                sincronizarMods()
                // r180 (06-6): prefix+arrays+joined copiaba
                // los avisos a dos arrays; directo, mismo
                // texto (vacio si no hay ninguno).
                var textoAviso = avisosMods
                    .joined(separator: " ")
                if avisosModsTotal > 20 {
                    if !textoAviso.isEmpty { textoAviso += " " }
                    textoAviso += "Y " + textoCantidad(
                        avisosModsTotal - 20,
                        "aviso", "avisos") + " más de mods."
                }
                if let estadoMods {
                    if !textoAviso.isEmpty { textoAviso += " " }
                    textoAviso += estadoMods
                }
                aviso = textoAviso
                if omitidas > 0 {
                    aviso = (aviso.map { $0 + " " } ?? "")
                        + textoCantidad(omitidas,
                                        "archivo", "archivos")
                        + (omitidas == 1
                           ? " de la selección no se ha procesado"
                           : " de la selección no se han procesado")
                        + " (máximo 500 por "
                        + "vez); vuelve a elegirlos."
                }
            } else {
                var leidos = 0
                var maestros = 0
                var yaEstaban = 0
                // r181 (06-5): primeros 20 y conteo.
                var fallos: [String] = []
                var fallosTotal = 0
                fallos.reserveCapacity(min(20, urls.count))
                // Índice una vez para todo el lote: cada
                // archivo lo reconstruía sobre todos los
                // trucos guardados (500 archivos × miles de
                // trucos, copiando su código entero como
                // clave del diccionario).
                let indiceTrucos = indiceTrucosImportar()
                // r190 (06-10): los builds del pack se
                // pedian por archivo del lote (hasta 500:
                // stats y clave de cache cada vez); una
                // vez para todo el lote, mismo build.
                let delPackTrucos = ModsYTrucosAplicados
                    .buildsDelPack(tienda: tienda,
                                   juegoID: juegoID)
                for url in urls.prefix(500) {
                    let resultado = registrarTrucos(
                        url, indice: indiceTrucos,
                        delPack: delPackTrucos)
                    leidos += resultado.leidos
                    maestros += resultado.maestros
                    yaEstaban += resultado.yaEstaban
                    if let error = resultado.error {
                        fallosTotal += 1
                        if fallos.count < 20 {
                            fallos.append(error)
                        }
                    }
                }
                // r206 (06-8): como los mods, los trucos
                // importados se vuelcan antes de escribir
                // la pareja fusionada.
                tienda.guardarEstadoAhora()
                sincronizarTrucos()
                if fallosTotal > 0 {
                    // Acotado como partidas/amiibo/mods:
                    // 500 fallos con su nombre de archivo
                    // eran una alerta de ~200 KB.
                    // r184 (06-8): joined + dos concatenaciones
                    // copiaban el aviso entero dos veces.
                    var textoFallo = fallos
                        .joined(separator: " ")
                    if fallosTotal > 20 {
                        textoFallo += " Y " + textoCantidad(
                            fallosTotal - 20,
                            "fallo", "fallos")
                            + " más de trucos."
                    }
                    if leidos > 0 {
                        textoFallo += " Entraron "
                            + textoCantidad(leidos, "truco", "trucos")
                            + " de los demás."
                    }
                    aviso = textoFallo
                } else {
                    aviso = leidos > 0
                        ? textoCantidad(leidos, "truco importado",
                                            "trucos importados")
                            + (maestros > 0
                               ? ", " + textoCantidad(maestros,
                                                   "principal siempre activo",
                                                   "principales siempre activos")
                                + "."
                               : " con su interruptor.")
                            + (yaEstaban > 0
                               ? " \(yaEstaban) ya estaban y no se han duplicado."
                               : "")
                        : yaEstaban > 0
                            ? textoCantidad(yaEstaban, "truco ya estaba importado",
                                            "trucos ya estaban importados")
                                + ": no se han duplicado."
                            : "No se encontraron secciones [Nombre] ni "
                                + "{master} con código en ese archivo."
                }
                if omitidas > 0 {
                    aviso = (aviso ?? "")
                        + " " + textoCantidad(omitidas,
                                              "archivo",
                                              "archivos")
                        + (omitidas == 1
                           ? " de la selección no se ha procesado"
                           : " de la selección no se han procesado")
                        + " (máximo "
                        + "500 por vez); vuelve a elegirlos."
                }
            }
        }
        .alert("Mods y trucos", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
    }

    /// Los nombres guardados por la versión anterior entran como mods.
    private func migrarLegado() {
        guard let ajustes = tienda.ajustesDeJuego(id: juegoID)
        else { return }
        // r192 (06-4): wrappedValue.mods se releia (busca
        // el juego y copia ajustes) en guarda, reservas y
        // bucle, y al final se reasignaba aunque quedara
        // igual (tope lleno: publica y rearma guardado en
        // cada visita). Una lectura y asignacion solo si
        // cambia; misma migracion.
        let viejos = ajustes.wrappedValue.mods
        guard !viejos.isEmpty else { return }
        // Sin exigir la lista vacía: una migración parcial
        // (tope del estado) dejaba el resto en la lista
        // vieja para siempre, porque ya había mods y no
        // se volvía a migrar; y un mod ya añadido (o
        // migrado de un SINID) bloqueaba igual la
        // migración entera. Lo ya presente por nombre de
        // archivo no se duplica y sale de la lista vieja.
        // Clave APFS resumida (r238-06.6), la misma
        // que registrarMod: con la cadena exacta,
        // «Mod.zip» legado y «mod.zip» ya registrado
        // (o los dos en la lista vieja) migraban una
        // segunda fila apagada del mismo archivo.
        // Sigue acotada (r89): pasado 1.024 bytes se
        // resume por huella y dos iguales siguen
        // contando como el mismo.
        // Sin filtrar/copiar los mods del juego ni
        // calcular la clave dos veces por nombre
        // (r94): un nombre de megas se hasheaba en
        // contains y otra vez en insert.
        var presentes: Set<String> = []
        // r178 (06-2): reservaba los 10.000 mods y la lista
        // vieja entera aunque solo entren los de este juego
        // con nombre / los que no migran.
        presentes.reserveCapacity(
            min(tienda.superficie.mods.count, 1024))
        for mod in tienda.superficie.mods
        where mod.juegoID == juegoID {
            if let nombreArchivo = mod.nombreArchivo {
                presentes.insert(
                    ModKits.claveAPFSResumida(nombreArchivo))
            }
        }
        var quedan: [String] = []
        quedan.reserveCapacity(
            min(viejos.count, 1024)) // r178 (06-2)
        // r190 (06-2): cada append publicaba el estado
        // entero (hasta 10.000 renders al abrir la
        // pantalla); se recogen y entran de una vez, en
        // el mismo orden y con el mismo tope.
        var nuevos: [ModJuego] = []
        nuevos.reserveCapacity(
            min(viejos.count, 1024))
        var cuentaMods = tienda.superficie.mods.count
        for nombre in viejos {
            // r266 (06-4): nombre viejo vacio o
            // en blanco visible (solo espacios,
            // invisibles o U+2800/U+FFFC) es
            // ninguno, como al decodificar la
            // lista vieja (r260-08.2); migraba
            // una fila de mod en blanco sin
            // marcador. No queda en la lista
            // vieja: no hay nada que migrar.
            if ModKits.enBlancoVisible(
                ModsYTrucosAplicados
                    .nombreVisibleSeguro(nombre)) {
                continue
            }
            let clave = ModKits.claveAPFSResumida(nombre)
            if presentes.contains(clave) {
                continue
            }
            // Con el tope del estado: migrar más de 10.000
            // filas las enseñaba hoy y al reabrir se
            // perdían. Lo que no cabe se queda en la
            // lista vieja y entra en una visita posterior.
            guard cuentaMods < 10_000 else {
                quedan.append(nombre)
                continue
            }
            cuentaMods += 1
            presentes.insert(clave)
            // Apagado: el nombre viejo no trae marcador y
            // activado hacía fallar la sincronización
            // («sin marcador») y bloqueaba jugar hasta
            // apagarlo a mano, tras solo abrir esta
            // pantalla. Queda en la lista para quitarlo y
            // añadir el archivo de verdad.
            nuevos.append(ModJuego(
                juegoID: juegoID,
                // Solo se quita «.zip», como el nombre
                // sugerido del original: una carpeta
                // «Mi.Mod» se enseñaba «Mi» (r44).
                // r270 (06-4): «.zip» a secas
                // migraba con nombre vacio (fila
                // en blanco hasta reabrir, cuando
                // el saneado pone «Mod»).
                nombre: {
                    let elegido = ModsYTrucosAplicados
                        .nombreElegido(nombre)
                    return ModKits.enBlancoVisible(
                        ModsYTrucosAplicados
                            .nombreVisibleSeguro(elegido))
                        ? "Mod" : elegido
                }(),
                tipo: Self.tipo(deNombre: nombre),
                activado: false,
                nombreArchivo: nombre))
        }
        if !nuevos.isEmpty {
            tienda.superficie.mods.append(contentsOf: nuevos)
        }
        if quedan != viejos { // r192 (06-4)
            ajustes.wrappedValue.mods = quedan
        }
    }

    static func tipo(deNombre nombre: String) -> String {
        // Plegado acotado (r89): un nombre guardado
        // de megas de la lista vieja se plegaba
        // entero en cada migración para buscar
        // romfs/exefs; un nombre de archivo real
        // ocupa ≤255 bytes y no cambia. El sufijo
        // se mira por bytes sobre el entero.
        let bajo = ModKits.plegadoAPFS(
            textoAcotado(nombre, maximo: 4096))
        // r162 (06-4): dos contains recorrían el nombre
        // plegado entero; una pasada por grafemas r/e con
        // la misma prioridad (romfs manda esté donde
        // esté, exefs solo si no hay romfs).
        var hayExefs = false
        var restoBajo = bajo[...]
        while let i = restoBajo.firstIndex(where: {
            $0 == "r" || $0 == "e"
        }) {
            let cola = restoBajo[i...]
            if cola.hasPrefix("romfs") { return "romfs" }
            if cola.hasPrefix("exefs") { hayExefs = true }
            restoBajo = restoBajo[
                restoBajo.index(after: i)...]
        }
        if hayExefs { return "exefs" }
        // r152 (06-8): utf8.count de un nombre guardado de
        // megas se contaba por sufijo (cinco pasadas).
        let nombreCorto = nombre.utf8.prefix(4097).count <= 4096 // r165 (06-5)
        // r185 (06-5): array de tuplas construido por llamada;
        // cadena en el mismo orden, mismo tipo.
        func casa(_ sufijo: String) -> Bool {
            nombreCorto
                ? bajo.hasSuffix(sufijo)
                : ModsYTrucosAplicados.tieneSufijoASCII(
                    nombre, sufijo)
        }
        if casa(".pchtxt") { return ".pchtxt" }
        if casa(".ips") { return "IPS" }
        if casa(".mncf") { return ".mncf" }
        if casa(".zip") { return "zip" }
        if casa(".txt") { return "Trucos" }
        return "Carpeta"
    }

    private func detalleMod(_ mod: ModJuego) -> String {
        // r120 (05-10): tipo/disposicion/kit come from a stored
        // record whose decode bounds none of them; whole, with
        // controls, in the row, as copia.origen was (r119).
        // r184 (06-2): array de partes + joined por fila
        // en cada render; directo con reserva, mismo texto.
        var salida = textoSeguroAcotado(mod.tipo, maximo: 128)
        // r189 (06-8): reserva de 384 por fila y render
        // tambien sin disposicion/kit/avisos que anadir;
        // solo cuando algo se va a pegar, mismo texto.
        if mod.disposicion != nil || mod.kitPort != nil
            || mod.tocaCodigo || mod.bookmark == nil {
            salida.reserveCapacity(384)
        }
        if let disposicion = mod.disposicion {
            salida += " · "
            salida += textoSeguroAcotado(disposicion, maximo: 128)
        }
        if let kit = mod.kitPort {
            salida += " · kit de mods "
            salida += textoSeguroAcotado(kit, maximo: 128)
            if let version = mod.kitVersion {
                salida += " "
                salida += textoSeguroAcotado(version, maximo: 128)
            }
        }
        if mod.tocaCodigo {
            salida += " · toca código: necesita construcción con mods"
        }
        if mod.bookmark == nil {
            salida += " · sin archivo (de la lista vieja): "
                + "quítalo y añádelo otra vez"
        }
        return salida
    }

    private func textoEstadoCatalogo(_ estado: String) -> String {
        switch estado {
        case "works": return "funciona"
        case "broken": return "no funciona"
        case "port": return "funciona convertido con su kit de mods"
        case "build": return "funciona con construcción con mods"
        default: return "sin probar"
        }
    }

    private func refrescarCatalogo(para visible: String? = nil) {
        let juego = visible ?? juegoID
        // Hex16 o nada (r91), como en la sección
        // de kits: entrada y kit son hex16.
        let tituloJuego: String? = juego.utf8.prefix(17).count == 16 // r165 (06-5)
            ? mayusculasASCII(juego) : nil
        // Solo este título (r95): se construía
        // el catálogo entero para filtrarlo.
        // Sin título hex16, vacío, como el
        // filtro de antes.
        // r192 (06-6): los cuatro @State se asignaban en
        // cada refresco (al aparecer y tras kits) aunque
        // nada cambiara, re-renderizando el formulario;
        // solo si difieren, mismo catalogo.
        let entradasNuevas = tituloJuego.flatMap { titulo in
            libroKits.map {
                ModKits.catalogo(de: $0, titulo: titulo)
            }
        } ?? []
        let entradasCambian = entradasNuevas != entradasCatalogo
        if entradasCambian {
            entradasCatalogo = entradasNuevas
        }
        // r194 (06-8): las URL se reconstruian y comparaban
        // en cada refresco aunque las entradas fueran las
        // mismas (de ellas salen, deterministas).
        if entradasCambian
            || urlsCatalogo.count != entradasNuevas.count {
        let urlsNuevas = entradasNuevas.map { entrada in
            guard let url = entrada.paginaDescarga
                    .flatMap({ URL(string: $0) }),
                  url.scheme == "https" || url.scheme == "http",
                  let host = url.host else { return nil }
            return (url, host)
        }
        let urlsIguales = urlsNuevas.count == urlsCatalogo.count
            && zip(urlsNuevas, urlsCatalogo).allSatisfy {
                $0?.url == $1?.url && $0?.host == $1?.host
            }
        if !urlsIguales { urlsCatalogo = urlsNuevas }
        }
        // r152 (06-9): filter+filter+map sobre el libro
        // entero en cada refresco; una pasada, mismos kits
        // en el mismo orden y mismo conjunto.
        var deEste: [ModKits.Kit] = []
        var aqui: Set<String> = []
        // r190 (06-9): sin titulo hex16 ningun kit puede
        // casar y se recorria el libro entero igual en
        // cada refresco; mismo catalogo vacio.
        let kitsLibro: [ModKits.Kit] = tituloJuego == nil
            ? [] : libroKits?.kits ?? []
        // r183 (06-9): sin reserva reasignaban/rehaseaban
        // por refresco del catálogo; acotada, mismo orden.
        deEste.reserveCapacity(min(kitsLibro.count, 1024))
        aqui.reserveCapacity(min(kitsLibro.count, 1024))
        for kit in kitsLibro
        where kit.titleID == tituloJuego {
            deEste.append(kit)
            if ModKits.estaAqui(kit) {
                aqui.insert(kit.sha256)
            }
        }
        if deEste != kitsDeEsteJuego { kitsDeEsteJuego = deEste }
        if aqui != kitsAqui { kitsAqui = aqui }
    }

    private func comprobarKits() {
        if !comprobandoKits { comprobandoKits = true } // r195 (06-10)
        focoKitsMods = "comprobando-kits-mods" // r264-08.5
        let juego = juegoID
        // r205 (05-4): Task a secas reanudaba fuera
        // del principal tras el await y asignaba los
        // @State del catalogo/aviso ahi.
        Task { @MainActor in
            var texto: String
            do {
                libroKits = try await ModKits.actualizar()
                texto = "Lista de kits de mods comprobada y verificada."
            } catch let error as ModKits.ErrorKits {
                texto = error.texto
                // r252 (05-1): actualizar puede fallar a
                // medias con la lista nueva ya guardada y
                // la poda hecha (kits fallidos/pendientes):
                // sin releer el libro, el catálogo seguía
                // enseñando la lista anterior hasta salir
                // y reentrar. El de disco manda, haya o no
                // llegado la nueva.
                libroKits = ModKits.libroGuardado()
            } catch {
                texto = "No se pudo comprobar: \(motivoErrorArchivo(error))"
                libroKits = ModKits.libroGuardado() // r252 (05-1)
            }
            // El libro es global y vale para el juego que
            // se vea ahora; el aviso solo si sigue siendo
            // este, y el catálogo se refresca para el
            // visible, no para el que lanzó la tarea.
            if juegoVisibleID == juego { aviso = texto }
            // Foco de vuelta al botón tras el
            // aviso (r264-08.5).
            focoKitsMods = "comprobar-kits-mods"
            refrescarCatalogo(para: juegoVisibleID ?? juego)
            // r194 (06-10): sin reasignar el mismo valor.
            if comprobandoKits != ModKits.actualizandoAhora {
                comprobandoKits = ModKits.actualizandoAhora
            }
        }
    }

    private func importarKit(_ url: URL) {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        guard let datos = url.datosSiNoPasaDe(ModKits.maxKit)
        else {
            aviso = "Ese archivo no se pudo leer o es demasiado grande "
                + "para un kit de mods."
            return
        }
        do {
            let kit = try ModKits.importarArchivo(datos)
            refrescarCatalogo()
            aviso = "Kit de mods \(kit.port) \(kit.version) guardado y "
                + "comprobado contra la lista firmada."
        } catch let error as ModKits.ErrorKits {
            aviso = error.texto
        } catch {
            aviso = "No se guardó el kit: \(motivoErrorArchivo(error))"
        }
    }

    /// Nombres de un mod elegido: de un zip por su directorio
    /// central (sin descomprimir) o enumerando la carpeta.
    private func nombresDelMod(_ url: URL) -> [String] {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        var esCarpeta: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path,
                                          isDirectory: &esCarpeta),
           esCarpeta.boolValue {
            var lecturaIncompleta = false
            guard let enumerador = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [
                    .isSymbolicLinkKey, .isRegularFileKey,
                    .isDirectoryKey],
                errorHandler: { _, _ in
                    lecturaIncompleta = true
                    return false
                }) else { return [] }
            var nombres: [String] = []
            nombres.reserveCapacity(1024) // r180 (06-10)
            var bytesNombres = 0
            // r156 (06-1): url.path y su utf8.count se
            // reconstruían por hijo (hasta 200.000), gemelo
            // del corteFirma de la firma; una vez.
            let rutaNombres = url.path // r162 (06-5)
            let corteNombres = rutaNombres.utf8.count
                + (rutaNombres.utf8.last == 47 ? 0 : 1)
            while let hijo = enumerador.nextObject() as? URL {
                // Enlace/especial dentro (r106, 05-8): se
                // registraba como mod válido y solo
                // fallaba al escenificar, bloqueando el
                // arranque; lista vacía y no entra.
                let valoresHijo = try? hijo.resourceValues(
                    forKeys: [.isSymbolicLinkKey,
                              .isRegularFileKey,
                              .isDirectoryKey])
                guard valoresHijo?.isSymbolicLink != true,
                      valoresHijo?.isRegularFile == true
                          || valoresHijo?.isDirectory == true
                else { return [] }
                let relativo = String(decoding:
                    hijo.path.utf8.dropFirst(corteNombres),
                    as: UTF8.self) // r148 (06-7)
                // r168 (06-8): utf8.count recorría el
                // relativo entero por hijo (200.000)
                // para la suma con tope; prefijo hasta
                // pasar el tope, mismo veredicto.
                bytesNombres += relativo.utf8.prefix(
                    (32 << 20) - bytesNombres + 1).count
                if bytesNombres > 32 << 20 { return [] }
                nombres.append(relativo)
                // Truncada no vale: con la lista a medias la
                // disposición y el kit se detectaban sobre
                // una parte del mod y se anunciaban como si
                // fueran del mod entero (escenificar luego
                // lo rechaza por demasiados archivos).
                if nombres.count > 200_000 { return [] }
            }
            // Ilegible a medias tampoco vale, por lo mismo.
            if lecturaIncompleta { return [] }
            return nombres
        }
        // Solo el directorio central, por seek: cargar el
        // zip entero (512 MiB y otra copia) solo para
        // listar nombres mataba la app por memoria al
        // importar un mod grande.
        if ModsYTrucosAplicados.esExtensionZip(url) {
            // Ilegible o pasado de topes: lista vacía, que
            // registrarMod anuncia como tal; fingir el
            // nombre del zip como único archivo lo
            // rechazaba por «no trae romfs».
            return ModKits.nombresEnZip(url: url) ?? []
        }
        return [url.lastPathComponent]
    }


    /// El contenido (≤1 MiB por archivo) de los nombres
    /// canónicos pedidos de un mod elegido, para la
    /// puerta de contenido al registrar: de la carpeta
    /// por su ruta relativa (sin seguir enlaces: al
    /// escenificar se rechazan, y leer a través de uno
    /// miraba un archivo de fuera de la carpeta
    /// elegida), del zip por su directorio central sin
    /// descomprimirlo entero, o del archivo suelto.
    /// Lo que no se puede leer no viene: no dice nada,
    /// como en el original.
    private func contenidoDelMod(
        _ url: URL, nombres: [String],
        canonicos: [String]? = nil,
        pedidos: [String],
        indicePorCanonico: [String: [Int]]? = nil)
        -> (contenidos: [String: [Data]], incompleto: Bool) {
        guard !pedidos.isEmpty else { return ([:], false) }
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Todos los nombres crudos de cada canónico, sin
        // repetir el mismo: «EXEFS/main.npdm» y
        // «exefs/main.npdm» canonicalizan igual y la
        // puerta tiene que juzgar los dos, no el último.
        var crudosPorCanonico: [String: [String]] = [:]
        // r148 (06-3): se construía para los 200.000 nombres
        // aunque pedidos fuera un puñado; solo entran los
        // pedidos, mismo resultado.
        let pedidosSet = Set(pedidos)
        // r178 (06-10): dos diccionarios reservaban los
        // 4.096 pedidos aunque solo entren los presentes.
        crudosPorCanonico.reserveCapacity(
            min(pedidosSet.count, 1024))
        // r174 (06-7): la clave de vistos concatenaba
        // canónico y nombre (copia y hash de ambos)
        // por variante pedida; conjunto por canónico,
        // misma deduplicación.
        var vistos: [String: Set<String>] = [:]
        vistos.reserveCapacity(
            min(pedidosSet.count, 1024)) // r178 (06-10)
        // r182 (06-2): con indice canonico -> posiciones
        // (construido una vez por el cierre de registro) no
        // se reescanean los hasta 200.000 nombres por lote;
        // sin el, la pasada de siempre. Mismos crudos y
        // mismo orden (posiciones ascendentes).
        if let indicePorCanonico {
            for pedido in pedidosSet {
                for indice in indicePorCanonico[pedido] ?? [] {
                    let nombre = nombres[indice]
                    if vistos[pedido, default: []]
                        .insert(nombre).inserted {
                        crudosPorCanonico[pedido, default: []]
                            .append(nombre)
                    }
                }
            }
        } else {
            for (indice, nombre) in nombres.enumerated() {
                let canonico = canonicos?[indice]
                    ?? ModKits.nombreCanonicoMod(
                        nombre.contains("\\")
                            ? nombre.replacingOccurrences(
                                of: "\\", with: "/")
                            : nombre)
                guard pedidosSet.contains(canonico)
                else { continue }
                // Conjunto, no contains sobre la lista: miles
                // de variantes de caja del mismo canónico
                // hacían la búsqueda cuadrática al registrar.
                if vistos[canonico, default: []]
                    .insert(nombre).inserted { // r174 (06-7)
                    crudosPorCanonico[canonico, default: []]
                        .append(nombre)
                }
            }
        }
        var esCarpeta: ObjCBool = false
        let esDirectorio = FileManager.default.fileExists(
            atPath: url.path, isDirectory: &esCarpeta)
            && esCarpeta.boolValue
        if esDirectorio {
            var salida: [String: [Data]] = [:]
            salida.reserveCapacity(
                min(pedidos.count, 1024)) // r180 (06-7)
            var bytesSalida = 0
            var incompleto = false
            // r148 (06-1): gemelo de datosEnZip (r147 08-1) en
            // la rama carpeta: el presupuesto cobraba bytes,
            // no pedidas; variantes de 0/1 bytes del mismo
            // canónico hacían cientos de miles de stats y
            // lecturas sin acercarse al tope. Mismo tope de
            // pedidas intentadas que en zip, incompleto al
            // pasarlo para que la puerta no dé por juzgado lo
            // no leído.
            var pedidas = 0
            pedidosLoop: for pedido in pedidos {
                for crudo in crudosPorCanonico[pedido] ?? [] {
                    pedidas += 1
                    if pedidas > 8192 {
                        incompleto = true
                        break pedidosLoop
                    }
                    // Solo «/» separa en la carpeta
                    // enumerada: una barra invertida es
                    // parte del nombre del archivo en APFS
                    // («exefs\\main.npdm» suelto), y partir
                    // por ella buscaba una subcarpeta que
                    // no existe y la puerta no leía ese
                    // npdm.
                    // r157 (06-10): map(String.init)
                    // copiaba cada componente antes del
                    // juicio «..»/«.»; trozos y copia solo
                    // al construir el destino.
                    let partes = crudo.split(separator: "/")
                    // r164 (06-8): contains dos veces
                    // recorría los componentes por pedida.
                    guard !partes.isEmpty,
                          !partes.contains(where: {
                              $0 == ".." || $0 == "."
                          }) else { continue }
                    var destino = url
                    var enlace = false
                    for parte in partes {
                        destino.appendPathComponent(
                            String(parte)) // r157 (06-10)
                        if PartidasJuegoView.esEnlace(destino) {
                            enlace = true
                            break
                        }
                    }
                    guard !enlace else { continue }
                    // Mismo tope total que en zip: una
                    // carpeta con miles de variantes del
                    // mismo nombre canónico no se carga
                    // entera en memoria al registrar. El
                    // tamaño manda antes de leer: leer
                    // primero y descartar después repetía
                    // la lectura de 1 MiB por variante que
                    // ya no cabía (gemelo de datosEnZip,
                    // r62). La guarda de abajo queda para
                    // lo que crezca entre mirar y leer.
                    let tamanoVariante = (try? destino
                        .resourceValues(
                            forKeys: [.fileSizeKey]))?.fileSize
                    // Pedida que pasa del tope
                    // (r108, 05-9, gemelo de
                    // escenificar): incompleto, no
                    // saltada como si no existiera.
                    if let tamanoVariante,
                       tamanoVariante > 1 << 20 {
                        incompleto = true
                        continue
                    }
                    if let tamanoVariante,
                       tamanoVariante <= 1 << 20,
                       bytesSalida + tamanoVariante
                           > 64 << 20 {
                        incompleto = true
                        continue
                    }
                    guard let datos = destino
                              .datosSiNoPasaDe(1 << 20)
                    else {
                        if tamanoVariante != nil {
                            incompleto = true
                        }
                        continue
                    }
                    guard bytesSalida + datos.count
                            <= 64 << 20
                    else {
                        incompleto = true
                        continue
                    }
                    bytesSalida += datos.count
                    salida[pedido, default: []].append(datos)
                }
            }
            return (salida, incompleto)
        }
        if ModsYTrucosAplicados.esExtensionZip(url) {
            var crudos: Set<String> = []
            var canonicoPorCrudo: [String: String] = [:]
            // r138 (06-5): total de crudos de los pedidos.
            let totalCrudos = pedidos.reduce(0) {
                $0 + (crudosPorCanonico[$1]?.count ?? 0)
            }
            // r179 (06-6): ambas reservaban todas las
            // variantes (hasta 200.000) aunque crudos sea
            // el conjunto distinto y canonico su subconjunto.
            crudos.reserveCapacity(min(totalCrudos, 8192))
            canonicoPorCrudo.reserveCapacity(min(totalCrudos, 8192))
            for pedido in pedidos {
                for crudo in crudosPorCanonico[pedido] ?? [] {
                    crudos.insert(crudo)
                    canonicoPorCrudo[crudo] = pedido
                }
            }
            let leidos = ModKits.datosEnZip(
                url: url, nombres: crudos, maximo: 1 << 20)
            var salida: [String: [Data]] = [:]
            salida.reserveCapacity(
                min(pedidos.count, 1024)) // r180 (06-7)
            for (crudo, variantes) in leidos.datos {
                if let canonico = canonicoPorCrudo[crudo] {
                    salida[canonico, default: []]
                        .append(contentsOf: variantes)
                }
            }
            return (salida, leidos.incompleto)
        }
        // Archivo suelto: solo él mismo, sin enlace.
        // r176 (06-10): contains lineal sobre hasta
        // 4.096 pedidos y lastPathComponent dos veces,
        // con pedidosSet ya construido; mismo veredicto.
        let nombreArchivoURL = url.lastPathComponent
        guard pedidosSet.contains(nombreArchivoURL),
              !PartidasJuegoView.esEnlace(url)
        else { return ([:], false) }
        guard let datos = url.datosSiNoPasaDe(1 << 20)
        else { return ([:], true) }   // existe y pasa del tope (r108, 05-9)
        return ([nombreArchivoURL: [datos]], false)
    }

    private func registrarMod(
        _ url: URL,
        clavesPresentes: inout Set<String>?,
        builds: (builds: [String], modulos: [String],
                 firma: String),
        nuevos: inout [ModJuego],
        cuentaMods: inout Int) -> String? { // r191 (06-4/5), r192 (06-2)
        // r122 (06-2): los avisos de abajo usan
        // nombreSeguro y no estaba definido en ninguna
        // parte de la vista; no compilaba.
        // r167 (06-10): lastPathComponent se pedía
        // cuatro veces al registrar.
        let nombreElegidoURL = url.lastPathComponent
        let nombreSeguro = textoSeguroAcotado(
            nombreElegidoURL, maximo: 128)
        guard cuentaMods < 10_000 else {
            return "Ya hay 10.000 mods guardados, el tope "
                + "del estado: quita alguno antes de añadir "
                + "«\(nombreSeguro)»."
        }
        // Por clave APFS (r105, 05-9): «Mod.zip» y
        // «mod.zip» son el mismo archivo y entraban dos
        // veces, escenificando la misma fuente dos veces.
        // r147 (06-5): la clave del archivo elegido se
        // plegaba por cada mod guardado del juego.
        let claveElegido = ModKits.claveAPFSResumida(
            nombreElegidoURL) // r167 (06-10)
        // r174 (06-10): claveAPFSResumida hasheaba
        // entero un nombreArchivo guardado de megas
        // por mod del juego (hasta 10.000) al
        // registrar; pasado 1.024 su clave es la forma
        // «sha256:<64 hex>» y solo puede casar con una
        // clave elegida de esa forma (la corta va
        // prefijada «c:» desde r245, 06-5, y un nombre
        // literal «sha256:…» ya no finge ser huella),
        // mismo veredicto.
        let claveElegidoEsHuella = claveElegido.hasPrefix("sha256:")
            && claveElegido.utf8.prefix(72).count == 71
        let yaPresente = clavesPresentes?.contains(claveElegido)
            ?? tienda.superficie.mods.contains(where: { mod in
            guard mod.juegoID == juegoID,
                  let nombreArchivo = mod.nombreArchivo
            else { return false }
            // r182 (06-9): igualdad exacta primero y, si
            // ambos son ASCII (el plegado solo baja A-Z y
            // conserva el largo), largo distinto no casa
            // sin plegar. Mismo veredicto de duplicado.
            if nombreArchivo == nombreElegidoURL {
                return true
            }
            guard claveElegidoEsHuella
                    || nombreArchivo.utf8.prefix(1025).count
                        <= 1024
            else { return false }
            if !claveElegidoEsHuella,
               nombreArchivo.utf8.count
                    != nombreElegidoURL.utf8.count,
               nombreArchivo.utf8.allSatisfy({ $0 < 0x80 }),
               nombreElegidoURL.utf8.allSatisfy({ $0 < 0x80 }) {
                return false
            }
            return ModKits.claveAPFSResumida(nombreArchivo)
                == claveElegido
            })
        if yaPresente {
            return "Ya hay un mod de «\(nombreSeguro)» en "
                + "este juego: no se ha añadido otra vez. Si es "
                + "otra versión con el mismo nombre de archivo, "
                + "quita primero el de la lista."
        }
        // La raíz elegida como enlace (r106, 05-8):
        // escenificar lo rechaza; registrarlo dejaba un
        // mod activado que bloqueaba jugar.
        guard !PartidasJuegoView.esEnlace(url) else {
            return "«\(nombreSeguro)» es un enlace "
                + "simbólico, no el mod: elige la carpeta o "
                + "archivo de verdad. No se ha añadido."
        }
        let nombres = nombresDelMod(url)
        // Zip con «..»: el original lo rechaza entero al
        // extraerlo (extractZip); registrarlo aquí lo
        // anunciaba como mod y solo fallaba (o no, si la
        // entrada caía fuera de la disposición) al
        // escenificar. Solo zip: en una carpeta elegida
        // «..» no puede ser un componente enumerado y
        // una barra invertida es parte del nombre.
        var esCarpetaZip: ObjCBool = false
        if ModsYTrucosAplicados.esExtensionZip(url),
           !(FileManager.default.fileExists(
               atPath: url.path, isDirectory: &esCarpetaZip)
             && esCarpetaZip.boolValue),
           nombres.contains(where: { nombre in
               ModsYTrucosAplicados
                   .tieneComponentePuntoPunto(nombre) // r148 (06-6)
           }) {
            return "«\(nombreSeguro)» trae una ruta "
                + "insegura («..») en el zip: no se ha añadido."
        }
        let canonicos = ModKits.canonicosMod(nombres)
        let disposicion = ModKits.disposicion(
            nombres: nombres, titleID: juegoID,
            nombreElegido: ModsYTrucosAplicados.nombreElegido(
                nombreElegidoURL), // r167 (06-10)
            canonicos: canonicos)
        if let otro = disposicion?.otroJuego {
            return "Ese mod es para otro juego (title ID \(otro)), no "
                + "para este. No se ha añadido."
        }
        if let rechazo = disposicion?.rechazo {
            return "«\(nombreSeguro)» " + rechazo
                + ". No se ha añadido."
        }
        // Sin disposición reconocida no entra, como
        // ModImporter: entraba activado igual, la
        // sincronización fallaba («sin disposición») y
        // jugar quedaba bloqueado por un archivo que ni
        // es un mod de este juego (un zip ilegible, una
        // carpeta de solo notas, un .txt de trucos).
        guard let disposicion else {
            // Lista de nombres vacía: no es que no traiga
            // romfs, es que no se pudo ni listar (zip
            // ilegible o más de 200.000 archivos); decir
            // «elige su zip» a quien ya eligió el zip no
            // le deja recuperarse.
            return nombres.isEmpty
                ? "«\(nombreSeguro)» no se pudo "
                    + "listar (zip ilegible o más de 200.000 "
                    + "archivos): no se ha añadido. "
                    + "Descomprímelo y elige su carpeta, o "
                    + "reparte el mod en carpetas más "
                    + "pequeñas."
                : "«\(nombreSeguro)» no trae romfs, "
                    + "exefs, trucos ni parches reconocibles "
                    + "para este juego: no se ha añadido. "
                    + "Elige la carpeta del mod (con "
                    + "romfs/exefs dentro), su zip "
                    + "Atmosphère/Yuzu/Ryujinx, o importa "
                    + "los trucos desde «Importar trucos»."
        }
        // Un mod con kit lo convierte su receta: el
        // original no le juzga los 32 bits ni los
        // parches por build (solo sin port), pero sí el
        // main.npdm de otro juego, que mira antes de
        // buscar el port.
        let conKit = ModKits.modConKit(titleID: juegoID,
                                       nombres: nombres)
        // La puerta de contenido de ModImporter leyendo
        // el mod al registrarlo: main.npdm de otro
        // juego o de 32 bits y parches de otro build
        // (.ips/.ips32 por el nombre, .pchtxt por su
        // «@nsobid-» dentro). Sin leer el contenido, un
        // mod de otro juego en carpeta propia/Yuzu
        // entraba y su romfs se aplicaba a este, y uno
        // de otra versión solo con .pchtxt se
        // escenificaba como si fuera de esta.
        // r182 (06-2): indice canonico -> posiciones una
        // vez, perezoso: solo si la puerta pide un lote
        // grande o un segundo lote (sin npdm ni parches no
        // se construye). Reusado entre llamadas de leer.
        var indiceRegistro: [String: [Int]]?
        var lotesRegistro = 0
        func indiceCanonicoRegistro(
            pedidos: [String]) -> [String: [Int]]? {
            if let indiceRegistro { return indiceRegistro }
            lotesRegistro += 1
            guard pedidos.count > 64 || lotesRegistro >= 2
            else { return nil }
            var indice: [String: [Int]] = [:]
            indice.reserveCapacity(min(nombres.count, 8192))
            for (posicion, canonico) in canonicos.enumerated() {
                indice[canonico, default: []].append(posicion)
            }
            indiceRegistro = indice
            return indice
        }
        // r191 (06-5): builds del lote, no por archivo.
        if let rechazo = ModsYTrucosAplicados
            .rechazoContenidoMod(
                nombres: nombres, canonicos: canonicos,
                disposicion: disposicion,
                juegoID: juegoID, conKit: conKit != nil,
                buildsModulos: builds.modulos,
                buildPrincipal: builds.builds.first,
                leer: { pedidos in
                    contenidoDelMod(
                        url, nombres: nombres,
                        canonicos: canonicos,
                        pedidos: pedidos,
                        indicePorCanonico:
                            indiceCanonicoRegistro(
                                pedidos: pedidos))
                }) {
            return "Ese mod " + rechazo
                + ". No se ha añadido."
        }
        // Sin marcador no entra: entraba activado igual,
        // la sincronización fallaba («sin marcador») y
        // jugar quedaba bloqueado por un mod que ni se
        // puede escenificar, como el legado sin marcador
        // que migrarLegado deja apagado a propósito.
        guard let marcador = tienda.bookmark(de: url) else {
            return "«\(nombreSeguro)» no se pudo "
                + "guardar como mod (sin marcador del archivo "
                + "elegido): no se ha añadido. Elige el "
                + "archivo otra vez."
        }
        // r162 (06-7): lastPathComponent tres veces para
        // el mismo nombre al registrar; una.
        // r192 (06-5): ya estaba en nombreElegidoURL.
        let nombreArchivoMod = nombreElegidoURL
        var mod = ModJuego(
            juegoID: juegoID,
            // Solo se quita «.zip», como el nombre
            // sugerido del original: una carpeta
            // «Mi.Mod» se enseñaba «Mi» (r44).
            // r270 (06-4): idem al registrar:
            // «.zip» a secas entraba con nombre
            // vacio y la fila salia en blanco
            // hasta reabrir (saneado: «Mod»).
            nombre: {
                let elegido = ModsYTrucosAplicados
                    .nombreVisibleSeguro(
                        ModsYTrucosAplicados
                            .nombreElegido(
                                nombreArchivoMod))
                return ModKits.enBlancoVisible(elegido)
                    ? "Mod" : elegido
            }(),
            tipo: Self.tipo(deNombre: nombreArchivoMod),
            nombreArchivo: nombreArchivoMod,
            bookmark: marcador)
        mod.disposicion = disposicion.resumen
        if disposicion.tocaCodigo, mod.tipo == "Carpeta" {
            mod.tipo = "exefs"
        }
        var avisoKit: String? // r192 (06-2)
        if let conKit {
            mod.kitPort = conKit.port
            // r270 (06-4): un nombre de kit en
            // blanco visible pisaba el del
            // archivo y la fila salia en blanco
            // hasta reabrir; manda el anterior.
            let nombreKit = ModsYTrucosAplicados
                .nombreVisibleSeguro(conKit.nombre)
            if !ModKits.enBlancoVisible(nombreKit) {
                mod.nombre = nombreKit
            }
            if let libroKits,
               let kit = ModKits.masNuevo(titleID: juegoID,
                                          port: conKit.port,
                                          en: libroKits) {
                mod.kitVersion = kit.version
                avisoKit = "«\(conKit.nombre)» tiene kit de mods "
                    + "\(kit.version)"
                    + (ModKits.estaAqui(kit)
                       ? ", que ya está en este iPhone."
                       : kitsPermitidos
                           ? "; se descarga al comprobar los kits de mods."
                           : ". Permite las descargas de kits de mods o usa "
                             + "un archivo de kit.")
                    + " Su receta aún no se aplica en iOS: el "
                    + "mod se escenifica sin convertir."
            }
        }
        nuevos.append(mod) // r191 (06-5)
        cuentaMods += 1
        clavesPresentes?.insert(claveElegido)
        return avisoKit // r192 (06-2)
    }

    // MARK: Trucos (Cheats.java / hle_cheats.c del original)

    /// Marca de master en el código guardado: TrucoJuego no tiene
    /// campo para ello y el modelo no se toca; la primera línea
    /// «{master}» no es código hex y el motor la ignoraría como
    /// prosa, pero al escribir el archivo fusionado se convierte en
    /// la cabecera {Nombre} de verdad y no viaja.
    private static let marcaMaster = "{master}"

    private func esMaster(_ truco: TrucoJuego) -> Bool {
        // BOM inicial como en ModsYTrucosAplicados: sin
        // quitarlo la fila no decía «principal» y la clave
        // de «ya estaba» no casaba con el reimportado.
        // Sin copiar el código entero por el BOM (r87).
        guard let codigo = truco.codigo else { return false }
        // r143 (06-1): como en ModsYTrucosAplicados, la
        // marca solo vale en su línea («{master}» y salto
        // o fin); «{master}foo» no es un master.
        var resto = codigo[...]
        if resto.hasPrefix("\u{FEFF}") {
            resto = resto.dropFirst()
        }
        guard resto.hasPrefix(Self.marcaMaster) else {
            return false
        }
        resto = resto.dropFirst(8) // r185 (06-9)
        return resto.isEmpty || resto.hasPrefix("\n")
            || resto.hasPrefix("\r")
    }

    private func codigoSinMarca(_ truco: TrucoJuego) -> String {
        guard let crudo = truco.codigo else { return "" }
        var codigo = crudo[...]
        let teniaBOM = codigo.hasPrefix("\u{FEFF}")
        if teniaBOM { codigo = codigo.dropFirst() }
        // r185 (06-4): array literal y marca+salto (tres
        // concatenaciones) por llamada, tambien sin marca;
        // como la gemela estatica, mismo codigo sin marca.
        if codigo.hasPrefix(Self.marcaMaster) {
            let resto = codigo.dropFirst(8) // r185 (06-9)
            if resto.hasPrefix("\r\n") {
                return String(resto.dropFirst(2))
            }
            if resto.hasPrefix("\n") || resto.hasPrefix("\r") {
                return String(resto.dropFirst())
            }
        }
        if codigo == Self.marcaMaster[...] { return "" }
        return teniaBOM ? String(codigo) : crudo
    }

    /// Lee un archivo de trucos como el original: tope de 256 KiB
    /// (Cheats.MAX_FILE), [Nombre] con interruptor, {Nombre} master
    /// siempre activo, duplicados como «Nombre #2», «#3»… (la clave
    /// del motor), etiquetas sin código y marcadores de sección de
    /// EdiZon fuera. Solo entran líneas de código (palabras hex de
    /// 8 dígitos); la prosa se queda fuera, como en la fusión.
    /// Índice de trucos ya en la lista para importar un
    /// lote sin reconstruirlo por archivo. La clave de
    /// «ya estaba» lleva la huella del código, no el
    /// código: con miles de trucos, el diccionario
    /// guardaba otra copia entera de todos sus códigos.
    private final class IndiceTrucosImportar {
        var nombres: Set<String> = []
        var previos: [String: Int] = [:]
        var siguienteSufijo: [String: Int] = [:]
    }

    /// «Foo #2» -> «Foo» si el sufijo es el que pone la
    /// importación al chocar el nombre; nil si no lo lleva.
    private static func baseSinSufijo(_ nombre: String) -> String? {
        // « #[0-9]+\z» desde el final, sin regex ni
        // copia (r93): se compilaba por truco al
        // construir el índice de importación
        // (10.000). Mismo veredicto: n entero >= 2
        // (con ceros a la izquierda como Int, y
        // desbordado = nil).
        var resto = nombre.utf8[...]
        var digitos = 0
        while let b = resto.last, (48...57).contains(b) {
            digitos += 1
            resto = resto.dropLast()
        }
        // r169 (06-9): el peso de cada dígito se recalculaba
        // desde 1 (cuadrático en un nombre artesanal de
        // dígitos, hasta 1.024 al indexar); de izquierda a
        // derecha con la misma guarda de desbordamiento,
        // mismo valor y mismo nil si desborda.
        var valor = 0
        // Con 20+ dígitos el peso de la vía anterior ya
        // desbordaba aunque fueran ceros: mismo nil.
        var desborda = digitos >= 20
        for b in nombre.utf8.suffix(digitos) where !desborda {
            let d = Int(b - 48)
            if valor > (Int.max - d) / 10 {
                desborda = true
                break
            }
            valor = valor * 10 + d
        }
        guard digitos >= 1, !desborda, valor >= 2,
              resto.count >= 2,
              resto.last == 35,
              resto.dropLast().last == 32
        else { return nil }
        // La base puede llevar no-ASCII: se corta por
        // el espacio, que es frontera de escalar.
        let base = String(nombre[..<resto.dropLast()
            .dropLast().endIndex])
        return base.isEmpty ? nil : base
    }

    private func clavePrevio(nombre: String, archivo: String,
                             codigo: String) -> String {
        clavePrevio(nombre: nombre, archivo: archivo,
                    huella: huellaSHA256Hex(codigo))
    }

    // r142 (06-5): la huella ya calculada entra tal
    // cual; con base « #n» se limpiaba el código y
    // se hasheaba (hasta 256 KiB) dos veces por truco.
    private func clavePrevio(nombre: String, archivo: String,
                             huella: String) -> String {
        // Con longitudes, como cubre (r62): un nombre o
        // archivo guardado con el propio separador
        // desplazaba los campos y reimportar contaba
        // como «ya estaba» (o cambiaba a master) el
        // truco de otra fila con el mismo código (r63).
        // r163 (06-9): map+joined copiaba nombre y
        // archivo por truco al indexar; una cadena con
        // reserva, mismos bytes.
        // r165 (06-8): nombre/archivo/huella se
        // contaban enteros dos veces por truco al
        // indexar; una vez, mismos bytes.
        let bytesNombre = nombre.utf8.count
        let bytesArchivo = archivo.utf8.count
        let bytesHuella = huella.utf8.count
        var clave = ""
        clave.reserveCapacity(
            bytesNombre + bytesArchivo + bytesHuella + 16)
        clave += "\(bytesNombre):\(nombre)\u{1}"
        clave += "\(bytesArchivo):\(archivo)\u{1}"
        clave += "\(bytesHuella):\(huella)"
        return clave
    }

    private func indiceTrucosImportar() -> IndiceTrucosImportar {
        let indice = IndiceTrucosImportar()
        // r150 (06-8): un nombre y hasta dos claves previas por
        // truco guardado; sin reserva los conjuntos rehasheaban
        // al crecer en cada importación.
        // r177 (06-7): reservaba para los 10.000 trucos (y el
        // doble en previos) aunque solo entren los de este
        // juego con nombre acotado.
        // r199 (06-9): cuenta de trucos dos veces
        // para las dos reservas del indice.
        let cuentaTrucos = tienda.superficie.trucos.count
        indice.nombres.reserveCapacity(
            min(cuentaTrucos, 1024))
        indice.previos.reserveCapacity(
            min(cuentaTrucos * 2, 2048))
        // Nombre/archivo de longitud real (r87): el
        // código ya se acotaba a 256 KiB, pero un
        // nombre guardado de megas se bajaba a
        // minúsculas entero, pasaba la regex de
        // baseSinSufijo y entraba entero en la clave
        // del índice en cada importación. Un nombre
        // real es ≤127+sufijo y un archivo ≤255: el
        // absurdo no se indexa (no puede casar con
        // una cabecera importada, que viene acotada).
        // r142 (06-4): nombres y previos en la misma
        // pasada, sin filter+map intermedios ni
        // reescanear los hasta 10.000 trucos.
        for (i, truco) in tienda.superficie.trucos.enumerated()
        where truco.juegoID == juegoID
            // r164 (06-2): utf8.count recorría nombre,
            // archivo y código enteros (de megas) por
            // truco guardado para juzgar el tope.
            && truco.nombre.utf8.prefix(1025).count <= 1024 {
            // r203 (06-8): nombre y nombreArchivo del
            // truco se releian en el indice, la guarda
            // y las dos claves de previo, por truco
            // guardado (10.000); una vez cada uno.
            let nombreTruco = truco.nombre
            let archivoTruco = truco.nombreArchivo
            // r184 (06-9): lowercased() copiaba cada nombre
            // guardado (hasta 10.000, 1.024 bytes) en cada
            // importacion tambien ya en minusculas ASCII,
            // donde es la identidad; el resto, como antes.
            indice.nombres.insert(
                nombreTruco.utf8.allSatisfy {
                    $0 < 0x80 && !($0 >= 65 && $0 <= 90)
                } ? nombreTruco : nombreTruco.lowercased())
            guard (archivoTruco?.utf8.prefix(1025).count ?? 0) <= 1024,
                  (truco.codigo?.utf8.prefix(256 * 1024 + 1).count ?? 0) <= 256 * 1024
            else { continue }
            let huella = huellaSHA256Hex(
                codigoSinMarca(truco))
            let clave = clavePrevio(
                nombre: nombreTruco, // r203 (06-8)
                archivo: archivoTruco ?? "",
                huella: huella)
            if indice.previos[clave] == nil {
                indice.previos[clave] = i
            }
            // También por su base sin el « #n» que ganó al
            // entrar: reimportar su archivo busca por la
            // cabecera («Foo») y la fila se guardó como
            // «Foo #2» porque «Foo» ya existía de otro
            // archivo; sin esto cada reimportación creaba
            // «Foo #3», «Foo #4»… duplicados (un master
            // duplicado corre dos veces y ocupa plaza).
            if let base = Self.baseSinSufijo(nombreTruco) {
                let claveBase = clavePrevio(
                    nombre: base,
                    archivo: archivoTruco ?? "", // r203 (06-8)
                    huella: huella)
                if indice.previos[claveBase] == nil {
                    indice.previos[claveBase] = i
                }
            }
        }
        return indice
    }

    private func registrarTrucos(_ url: URL,
                                 indice: IndiceTrucosImportar,
                                 delPack: [String]) // r190 (06-10)
        -> (leidos: Int, maestros: Int, yaEstaban: Int,
            error: String?) {
        // r185 (06-8): url.lastPathComponent se reconstruia
        // diez veces por archivo importado; una vez.
        let nombreArchivoURL = url.lastPathComponent
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Por trozos con tope: sin tamaño en disco el «?? 0»
        // dejaba cargar entero un archivo de gigas (o un
        // FIFO que bloqueaba) antes de rechazarlo.
        guard let datos = url.datosSiNoPasaDe(256 * 1024) else {
            return (0, 0, 0, "«\(nombreArchivoURL)» pesa más de "
                + "256 KiB, el tope de un archivo de trucos, o no "
                + "se pudo leer: no se ha importado nada de él.")
        }
        // Como Cheats.checkImport: new String(UTF_8)
        // con reemplazo, no estricto. Un truco guardado
        // en Windows con un acento Latin-1 en el nombre
        // («Pok\xE9mon») se rechazaba entero aquí y el
        // original lo importa con U+FFFD. El NUL sigue
        // fuera, como allí.
        // r192 (06-9): el NUL se buscaba escaneando el
        // texto decodificado (hasta 256 KiB); el byte 0
        // es lo unico que produce U+0000 al decodificar.
        guard !datos.contains(0) else {
            return (0, 0, 0, "«\(nombreArchivoURL)» no es texto UTF-8.")
        }
        // r193 (06-9): removeFirst del BOM copiaba el
        // archivo entero (hasta 256 KiB por archivo del
        // lote) y era redundante: buildDeclarado quita el
        // BOM inicial y el bucle de lineas quita el de
        // cada linea (sinBom). Mismo parseo.
        let texto = ModKits.textoJavaUTF8(datos)
        // La puerta del original (Cheats.checkImport): el
        // archivo declara su build y tiene que ser el de
        // este juego. Sin ella, trucos de otra versión se
        // fusionaban en el archivo de este build y el motor
        // escribía en direcciones de otra versión.
        // r190 (06-10): el declarado por nombre se
        // calculaba otra vez abajo para archivoGuardado;
        // una vez, y el texto solo si el nombre no declara
        // (mismo orden que buildDeclarado(nombre, texto)).
        let declaradoNombre = ModsYTrucosAplicados
            .buildDeclarado(nombreArchivo: nombreArchivoURL)
        let declarado = declaradoNombre
            ?? ModsYTrucosAplicados.buildDeclarado(
                nombreArchivo: nil, texto: texto)
        guard let declarado else {
            return (0, 0, 0, "«\(nombreArchivoURL)» no dice "
                + "para qué build del juego es: nómbralo "
                + "<build>.txt o empieza el archivo con una "
                + "línea «build <build>». No se ha importado.")
        }
        guard !delPack.isEmpty else { // r190 (06-10)
            return (0, 0, 0, "Aún no se conoce el build de este "
                + "juego: constrúyelo primero y luego importa "
                + "los trucos, para comprobar que son de su "
                + "versión.")
        }
        // Solo el primero, que es el del archivo fusionado:
        // aceptar también los demás builds del pack (otra
        // fila o un pack/cheats/<build>.txt) importaba
        // trucos que la fusión excluye por declarar otro
        // build, con aviso de importados y sin correr nunca.
        guard declarado == delPack[0] else {
            return (0, 0, 0, "«\(nombreArchivoURL)» es para "
                + "el build \(declarado) y este juego es el "
                + "\(delPack[0]): los trucos de otro build "
                + "escriben donde no deben, así que no se ha "
                + "importado.")
        }
        // El build declarado solo en el texto se perdía al
        // guardar (r110, 05-7): la fila conservaba el nombre
        // («trucos.txt») y la fusión lo leía como «sin build
        // declarado», así que al actualizar el juego a otro
        // build esos trucos se fusionaban en el archivo del
        // build nuevo. Guardar el nombre canónico del build
        // declarado; reimportar el mismo archivo lo busca
        // también por él, abajo.
        let archivoGuardado = declaradoNombre == nil
            ? "\(declarado).txt" : nombreArchivoURL // r190 (06-10)
        // r191 (06-3): cada truco importado (y cada
        // actualizacion al reimportar) publicaba la
        // superficie entera y rearmaba el guardado, hasta
        // miles por archivo; se trabaja en local y entra
        // de una vez al cerrar el archivo, mismos trucos,
        // orden, topes e indice del lote.
        // r193 (06-1): «var trucosLocales = trucosLocales»
        // se referia a si misma (no hay propiedad ni
        // parametro con ese nombre): no compilaba. La
        // copia local es la lista guardada, como dice el
        // comentario de arriba.
        var trucosLocales = tienda.superficie.trucos
        var huboCambio = false
        var leidos = 0
        var maestros = 0
        var yaEstaban = 0
        var nombre: String?
        var maestro = false
        var codigo: [String] = []
        // r181 (06-10): reserva inicial acotada; el
        // archivo de 256 KiB puede traer miles de lineas
        // y cabeceras y se repite por archivo del lote.
        codigo.reserveCapacity(256)
        // Las etiquetas también ocupan su nombre para el
        // «#2» del original (Cheats.parse cuenta todas las
        // cabeceras): [Foo] etiqueta y luego [Foo] con código
        // es «Foo #2», no «Foo».
        var cabecerasVistas: [String: Int] = [:]
        cabecerasVistas.reserveCapacity(256) // r181 (06-10)
        var omitidosPorTope = 0
        var omitidosFormato = 0
        func cerrar() {
            guard let baseCruda = nombre else { return }
            nombre = nil
            // Sin mayúsculas: la clave en vivo del motor
            // compara así y «Foo»/«foo» eran el mismo
            // interruptor (tocar uno movía el otro).
            // r152 (06-4): la base se bajaba dos veces aquí y
            // la clave/base otra vez en cada juicio de abajo.
            let baseBaja = baseCruda.lowercased()
            let veces = (cabecerasVistas[baseBaja] ?? 0) + 1
            cabecerasVistas[baseBaja] = veces
            let base = veces == 1 ? baseCruda : "\(baseCruda) #\(veces)"
            // Sin código es una etiqueta (créditos, secciones): no
            // es un truco con interruptor ni un master.
            guard !codigo.isEmpty else { codigo.removeAll(keepingCapacity: true); return }
            // Cabecera de grupo (solo 20000000/1), «Restore
            // Code» y no soportado: el original los deja
            // fuera de la fusión (CheatFile/CheatSources) y
            // aquí entraban como interruptores que ocupaban
            // plaza de las 256 del motor. La cabecera ya
            // contó para el «#2», como en su parse. Un
            // master sí entra, como en su fusión.
            // r149 (06-4): el cuerpo se unía tres veces y
            // su huella se calculaba dos por truco en
            // cerrar() (entraEnFusion, cuerpoPrevio y las
            // dos clavePrevio con código). Una unión y una
            // huella; el archivo entero ya está acotado a
            // 256 KiB, pero era trabajo regalado por truco.
            let cuerpoPrevio = codigo.joined(separator: "\n")
            if !maestro,
               !ModsYTrucosAplicados.entraEnFusion(
                   nombre: baseCruda,
                   codigo: cuerpoPrevio,
                   esMaster: false) {
                omitidosFormato += 1
                codigo.removeAll(keepingCapacity: true)
                return
            }
            // Reimportar el mismo archivo no duplica: mismo
            // nombre, mismo archivo y mismo código ya está.
            // Si cambió de [normal] a {master} (o al revés) se
            // actualiza el que hay: antes contaba como «ya
            // estaba» y el master nunca entraba.
            let huellaPrevia = huellaSHA256Hex(cuerpoPrevio)
            if let i = indice.previos[clavePrevio(
                    nombre: base,
                    archivo: nombreArchivoURL,
                    huella: huellaPrevia)]
                ?? indice.previos[clavePrevio(
                    nombre: base,
                    archivo: archivoGuardado,
                    huella: huellaPrevia)] {
                // Una fila vieja guardada con el nombre sin
                // build aprende el declarado al reimportar.
                // r267 (06-2): reimportar lo ya presente
                // marcaba cambio y republicaba la
                // superficie entera (y su guardado) aunque
                // ni el nombre ni el master cambiaran.
                if trucosLocales[i].nombreArchivo
                    != archivoGuardado {
                    trucosLocales[i].nombreArchivo =
                        archivoGuardado
                    huboCambio = true
                }
                // Y el índice del lote también (r234,
                // 06-1): sin esto, un segundo archivo del
                // mismo lote con otro nombre (mismo build
                // en el texto, mismo truco) no encontraba
                // la fila por su nombre ya canónico y la
                // duplicaba como «#2».
                let claveCanonica = clavePrevio(
                    nombre: base,
                    archivo: archivoGuardado,
                    huella: huellaPrevia)
                if indice.previos[claveCanonica] == nil {
                    indice.previos[claveCanonica] = i
                }
                if esMaster(trucosLocales[i]) != maestro {
                    huboCambio = true // r267 (06-2)
                    trucosLocales[i].codigo = maestro
                        ? Self.marcaMaster + "\n" + cuerpoPrevio
                        : cuerpoPrevio
                    trucosLocales[i].activado = maestro
                    leidos += 1
                    if maestro { maestros += 1 }
                } else {
                    yaEstaban += 1
                }
                codigo.removeAll(keepingCapacity: true)
                return
            }
            // Tope del estado guardado (10.000 filas al
            // decodificar): importar más los enseñaba hoy y
            // al reabrir la app se perdían en silencio.
            guard trucosLocales.count < 10_000 else {
                omitidosPorTope += 1
                codigo.removeAll(keepingCapacity: true)
                return
            }
            var clave = base
            // r164 (06-3): clave (= base) se bajaba dos
            // veces y otra entera por sufijo probado;
            // la baja de base más « #n» es la misma
            // (el espacio corta el contexto, como la
            // sigma final de r158).
            // r173 (06-6): base se bajaba otra vez por
            // truco importado; baseBaja ya es esa baja
            // y el sufijo « #veces» va en minúsculas
            // (el espacio corta el contexto).
            var claveBaja = veces == 1 ? baseBaja
                : baseBaja + " #\(veces)"
            if indice.nombres.contains(claveBaja) {
                // Siguiente sufijo recordado por base: buscar
                // desde #2 en cada cabecera era cuadrático
                // con miles de duplicados ya en la lista.
                let baseConVecesBaja = claveBaja // r164 (06-3)
                var n = indice.siguienteSufijo[baseConVecesBaja] ?? 2
                repeat {
                    clave = "\(base) #\(n)"
                    claveBaja = baseConVecesBaja + " #\(n)"
                    n += 1
                } while indice.nombres.contains(claveBaja)
                indice.siguienteSufijo[baseConVecesBaja] = n
            }
            indice.nombres.insert(claveBaja)
            let cuerpo = cuerpoPrevio // r149 (06-4)
            // Por la clave final y por la cabecera: el
            // mismo archivo otra vez en este lote (o el
            // siguiente) busca por «Foo» aunque la fila
            // haya entrado como «Foo #2».
            // r194 (06-7): array literal por truco importado
            // y, si clave == base, la misma clavePrevia se
            // calculaba y sondaba dos veces.
            for nombrePrevio in clave == base
                ? [clave] : [clave, base] {
                let clavePrevia = clavePrevio(
                    nombre: nombrePrevio,
                    archivo: archivoGuardado,
                    huella: huellaPrevia)
                if indice.previos[clavePrevia] == nil {
                    indice.previos[clavePrevia] =
                        trucosLocales.count
                }
            }
            trucosLocales.append(TrucoJuego(
                juegoID: juegoID, nombre: clave,
                activado: maestro,
                nombreArchivo: archivoGuardado,
                codigo: maestro ? Self.marcaMaster + "\n" + cuerpo
                                : cuerpo))
            huboCambio = true
            leidos += 1
            if maestro { maestros += 1 }
            codigo.removeAll(keepingCapacity: true)
        }
        // CRLF: split(separator: "\n") no corta (un
        // solo Character) y un archivo de trucos de
        // Windows entero era una línea: no entraba
        // ningún truco, o solo se veía la primera
        // cabecera sin código.
        // Trozos sin copiar (r95): el archivo
        // entero se copiaba línea a línea y el
        // BOM reconstruía cada una.
        for lineaCruda in TrozosFisicosPerezosos(texto) { // r174 (06-4)
            // CheatFile.parse: el BOM se quita de la línea
            // entera y se recorta con trim() de Java; con
            // solo « \t\r» una cabecera tras VT/FF/U+0001
            // (o un BOM a mitad de archivo) no se veía y su
            // código se pegaba al truco anterior, y una
            // línea de código con NBSP al final entraba
            // aquí y allí no es código.
            // r164 (06-5): contains y replacingOccurrences
            // recorrían la línea dos veces; el BOM es
            // EF BB BF en UTF-8 y quitarlo por bytes es
            // el mismo texto, en una pasada.
            let sinBom: Substring = {
                guard var hallado = lineaCruda.range(
                    of: "\u{FEFF}") else { return lineaCruda }
                var salida = String(lineaCruda[..<hallado.lowerBound])
                while true {
                    let desde = hallado.upperBound
                    if let siguiente = lineaCruda.range(
                        of: "\u{FEFF}",
                        range: desde..<lineaCruda.endIndex) {
                        salida += lineaCruda[desde..<siguiente.lowerBound]
                        hallado = siguiente
                    } else {
                        salida += lineaCruda[desde...]
                        break
                    }
                }
                return Substring(salida)
            }()
            let linea = ModKits.recortarJavaTrozo(sinBom)
            var resto = linea
            let esCorchete = linea.hasPrefix("[")
            if esCorchete || linea.hasPrefix("{") {
                let cierre: Character = esCorchete ? "]" : "}"
                // r144 (06-2): «[]»/«{}» no cerraban la
                // entrada anterior ni abrían la suya —su
                // código se pegaba al truco anterior, master
                // siempre activo si lo era— mientras «[ ]»
                // sí entra como «Truco».
                // r173 (06-8): distance segmentaba la
                // línea entera (hasta 256 KiB) para un
                // >= 1 que siempre vale: el cierre no es
                // la apertura, así que fin nunca es el
                // primer carácter.
                if let fin = linea.firstIndex(of: cierre) {
                    cerrar()
                    var cabecera = String(
                        linea[linea.index(after: linea.startIndex)..<fin])
                    cabecera = ModsYTrucosAplicados
                        .nombreVisibleSeguro(cabecera)
                        .trimmingCharacters(in: .whitespaces)
                    cabecera = ModsYTrucosAplicados
                        .nombreTrucoCorto(cabecera)
                    // Cabecera de solo espacios («[ ]»): en
                    // Cheats.parse es una entrada más y su
                    // código corre; aquí se descartaba la
                    // entrada y su código entero. Entra
                    // como «Truco». Y una sección
                    // --SectionStart: con código también es
                    // una entrada en su parse (sin código
                    // cerrar() la deja fuera como etiqueta):
                    // tirar su código siempre lo perdía.
                    nombre = cabecera.isEmpty ? "Truco" : cabecera
                    maestro = !esCorchete // r173 (06-8)
                    resto = ModKits.recortarJavaTrozo(
                        linea[linea.index(after: fin)...])
                }
            }
            if nombre != nil, esLineaCodigo(resto) {
                codigo.append(String(resto))
            }
        }
        cerrar()
        if huboCambio {
            tienda.superficie.trucos = trucosLocales
        }
        var avisos: [String] = []
        avisos.reserveCapacity(2) // r141 (06-9): formato + tope
        if omitidosFormato > 0 {
            avisos.append(
                textoCantidad(omitidosFormato,
                              "entrada", "entradas") + " de "
                    + "«\(nombreArchivoURL)»"
                    + (omitidosFormato == 1
                       ? " se ha dejado " : " se han dejado ")
                    + "fuera, como el original: cabeceras de "
                    + "grupo, «Restore Code» (el motor pone el "
                    + "código original de vuelta al apagar un "
                    + "truco) o trucos que el motor no corre.")
        }
        if omitidosPorTope > 0 {
            avisos.append(
                textoCantidad(omitidosPorTope,
                              "truco", "trucos") + " de "
                    + "«\(nombreArchivoURL)»"
                    + (omitidosPorTope == 1
                       ? " no ha entrado: ya hay 10.000 trucos "
                       : " no han entrado: ya hay 10.000 trucos ")
                    + "guardados, el tope del estado.")
        }
        return (leidos, maestros, yaEstaban,
                avisos.isEmpty ? nil
                    : avisos.joined(separator: " "))
    }

    /// Línea de código: palabras hex cuya longitud es múltiplo de 8.
    private func esLineaCodigo(_ linea: Substring) -> Bool {
        // CheatFile.codeLine parte por [ \t\r]+ tras trim().
        // r150 (06-5): por bytes y sin copiar la línea a String
        // antes de juzgarla (y otra vez al guardarla): contar
        // grafemas segmentaba una línea artesanal de 256 KiB y
        // una palabra válida es hex ASCII, donde bytes y grafemas
        // cuentan lo mismo; lo no ASCII no es hex en ninguna de
        // las dos cuentas. Mismo veredicto.
        // r158 (06-10): split materializaba todas las
        // palabras de la línea (artesanal, de 256 KiB)
        // antes de juzgar la primera; una pasada por
        // bytes juzga cada palabra al cerrarla y para
        // en la mala. Separadores ASCII y hex ASCII:
        // mismo veredicto que por grafemas.
        var hayPalabra = false
        var largo = 0
        for byte in linea.utf8 {
            if byte == 32 || byte == 9 || byte == 13 {
                if largo > 0 {
                    if largo % 8 != 0 { return false }
                    hayPalabra = true
                    largo = 0
                }
            } else {
                guard (byte >= 48 && byte <= 57)
                        || (byte >= 65 && byte <= 70)
                        || (byte >= 97 && byte <= 102)
                else { return false }
                largo += 1
            }
        }
        if largo > 0 {
            if largo % 8 != 0 { return false }
            hayPalabra = true
        }
        return hayPalabra
    }

    // r142 (06-7): sin corchetes no hay nada que
    // sustituir; los cuatro replacingOccurrences
    // recorrían y copiaban nombre y valor por truco.
    private func sinCorchetes(_ texto: String) -> String {
        // r164 (06-4): cuatro contains y cuatro
        // replacingOccurrences recorrían/copiaban el
        // texto por truco; una pasada por bytes (los
        // corchetes son ASCII), mismo texto.
        guard texto.utf8.contains(where: {
            $0 == 0x5B || $0 == 0x5D || $0 == 0x7B || $0 == 0x7D
        }) else { return texto }
        // r184 (06-3): map materializaba el array de bytes
        // antes de decodificar; perezoso, mismo texto.
        return String(decoding: texto.utf8.lazy.map {
            ($0 == 0x5B || $0 == 0x5D || $0 == 0x7B || $0 == 0x7D)
                ? 0x5F : $0
        }, as: UTF8.self)
    }

    private func textoTrucos() -> String {
        // Con su build en la primera línea: sin él, el
        // archivo exportado no se podía reimportar aquí
        // (la puerta de importación exige declarar el
        // build y ShareLink no nombra <build>.txt). La
        // línea es prosa para el motor, como al importar.
        let build = ModsYTrucosAplicados
            .buildsDelPack(tienda: tienda, juegoID: juegoID).first
        var salida = build.map { "build \($0)\n\n" } ?? ""
        // Los de otro build no salen bajo este: exportarlos
        // con la cabecera nueva los haría pasar por trucos
        // de esta versión al reimportar.
        // r142 (06-6): una pasada sobre la lista, sin
        // filtrar por juego, filtrar por build, mapear
        // a textos y unir (cuatro copias de la lista).
        var primero = true
        // r145 (06-1): sin techo, 10.000 trucos guardados con código
        // limpio de hasta 256 KiB construían una exportación de GiB
        // en memoria al tocar compartir. Techo generoso y nota en
        // español en el propio archivo (prosa para el motor).
        var truncado = false
        // r149 (06-6, sospecha): salida.utf8.count por
        // truco sobre una salida de hasta 64 MiB -- en una
        // String nativa el conteo UTF-8 debería ser O(1),
        // pero no está verificado en dispositivo y el
        // contador llevado a mano es exacto y gratis.
        // Mismo punto de truncado.
        var bytesSalida = salida.utf8.count
        // r150 (06-10, sospecha): anexar truco a truco hasta
        // 64 MiB sin reserva puede recopiar la salida al crecer;
        // una reserva inicial acotada es gratis y el punto de
        // truncado no cambia. Sin verificar en dispositivo.
        // r177 (06-10): el MiB se reservaba tambien sin trucos
        // de este juego o con todos de otro build; al primer
        // truco que entra, misma salida.
        for truco in tienda.superficie.trucos
        where truco.juegoID == juegoID {
            if bytesSalida > 64 << 20 {
                truncado = true
                break
            }
            if let build,
               let declarado = ModsYTrucosAplicados
                   .buildDeclarado(
                       nombreArchivo: truco.nombreArchivo),
               declarado != build {
                continue
            }
            let codigo = ModsYTrucosAplicados.codigoLimpio(truco)
            // Acotado antes de transformar (r87): la
            // cabecera se queda en 127 bytes, pero un
            // nombre guardado de megas pasaba entero
            // por nombreVisibleSeguro en cada exportación.
            let nombre = sinCorchetes(
                ModsYTrucosAplicados.nombreVisibleSeguro(
                    textoAcotado(truco.nombre, maximo: 4096)))
            // Nombre solo invisible o primer grafema enorme:
            // «[]» reimportaría como «Truco» genérico
            // (r144, 06-2) y el nombre se perdía; se
            // escribe «Truco» ya aquí, explícito.
            let corto = ModsYTrucosAplicados.nombreTrucoCorto(nombre)
            let nombreCorto = corto.isEmpty ? "Truco" : corto
            if !primero { salida += "\n"; bytesSalida += 1 }
            let cabecera = esMaster(truco)
                ? "{\(nombreCorto)}\n" : "[\(nombreCorto)]\n"
            // r184 (06-4): cabecera.utf8.count se contaba
            // dos veces por truco exportado.
            let bytesCabecera = cabecera.utf8.count
            let bytesCodigo = codigo.utf8.count // r192 (06-10)
            if primero {
                // r179 (06-9): 1 MiB reservado aunque la
                // exportacion fuera un truco pequeno; segun
                // el primer bloque, misma salida.
                salida.reserveCapacity(min(
                    1 << 20,
                    bytesSalida + bytesCabecera
                        + bytesCodigo + 4096))
            }
            primero = false
            salida += cabecera
            bytesSalida += bytesCabecera
            if !codigo.isEmpty {
                // r173 (06-7): codigo + salto copiaba el
                // código entero (hasta 256 KiB por
                // truco) antes de anexarlo a la salida.
                salida += codigo
                salida += "\n"
                bytesSalida += bytesCodigo + 1 // r192 (06-10)
            } else if !truco.valorNumerico.isEmpty {
                // El valor guardado no inyecta cabeceras ni
                // código en lo exportado: una línea de prosa,
                // sin corchetes. Tal cual, un valor
                // «04000000 00000001» se reimportaba como
                // código del truco (siempre activo si era
                // master), aunque nunca fue código.
                // Acotado y en una pasada (r87): el
                // valor real es corto y uno guardado de
                // megas se mapeaba escalar a escalar
                // —una cadena por escalar— y salía
                // entero en lo exportado.
                let valor = sinCorchetes(
                    ModsYTrucosAplicados.nombreVisibleSeguro(
                        textoAcotado(truco.valorNumerico,
                                     maximo: 4096)))
                // r184 (06-5): el temporal copiaba el valor
                // entero antes de anexarlo; por piezas.
                salida += "Valor: "
                salida += valor
                salida += "\n"
                bytesSalida += 8 + valor.utf8.count
            }
        }
        if primero {
            // r249 (05-2): todos de otro build (o ninguno
            // de este juego): salía solo la cabecera
            // «build …» como si fuera la exportación.
            salida += "Sin trucos de este build para exportar.\n"
        }
        if truncado {
            salida += "\nNota: la exportación se ha cortado a "
                + "64 MiB; quedan trucos sin exportar.\n"
        }
        return salida
    }

    /// El archivo fusionado y DM_CHEATS los sincroniza
    /// ModsYTrucosAplicados, la misma vía que usa el menú en
    /// juego al tocar un interruptor.
    @MainActor // r205 (06-7)
    private func sincronizarTrucos() {
        // r193 (06-5): el @State se reasignaba con el mismo
        // texto en cada onAppear y cada interruptor,
        // re-renderizando el formulario; solo si cambia.
        let nuevo = ModsYTrucosAplicados.sincronizarTrucos(
            tienda: tienda, juegoID: juegoID)
        if nuevo != estadoTrucos { estadoTrucos = nuevo }
    }

    @MainActor // r205 (06-6)
    private func sincronizarMods() {
        let nuevo = ModsYTrucosAplicados.sincronizarMods(
            tienda: tienda, juegoID: juegoID)
        if nuevo != estadoMods { estadoMods = nuevo }
    }

    @MainActor // r205 (06-6): toca Tienda y sincronizarMods
    private func moverMods(_ origen: IndexSet, _ destino: Int) {
        // Índices y una sola construcción (r94):
        // filter de este juego, filter de otros y
        // concatenación copiaban los hasta 10.000
        // mods tres veces por arrastre. Mismo
        // resultado: los de este juego movidos
        // primero y los demás en su orden.
        var deEsteJuego: [Int] = []
        var otros: [Int] = []
        // r176 (06-6): cada lista reservaba para los
        // 10.000 mods y la concatenacion creaba otro
        // array de indices; reservas acotadas y
        // resultado directo, mismo orden.
        // r203 (06-10): la lista de mods se releia en
        // las dos reservas, el recorrido y la foto
        // final al reordenar; una vez (CoW).
        let modsSuperficie = tienda.superficie.mods
        let reservaMods = min(modsSuperficie.count, 1024)
        deEsteJuego.reserveCapacity(reservaMods)
        otros.reserveCapacity(reservaMods)
        for (i, mod) in modsSuperficie.enumerated() {
            if mod.juegoID == juegoID {
                deEsteJuego.append(i)
            } else {
                otros.append(i)
            }
        }
        deEsteJuego.move(fromOffsets: origen,
                         toOffset: destino)
        let todos = modsSuperficie // r203 (06-10)
        var reordenados: [ModJuego] = []
        reordenados.reserveCapacity(todos.count)
        for indice in deEsteJuego { reordenados.append(todos[indice]) }
        for indice in otros { reordenados.append(todos[indice]) }
        tienda.superficie.mods = reordenados
        // r206 (06-9): el orden nuevo se vuelca antes de
        // emitir el overlay en ese orden.
        tienda.guardarEstadoAhora()
        sincronizarMods()
    }
}

import Darwin // r256-08.2: lstat de la fila de kit
import Foundation // r133 (06-10): Date/CharacterSet/URL abajo, no vía SwiftUI/UIKit
import Metal
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Señal del escaneo en la pantalla desde la que se
/// pidió (r93): progreso, error y aviso solo vivían
/// en Biblioteca, así que escanear desde Importar,
/// Ajustes o el área Archivos/Ayuda de un juego y
/// quedarse ahí no enseñaba ni que trabajaba ni por
/// qué la carpeta no se pudo abrir.
struct SenalEscaneo: View {
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r258-08.4
    @EnvironmentObject var tienda: Tienda
    // texto2 del tema (r248-07.4), como nota() de
    // Ajustes (r137-07.1): .secondary claro da
    // ~3,4:1 sobre la tarjeta clara; texto2,
    // >=5,27:1 sobre fondo y >=5,57:1 sobre
    // tarjeta en todos los temas.
    private var tema: TemaPeanuts {
        TemaPeanuts.efectivo(tienda.ajustes)
    }
    var body: some View {
        Group {
        if tienda.escaneando {
            // En columna en tamaños
            // accesibles (r258-08.4):
            // rueda y texto largo en fila
            // se aplastaban, como las
            // filas de r254.
            let disposicion = tamanoTexto
                .isAccessibilitySize
                ? AnyLayout(VStackLayout(
                    alignment: .leading,
                    spacing: 8))
                : AnyLayout(HStackLayout(
                    spacing: 8))
            disposicion {
                ProgressView()
                Text("Escaneando tu carpeta de juegos…")
                    .foregroundStyle(tema.texto2)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Escaneando tu carpeta de juegos")
        }
        if let error = tienda.errorEscaneo {
            // Aviso del tema (r94): el rojo del
            // sistema sobre tarjeta clara no llega
            // a 4,5:1 en texto normal.
            Text(error).foregroundStyle(TemaPeanuts.aviso)
        }
        if let aviso = tienda.avisoEscaneo {
            Text(aviso).foregroundStyle(tema.texto2)
        }
        }
    }
}

/// Juegos encontrados en la carpeta (r94): los
/// huérfanos siguen en la biblioteca con sus ajustes
/// pero el último escaneo no los encontró, y los
/// cinco contadores «Juegos encontrados» (Ayuda,
/// Importar, Ajustes y sus dos informes) los contaban
/// como encontrados aunque Biblioteca los oculta.
func juegosEncontrados(_ tienda: Tienda) -> Int {
    max(0, tienda.biblioteca.count
        - tienda.idsHuerfanos.count)
}

// MARK: - Biblioteca

/// Biblioteca del original 0.2.3-1, traducida: cabecera Buscar / Ordenar /
/// Vista / Construir todo / Ayuda / Ajustes, filtros disjuntos Todos /
/// Construyendo / Listos / Falta construir / Sin perfil con los chips de
/// `HomeFilters`, orden persistente (`library_sort`, agrupado por defecto
/// como `library_sort_grouped`), las 5 vistas (Cuadrícula, Fila, Compacta,
/// Carrusel, Carátulas), Continuar con el último listo, marca Nuevo de
/// menos de 14 días (`HomeOrder.isNew`) y rail de letras desde 24 juegos
/// en orden A-Z sin búsqueda. Toque = jugar o construir; mantener
/// pulsado = página del juego, como el original. Sin carpeta, estado
/// vacío fiel. Los huérfanos (no detectados en el último escaneo) se
/// ocultan tras su interruptor, como los «hidden» del original.
struct BibliotecaView: View {
    // Nombre en minúsculas cacheado (r149-07.4):
    // el resumen lo bajaba por juego (hasta
    // 10 000, nombre de 256 bytes) en cada
    // tecla y render con búsqueda. Función
    // pura; caché acotada con cerrojo.
    private static let cerrojoMinusculas = NSLock()
    nonisolated(unsafe) private static var
        cacheMinusculas: [String: String] = [:]

    // Letra del rail cacheada (r150-07.9):
    // letra(de:) recorre el nombre (256 bytes)
    // escalar a escalar con categoría Unicode
    // hasta la primera letra; un nombre
    // artesanal de signos la pagaba entera por
    // juego (10 000) y render con rail.
    // Función pura; caché acotada con cerrojo.
    private static let cerrojoLetra = NSLock()
    nonisolated(unsafe) private static var
        cacheLetra: [String: String] = [:]

    /// Presión de memoria (r243-07.1), como
    /// Ajustes: minúsculas y letras del rail
    /// son puras y se recalculan igual; sin
    /// soltarlas quedaban hasta 8 192 nombres
    /// retenidos tras el aviso de iOS.
    static func soltarCachesPresion() {
        cerrojoMinusculas.lock()
        cacheMinusculas = [:]
        cerrojoMinusculas.unlock()
        cerrojoLetra.lock()
        cacheLetra = [:]
        cerrojoLetra.unlock()
        posicionElegidoFila = nil
    }

    private static func nombreMinusculas(
        _ nombre: String) -> String {
        // Ya en minúsculas ASCII (r177-07.8): el
        // nombre (hasta 10 000 por tecla) pagaba
        // cerrojo, hash y copia en lowercased()
        // también cuando bajarlo no cambia nada,
        // que es lo normal en el catálogo. Sin
        // mayúsculas ASCII ni no ASCII, lowercased
        // es la identidad: mismo texto.
        if nombre.utf8.allSatisfy({
            $0 < 128 && !(65...90).contains($0)
        }) {
            return nombre
        }
        cerrojoMinusculas.lock()
        let cacheado = cacheMinusculas[nombre]
        cerrojoMinusculas.unlock()
        if let cacheado { return cacheado }
        let bajado = nombre.lowercased()
        cerrojoMinusculas.lock()
        if cacheMinusculas.count < 4096 {
            cacheMinusculas[nombre] = bajado
        }
        cerrojoMinusculas.unlock()
        return bajado
    }

    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var tamanoTexto
    /// La construcción se sigue desde aquí (r92): su
    /// tarjeta solo vivía en la página del juego, área
    /// Construir, y un permiso de kit esperando desde
    /// Biblioteca/Construir todo bloqueaba la cola sin
    /// decirlo en ninguna pantalla de paso.
    @ObservedObject private var constructor =
        ConstructorJuego.compartido
    @State private var busqueda = ""
    @State private var buscando = false
    @FocusState private var focoBuscador: Bool
    /// Foco VoiceOver de Biblioteca
    /// (r240-07.6, generalizado
    /// r251-07.1/07.2 y 08.3): los
    /// controles que desaparecen al
    /// tocarlos («Limpiar búsqueda»,
    /// «Cancelar», «Ver todos los
    /// juegos», «Mostrar los ocultos»,
    /// el permiso de la tarjeta de
    /// construcción) dejaban el foco
    /// al principio; cada uno lo
    /// devuelve a su ancla (campo,
    /// «Buscar», chip, interruptor de
    /// ocultos, progreso o cabecera)
    /// sin abrir el teclado. Solo se
    /// mueve si el foco seguía en el
    /// control que desaparece.
    @AccessibilityFocusState
    private var focoVozBiblioteca: String?
    /// Foco pedido al abrir el buscador, consumido al
    /// aparecer: el onAppear a secas reenfocaba y
    /// reabría el teclado al volver de otra pestaña o
    /// de la página de un juego con la búsqueda aún
    /// abierta (r90).
    @State private var enfoqueBuscadorPendiente = false
    /// Orden guardado, como `PeanutsPrefs.librarySort` («last» por
    /// defecto); agrupado guardado y encendido por defecto, como
    /// `librarySortGrouped`: en Todos, Listos / Falta construir / Sin
    /// perfil van apartados y el orden manda dentro de cada grupo.
    @AppStorage("peanuts.biblioteca.orden") private var ordenGuardado = "last"
    @AppStorage("peanuts.biblioteca.agrupado") private var agrupado = true
    /// Huérfanos ocultos hasta que el jugador los muestra (el
    /// «N hidden · Show» del original); la elección se recuerda.
    @AppStorage("peanuts.biblioteca.mostrarHuerfanos")
    private var mostrarHuerfanos = false
    @State private var vista: Vista = .cuadricula
    @State private var filtro: Filtro = .todos
    @State private var mostrandoAyuda = false
    @State private var mostrandoAjustes = false
    @State private var aviso: String?
    @State private var confirmarConstruirIgualmente: JuegoBiblioteca?
    @State private var paginaJuegoID: String?
    @State private var eligiendoCarpeta = false
    @State private var seleccionadoID: String?
    @State private var jugando = false
    @State private var confirmarQuitar: JuegoBiblioteca?

    /// `LibrarySort.MODES`/`LABELS`, en su orden y traducidos.
    enum Orden: String, CaseIterable {
        case jugado = "last"
        case nombre = "az"
        case anadidos = "added"
        case tiempo = "time"

        var etiqueta: String {
            switch self {
            case .jugado: return "Último jugado"
            case .nombre: return "Nombre A-Z"
            case .anadidos: return "Añadidos recientemente"
            case .tiempo: return "Tiempo jugado"
            }
        }
    }

    private var orden: Orden { Orden(rawValue: ordenGuardado) ?? .jugado }

    // Listas fijas una vez (r155-07.10):
    // allCases construía el array en cada
    // render de la cabecera.
    private static let ordenes = Orden.allCases
    private static let vistas = Vista.allCases

    enum Vista: String, CaseIterable {
        case cuadricula = "Cuadrícula"
        case fila = "Fila"
        case compacta = "Compacta"
        case carrusel = "Carrusel"
        case caratulas = "Carátulas"
    }

    enum Filtro: String, CaseIterable {
        case todos = "Todos"
        case construyendo = "Construyendo"
        case listos = "Listos"
        case faltaConstruir = "Falta construir"
        case sinPerfil = "Sin perfil"
    }

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    // Sin `visibles` (r165-07.10): el resumen recoge
    // los visibles en su pasada única (r156-07.2) y
    // la propiedad no tenía llamadores.

    /// Estados disjuntos, como el reparto de `Library.render`: quien
    /// construye no sale en ningún otro filtro, y Sin perfil no cuenta
    /// como Falta construir.
    // Por campos (r195-07.4): el juego
    // entero se copiaba al juzgar el
    // filtro de cada visible por render.
    private func enFiltro(
        estado: EstadoJuego, tienePerfil: Bool,
        _ filtro: Filtro) -> Bool {
        switch filtro {
        case .todos: return true
        case .construyendo: return estado == .construyendo
        case .listos: return estado == .listo
        case .faltaConstruir:
            return tienePerfil && estado != .listo
                && estado != .construyendo
        case .sinPerfil:
            // Disjunto con Listos, como el status() del
            // original: un listo sin perfil (kit instalado)
            // se juega y cuenta solo como listo; contarlo
            // también aquí inflaba los chips (Listos + Sin
            // perfil > Todos) y lo duplicaba en Todos (r34).
            return !tienePerfil && estado != .construyendo
                && estado != .listo
        }
    }

    /// Orden de `LibrarySort.order`: el valor
    /// mayor primero y los empates A-Z por
    /// nombre sin importar mayúsculas. Clave de
    /// nombre una vez por juego (r151-07.1):
    /// el comparador transformaba unidad a
    /// unidad y cada unidad no ASCII tomaba el
    /// cerrojo de la transformada en cada
    /// comparación (~10 000 nombres con prefijo
    /// común no ASCII, millones de cerrojos por
    /// render). Mismo orden, empates incluidos:
    /// sorted es estable y la clave es la
    /// transformada de antesNombreJava.
    /// Índices ordenados con el criterio de
    /// arriba, sin copiar juegos (r181-07.3):
    /// el resumen ordena grupos de la base
    /// por índices y materializa una sola
    /// vez; `ordenados` permuta su array.
    /// `indice` da el índice en la lista de
    /// origen de cada posición y
    /// `nombre`/`primariaDe` leen solo
    /// esos campos de ese juego, sin
    /// copiarlo entero (r196-07.5: el
    /// cierre devolvía el JuegoBiblioteca
    /// completo por clave primaria y por
    /// clave de nombre, hasta 10 000).
    /// Mismo orden y empates: sorted es
    /// estable y las posiciones parten en
    /// el mismo orden (r155-07.1).
    private func indicesOrdenados(
        cantidad: Int,
        indice: (Int) -> Int,
        nombre: (Int) -> String,
        id: (Int) -> String,
        primariaDe: (Int, Orden) -> Double) -> [Int] {
        if cantidad < 2 {
            return (0..<cantidad).map(indice)
        }
        // Orden una vez (r158-07.1): el
        // comparador leía `orden` en cada
        // comparación y cada lectura
        // reparseaba su rawValue de
        // AppStorage. Mismo criterio.
        let ordenActual = orden
        // Claves perezosas y sin devolverlas
        // (r156-07.1, r174-07.6, r181-07.2):
        // clave(i) devolvía el [UInt16]
        // guardado dos veces por comparación
        // (~10 000·log 10 000 por render, con
        // su retain) y el array de opcionales
        // se asignaba aunque nadie pidiera
        // clave. Se calcula y guarda igual la
        // primera vez y se compara en el
        // sitio, unidad a unidad; mismo orden
        // y mismos empates que
        // lexicographicallyPrecedes.
        // Aseguradas y largos guardados
        // (r182-07.7): la cadena de
        // opcionales claves?[a]?.count se
        // evaluaba en cada vuelta del
        // while y claves![a]![i] por
        // unidad comparada. Claves sin
        // opcionales, aseguradas una vez
        // y comparación por buffer
        // directo; mismo orden y empates.
        var claves: [[UInt16]] = []
        var aseguradas: [Bool] = []
        var largos: [Int] = []
        func asegurarClave(_ posicion: Int) {
            if claves.isEmpty {
                claves = Array(repeating: [],
                               count: cantidad)
                aseguradas = Array(repeating: false,
                                   count: cantidad)
                largos = Array(repeating: 0,
                               count: cantidad)
            }
            if !aseguradas[posicion] {
                let clave = claveNombreJava(
                    nombre(indice(posicion)))
                claves[posicion] = clave
                largos[posicion] = clave.count
                aseguradas[posicion] = true
            }
        }
        func antesPorClave(_ a: Int, _ b: Int) -> Bool {
            asegurarClave(a)
            asegurarClave(b)
            let limite = min(largos[a], largos[b])
            return claves[a].withUnsafeBufferPointer {
                bufferA in
                claves[b].withUnsafeBufferPointer {
                    bufferB in
                    var i = 0
                    while i < limite {
                        if bufferA[i] != bufferB[i] {
                            return bufferA[i]
                                < bufferB[i]
                        }
                        i += 1
                    }
                    if largos[a] != largos[b] {
                        return largos[a] < largos[b]
                    }
                    // Empate de nombre (r256-07.1):
                    // dos juegos con la misma
                    // clave (regional o solo otra
                    // caja) quedaban en el orden
                    // de llegada del escaneo o de
                    // huérfanos y se cambiaban de
                    // sitio entre escaneos; el
                    // title ID desempata siempre
                    // igual, como en la biblioteca
                    // guardada.
                    return antesUTF16(
                        id(indice(a)), id(indice(b)))
                }
            }
        }
        // Clave primaria una vez (r173-07.1):
        // el comparador releía el campo de
        // los dos juegos dos veces por
        // comparación. El intervalo ordena
        // igual que la fecha y el tiempo
        // jugado cabe exacto en Double (tope
        // de decode); en Nombre no hay clave
        // primaria.
        let primaria: [Double] =
            ordenActual == .nombre
            ? []
            : (0..<cantidad).map {
                primariaDe(indice($0), ordenActual)
            }
        return (0..<cantidad).sorted { a, b in
            if !primaria.isEmpty,
               primaria[a] != primaria[b] {
                // Fecha NaN guardada (r235-07.1):
                // va tras las fechas de verdad y
                // entre NaN manda el nombre, como
                // en el empate. Devolver false en
                // los dos sentidos la daba por
                // igual a todas y el comparador
                // dejaba de ser transitivo: el
                // orden de los demás dependía de
                // dónde cayera la NaN al ordenar.
                if primaria[a].isNaN
                    || primaria[b].isNaN {
                    if primaria[a].isNaN
                        != primaria[b].isNaN {
                        return primaria[b].isNaN
                    }
                } else {
                    return primaria[a] > primaria[b]
                }
            }
            return antesPorClave(a, b)
        }.map(indice)
    }

    /// Clave primaria desde los campos,
    /// sin copiar el juego (r196-07.5).
    private static func clavePrimaria(
        ultimoJugado: Date?, fechaAnadido: Date,
        tiempoJugadoSegundos: Int,
        orden: Orden) -> Double {
        switch orden {
        case .nombre:
            return 0
        case .jugado:
            return (ultimoJugado ?? .distantPast)
                .timeIntervalSinceReferenceDate
        case .anadidos:
            return fechaAnadido
                .timeIntervalSinceReferenceDate
        case .tiempo:
            return Double(tiempoJugadoSegundos)
        }
    }

    private func ordenados(
        _ juegos: [JuegoBiblioteca])
        -> [JuegoBiblioteca] {
        if juegos.count < 2 { return juegos }
        var permutacion = indicesOrdenados(
            cantidad: juegos.count,
            indice: { $0 },
            nombre: { juegos[$0].catalogo.nombre },
            id: { juegos[$0].id },
            primariaDe: { i, orden in
                Self.clavePrimaria(
                    ultimoJugado: juegos[i].ultimoJugado,
                    fechaAnadido: juegos[i].fechaAnadido,
                    tiempoJugadoSegundos:
                        juegos[i].tiempoJugadoSegundos,
                    orden: orden)
            })
        // Permuta en el sitio (r172-07.9): el
        // map copiaba cada JuegoBiblioteca
        // (hasta 10 000) a un array nuevo en
        // cada render. Ciclos de la
        // permutación: salida[i] es
        // juegos[permutacion[i]], empates
        // incluidos.
        var salida = juegos
        for i in salida.indices
        where permutacion[i] != i {
            let temporal = salida[i]
            var j = i
            while permutacion[j] != i {
                salida[j] = salida[permutacion[j]]
                let siguiente = permutacion[j]
                permutacion[j] = j
                j = siguiente
            }
            salida[j] = temporal
            permutacion[j] = j
        }
        return salida
    }

    /// Todo lo derivado de la biblioteca, calculado UNA vez
    /// por render: antes `juegos` se ordenaba (comparador
    /// localizado) en cada acceso —contenido, rail, vista
    /// actual— y cada chip recalculaba cuentas filtrando
    /// los visibles, con biblioteca de hasta 10.000 juegos
    /// y la Tienda publicando durante escaneo/construcción.
    private struct Resumen {
        var juegos: [JuegoBiblioteca]
        var visiblesVacio: Bool
        var visiblesCount: Int
        var puedeConstruirTodo: Bool
        var huerfanosOcultos: Int
        var chips: [Filtro]
        var cuentas: [Filtro: Int]
        var filtro: Filtro
        var continuar: JuegoBiblioteca?
        var nuevos: [JuegoBiblioteca]
    }

    private var resumen: Resumen {
        // Una pasada (r156-07.2): visibles
        // filtraba la biblioteca entera
        // (10 000, con hash de huérfano por
        // juego) y la pasada de cuentas la
        // recorría otra vez por render. Se
        // recogen los visibles contando, en
        // el mismo orden y con el mismo
        // corte de huérfanos.
        // Compartidos sin huérfanos que
        // ocultar (r182-07.1): en el caso
        // normal se reservaba para los
        // 10 000 y se copiaba cada juego
        // a visiblesAhora en cada render
        // aunque nadie se descartara.
        // Solo se copia cuando de verdad
        // se descarta alguno; mismos
        // visibles, cuentas y Continuar.
        let hayHuerfanos =
            !tienda.idsHuerfanos.isEmpty
        let descartaHuerfanos = hayHuerfanos
            && !mostrarHuerfanos
        var visiblesAhora: [JuegoBiblioteca] =
            descartaHuerfanos ? [] : tienda.biblioteca
        if descartaHuerfanos {
            visiblesAhora.reserveCapacity(
                tienda.biblioteca.count)
        }
        // Contadores directos (r155-07.4):
        // el diccionario pagaba dos hash de
        // clave por juego y render (10 000);
        // se construye una vez al final con
        // las mismas claves presentes.
        var cuentaTodos = 0
        var cuentaConstruyendo = 0
        var cuentaListos = 0
        var cuentaFalta = 0
        var cuentaSinPerfil = 0
        // Cabecera y huérfanos en esta pasada
        // (r150-07.3, r150-07.4): cabecera
        // refiltraba los visibles tres veces por
        // render (hayJuegos/varios/puede) y el
        // conteo de huérfanos refiltraba la
        // biblioteca entera al final del resumen.
        var puedeConstruirTodo = false
        var huerfanosEnVisibles = 0
        // Candidato por índice (r156-07.2):
        // copiar el JuegoBiblioteca entero
        // en cada mejora (fechas en orden
        // creciente: 10 000 copias por
        // render) sobraba; se guarda dónde
        // está en visiblesAhora.
        var continuarIndice: Int?
        var continuarJugado: Date?
        // Sin huérfanos no hay hash que
        // pagar (r157-07.5): contains
        // hasheaba el id de los 10 000
        // juegos por render aunque el
        // conjunto estuviera vacío, que
        // es lo normal. Mismo corte.
        // Por índices (r195-07.4):
        // enumerated copiaba cada
        // JuegoBiblioteca por render
        // (10 000) para leer id/estado/
        // perfil/fecha; la copia solo
        // hace falta al recoger visibles.
        for indiceBiblioteca
            in tienda.biblioteca.indices {
            if hayHuerfanos, !mostrarHuerfanos,
               tienda.idsHuerfanos.contains(
                   tienda.biblioteca[indiceBiblioteca].id) {
                continue
            }
            if descartaHuerfanos {
                visiblesAhora.append(
                    tienda.biblioteca[indiceBiblioteca])
            }
            // Conteo directo (r153-07.4):
            // Filtro.allCases construía el array
            // de 5 por juego (hasta 10 000) y
            // enFiltro se juzgaba cinco veces por
            // render. Los estados son disjuntos
            // (ver enFiltro): todos siempre, y
            // como mucho uno de construyendo/
            // listos/falta/sinPerfil.
            cuentaTodos += 1
            let estadoJuego =
                tienda.biblioteca[indiceBiblioteca].estado
            if estadoJuego == .construyendo {
                cuentaConstruyendo += 1
            } else if estadoJuego == .listo {
                cuentaListos += 1
            } else if tienda.biblioteca[indiceBiblioteca]
                        .tienePerfil {
                cuentaFalta += 1
                if estadoJuego != .versionNoProbada {
                    puedeConstruirTodo = true
                }
            } else {
                cuentaSinPerfil += 1
            }
            if hayHuerfanos, mostrarHuerfanos,
               tienda.idsHuerfanos.contains(
                   tienda.biblioteca[indiceBiblioteca].id) {
                huerfanosEnVisibles += 1
            }
            if estadoJuego == .listo,
               let jugado = tienda
                   .biblioteca[indiceBiblioteca]
                   .ultimoJugado {
                // Empate de fecha con desempate
                // (r261-07.1): mandaba el primero
                // en el orden guardado de la
                // biblioteca, que antes del
                // primer escaneo (o restaurado)
                // no es el de nombre y cambiaba
                // el «Continuar» enseñado entre
                // arranques. Como el orden
                // «Último jugado»: nombre y,
                // a igual clave, title ID.
                let gana: Bool
                if let previo = continuarJugado,
                   let indicePrevio = continuarIndice {
                    if jugado != previo {
                        gana = jugado > previo
                    } else {
                        let claveNueva = claveNombreJava(
                            tienda.biblioteca[
                                indiceBiblioteca]
                                .catalogo.nombre)
                        let clavePrevia = claveNombreJava(
                            visiblesAhora[indicePrevio]
                                .catalogo.nombre)
                        gana = claveNueva != clavePrevia
                            ? claveNueva
                                .lexicographicallyPrecedes(
                                    clavePrevia)
                            : antesUTF16(
                                tienda.biblioteca[
                                    indiceBiblioteca].id,
                                visiblesAhora[
                                    indicePrevio].id)
                    }
                } else {
                    gana = true
                }
                if gana {
                    continuarJugado = jugado
                    continuarIndice = descartaHuerfanos
                        ? visiblesAhora.count - 1
                        : indiceBiblioteca
                }
            }
        }
        // Chips de HomeFilters.chips y filtro mostrado
        // (HomeFilters.shown): un filtro cuyo chip
        // desapareció vuelve a Todos.
        // Chips directos (r154-07.3): el
        // array literal con filter y
        // Filtro.allCases con filter se
        // construían en cada render. Mismo
        // orden que allCases y mismo corte:
        // sin construyendo y con menos de
        // dos estados, no hay chips.
        let estados = (cuentaListos > 0 ? 1 : 0)
            + (cuentaFalta > 0 ? 1 : 0)
            + (cuentaSinPerfil > 0 ? 1 : 0)
        var chips: [Filtro] = []
        if cuentaConstruyendo > 0 || estados >= 2 {
            chips.append(.todos)
            if cuentaConstruyendo > 0 {
                chips.append(.construyendo)
            }
            if cuentaListos > 0 {
                chips.append(.listos)
            }
            if cuentaFalta > 0 {
                chips.append(.faltaConstruir)
            }
            if cuentaSinPerfil > 0 {
                chips.append(.sinPerfil)
            }
        }
        // Cuentas solo si hay chips
        // (r158-07.9): el diccionario se
        // construía en cada render aunque
        // sin chips nadie lo mirara (los
        // chips son su único lector).
        var cuentas: [Filtro: Int] = [:]
        if !chips.isEmpty {
            if cuentaTodos > 0 {
                cuentas[.todos] = cuentaTodos
            }
            if cuentaConstruyendo > 0 {
                cuentas[.construyendo] =
                    cuentaConstruyendo
            }
            if cuentaListos > 0 {
                cuentas[.listos] = cuentaListos
            }
            if cuentaFalta > 0 {
                cuentas[.faltaConstruir] = cuentaFalta
            }
            if cuentaSinPerfil > 0 {
                cuentas[.sinPerfil] = cuentaSinPerfil
            }
        }
        let filtroMostrado = chips.contains(filtro) ? filtro : .todos
        // Buscar es solo por nombre, como el Find del
        // original: trim() de Java y contains sobre
        // toLowerCase(ROOT), literal — el recorte Unicode
        // quitaba un NBSP que allí queda y la búsqueda
        // localizada casaba acentos/caja de otro locale
        // que allí no casan (r57).
        let recortadaTexto = ModKits.recortarJava(
            consultaAcotada(busqueda))
        let texto = recortadaTexto.utf8.allSatisfy({
                $0 < 128 && !(65...90).contains($0)
            }) ? recortadaTexto
            : recortadaTexto.lowercased()
        // KMP de bytes con texto ASCII
        // (r199-07.2): range(of:literal)
        // buscaba por grafemas en el nombre
        // de cada visible (hasta 10 000) por
        // tecla. Un patrón ASCII solo casa
        // como bytes ASCII en el nombre ya
        // en minúsculas, como el literal;
        // fuera de ASCII manda range.
        let patronTexto: [UInt8] =
            !texto.isEmpty
                && texto.utf8.allSatisfy({ $0 < 128 })
                ? Array(texto.utf8) : []
        var falloTexto = [Int](
            repeating: 0, count: patronTexto.count)
        if patronTexto.count > 1 {
            var largo = 0
            var i = 1
            while i < patronTexto.count {
                if patronTexto[i]
                    == patronTexto[largo] {
                    largo += 1
                    falloTexto[i] = largo
                    i += 1
                } else if largo > 0 {
                    largo = falloTexto[largo - 1]
                } else {
                    i += 1
                }
            }
        }
        func nombreCasa(_ nombre: String) -> Bool {
            let bajo = Self.nombreMinusculas(nombre)
            if patronTexto.isEmpty {
                return bajo.range(
                    of: texto, options: .literal)
                    != nil
            }
            var estado = 0
            for byte in bajo.utf8 {
                while estado > 0,
                      byte != patronTexto[estado] {
                    estado = falloTexto[estado - 1]
                }
                if byte == patronTexto[estado] {
                    estado += 1
                    if estado == patronTexto.count {
                        return true
                    }
                }
            }
            return false
        }
        // Cuentas de los chips dentro de la
        // búsqueda (r256-07.5): enseñaban el
        // total de la biblioteca y al tocar
        // «Listos 10» buscando salían los 2
        // que casan, contra los chips del
        // Catálogo, que cuentan dentro de
        // la búsqueda. Los chips que hay
        // siguen saliendo del total: un
        // filtro sin resultados en la
        // búsqueda se queda con su 0 y no
        // resetea a Todos.
        if !texto.isEmpty, !chips.isEmpty {
            var enBusqueda: [Filtro: Int] = [:]
            for opcion in chips {
                enBusqueda[opcion] = 0
            }
            for indiceVisible in visiblesAhora.indices
            where nombreCasa(
                visiblesAhora[indiceVisible]
                    .catalogo.nombre) {
                enBusqueda[.todos, default: 0] += 1
                let estadoVisible =
                    visiblesAhora[indiceVisible].estado
                if estadoVisible == .construyendo {
                    enBusqueda[.construyendo,
                               default: 0] += 1
                } else if estadoVisible == .listo {
                    enBusqueda[.listos, default: 0] += 1
                } else if visiblesAhora[indiceVisible]
                            .tienePerfil {
                    enBusqueda[.faltaConstruir,
                               default: 0] += 1
                } else {
                    enBusqueda[.sinPerfil,
                               default: 0] += 1
                }
            }
            cuentas = enBusqueda
        }
        let juegos: [JuegoBiblioteca]
        var nuevosTodos: [JuegoBiblioteca] = []
        if filtroMostrado != .todos {
            // Una pasada (r157-07.1): con
            // búsqueda y filtro se filtraba
            // dos veces —base por nombre y
            // luego por filtro, copiando los
            // que pasaban el nombre (hasta
            // 10 000) por render—. Mismo
            // conjunto y orden; enFiltro
            // primero, que es barato.
            if texto.isEmpty {
                // Por índices (r198-07.4): el
                // filter copiaba cada juego
                // visible (hasta 10 000) por
                // render para leer estado y
                // perfil; la copia solo al
                // pasar el filtro.
                var filtrados: [JuegoBiblioteca] = []
                // Con reserva (r204-07.6):
                // filtrados crecía realojando
                // y copiando los juegos ya
                // recogidos (hasta 10 000)
                // en cada render; el tope es
                // los visibles. Misma lista.
                filtrados.reserveCapacity(
                    visiblesAhora.count)
                for indiceVisible
                    in visiblesAhora.indices
                where enFiltro(
                        estado: visiblesAhora[indiceVisible]
                            .estado,
                        tienePerfil:
                            visiblesAhora[indiceVisible]
                                .tienePerfil,
                        filtroMostrado) {
                    filtrados.append(
                        visiblesAhora[indiceVisible])
                }
                juegos = ordenados(filtrados)
            } else {
                var filtrados: [JuegoBiblioteca] = []
                filtrados.reserveCapacity(
                    visiblesAhora.count)
                // Por índices (r195-07.4): la
                // copia solo al pasar filtro y
                // nombre. Mismo conjunto/orden.
                for indiceVisible
                    in visiblesAhora.indices
                where enFiltro(
                        estado: visiblesAhora[indiceVisible]
                            .estado,
                        tienePerfil:
                            visiblesAhora[indiceVisible]
                                .tienePerfil,
                        filtroMostrado)
                    && nombreCasa(
                        visiblesAhora[indiceVisible]
                            .catalogo.nombre) {
                    filtrados.append(
                        visiblesAhora[indiceVisible])
                }
                juegos = ordenados(filtrados)
            }
        } else {
            // Sin búsqueda, sin copia
            // (r153-07.5): filter copiaba los
            // visibles enteros (hasta
            // 10 000) en cada render aunque
            // el texto vacío dejaba pasar
            // todos. El array compartido no
            // se muta abajo.
            // Por índices (r198-07.5): el
            // filter de búsqueda copiaba
            // cada juego visible (hasta
            // 10 000) por tecla para leer
            // su nombre; la copia solo al
            // casar.
            let base: [JuegoBiblioteca]
            if texto.isEmpty {
                base = visiblesAhora
            } else {
                var filtrados: [JuegoBiblioteca] = []
                filtrados.reserveCapacity(
                    visiblesAhora.count)
                for indiceVisible
                    in visiblesAhora.indices
                where nombreCasa(
                        visiblesAhora[indiceVisible]
                            .catalogo.nombre) {
                    filtrados.append(
                        visiblesAhora[indiceVisible])
                }
                base = filtrados
            }
            // Todos (LibrarySort.all): construyendo primero,
            // tal cual vienen; después Listos, Falta construir
            // y Sin perfil, cada grupo ordenado si agrupado,
            // o una sola lista ordenada si no.
            // Grupos en una pasada (r150-07.4):
            // cuatro filter recorrían la base
            // (hasta 10 000) por render. Los
            // grupos son disjuntos y el orden
            // dentro de cada uno es el de la
            // base, como con los filter.
            // Grupos por índices (r181-07.3):
            // cada juego se copiaba a su grupo,
            // otra vez a la salida de
            // restoYNuevosDe (con el literal de
            // tres grupos reteniendo los tres
            // arrays) y otra vez al anexar el
            // resto tras construyendo: tres
            // copias de hasta 10 000 por
            // render. Se reparte por índices
            // de la base y se materializa una
            // sola vez en el orden final;
            // misma lista y mismos nuevos.
            var construyendo: [Int] = []
            var listos: [Int] = []
            var falta: [Int] = []
            var sinPerfil: [Int] = []
            // Reparto directo (r154-07.3):
            // enFiltro se juzgaba hasta cuatro
            // veces por juego (10 000) y render,
            // como las cuentas de r153-07.4.
            // Los estados son disjuntos (ver
            // enFiltro): construyendo, listo,
            // con perfil falta, sin perfil el
            // resto; mismo grupo para cada
            // juego, en el orden de la base.
            // Por índices (r195-07.4).
            for indice in base.indices {
                if base[indice].estado == .construyendo {
                    construyendo.append(indice)
                } else if base[indice].estado == .listo {
                    listos.append(indice)
                } else if base[indice].tienePerfil {
                    falta.append(indice)
                } else {
                    sinPerfil.append(indice)
                }
            }
            // Sin agrupar se ordena una sola vez
            // (r149-07.3): cada grupo se ordenaba y
            // la lista entera se volvía a ordenar.
            // Los grupos son disjuntos y sorted es
            // estable, así que concatenar sin
            // ordenar y ordenar una vez da la
            // misma lista, empates incluidos.
            // Sin dedup (r160-07.1): el conjunto de
            // vistos hasheaba el id de los 10 000
            // juegos en cada render de Todos, pero
            // los grupos son disjuntos por estado y
            // la biblioteca no trae ids repetidos
            // (sinDuplicados al cargar y al escanear),
            // así que nunca quitaba ninguno.
            // Nuevos al recoger el resto
            // (r156-07.3): un filter posterior
            // recorría los 10 000 juegos ya
            // ordenados por render solo para
            // quedarse con los nuevos, que son
            // un subconjunto del resto en su
            // mismo orden.
            let ahora = Date()
            // Nuevos solo si se enseñan
            // (r158-07.9): con un filtro
            // puesto se recogían igual
            // (edad por candidato) y al
            // final se descartaban.
            let recogerNuevos = texto.isEmpty
                && filtroMostrado == .todos
            var nuevosIndices: [Int] = []
            func recogerNuevosDe(_ indices: [Int]) {
                guard recogerNuevos else { return }
                for indice in indices {
                    // Campos por índice
                    // (r198-07.6): el juego
                    // entero se copiaba por
                    // candidato a nuevo (hasta
                    // 10 000) en cada render.
                    if base[indice].tienePerfil,
                       base[indice].estado != .construyendo,
                       base[indice].ultimoJugado == nil {
                        let edad = ahora
                            .timeIntervalSince(
                                base[indice].fechaAnadido)
                        if edad >= 0,
                           edad < 14 * 24 * 60 * 60 {
                            nuevosIndices.append(indice)
                        }
                    }
                }
            }
            func ordenadosIndices(
                _ indices: [Int]) -> [Int] {
                self.indicesOrdenados(
                    cantidad: indices.count,
                    indice: { indices[$0] },
                    nombre: {
                        base[$0].catalogo.nombre
                    },
                    id: { base[$0].id },
                    primariaDe: { i, orden in
                        Self.clavePrimaria(
                            ultimoJugado:
                                base[i].ultimoJugado,
                            fechaAnadido:
                                base[i].fechaAnadido,
                            tiempoJugadoSegundos:
                                base[i]
                                    .tiempoJugadoSegundos,
                            orden: orden)
                    })
            }
            let resto: [Int]
            if agrupado {
                var ordenado: [Int] = []
                ordenado.reserveCapacity(
                    listos.count + falta.count
                        + sinPerfil.count)
                ordenado.append(
                    contentsOf: ordenadosIndices(listos))
                ordenado.append(
                    contentsOf: ordenadosIndices(falta))
                ordenado.append(
                    contentsOf: ordenadosIndices(sinPerfil))
                recogerNuevosDe(ordenado)
                resto = ordenado
            } else {
                var sinOrdenar: [Int] = []
                sinOrdenar.reserveCapacity(
                    listos.count + falta.count
                        + sinPerfil.count)
                sinOrdenar.append(contentsOf: listos)
                sinOrdenar.append(contentsOf: falta)
                sinOrdenar.append(contentsOf: sinPerfil)
                recogerNuevosDe(sinOrdenar)
                resto = ordenadosIndices(sinOrdenar)
                if recogerNuevos,
                   !nuevosIndices.isEmpty {
                    // Sin reordenar los nuevos
                    // (r183-07.4): se ordenaban
                    // otra vez con el mismo
                    // criterio, recalculando
                    // sus claves de nombre, solo
                    // para quedar en el orden
                    // que ya tienen dentro del
                    // resto ordenado (sorted es
                    // estable y parten del mismo
                    // orden sin ordenar). Se
                    // filtran del resto.
                    // Mismos nuevos y orden.
                    var esNuevo = [Bool](
                        repeating: false,
                        count: base.count)
                    for indice in nuevosIndices {
                        esNuevo[indice] = true
                    }
                    nuevosIndices = resto.filter {
                        esNuevo[$0]
                    }
                }
            }
            nuevosTodos = nuevosIndices.map { base[$0] }
            // Materializar una sola vez, en el
            // orden final: construyendo tal
            // cual viene y luego el resto.
            var todos: [JuegoBiblioteca] = []
            todos.reserveCapacity(base.count)
            for indice in construyendo {
                todos.append(base[indice])
            }
            for indice in resto {
                todos.append(base[indice])
            }
            juegos = todos
        }
        // Nuevo (sección New de la biblioteca del
        // original): los mismos que llevan la marca
        // «Nuevo» en la tarjeta (HomeOrder.isNew +
        // Library.isNew: vistos hace menos de 14 días,
        // nunca arrancados, con perfil y sin
        // construir), en el orden de la biblioteca,
        // solo en Todos y sin búsqueda como Continuar.
        // Recogidos en el dedup (r156-07.3).
        let nuevos: [JuegoBiblioteca] =
            filtroMostrado == .todos && texto.isEmpty
            ? nuevosTodos : []
        // Continuar (Library.lastPlayed): el listo jugado más
        // recientemente, solo en Todos y sin búsqueda.
        // Candidato de la pasada de cuentas
        // (r150-07.4): filter+max recorría los
        // visibles otra vez; en empate manda
        // el nombre y el title ID
        // (r261-07.1), no el orden guardado.
        let continuar: JuegoBiblioteca? =
            filtroMostrado == .todos && texto.isEmpty
            ? continuarIndice.map { visiblesAhora[$0] }
            : nil
        return Resumen(
            juegos: juegos,
            visiblesVacio: visiblesAhora.isEmpty,
            visiblesCount: visiblesAhora.count,
            puedeConstruirTodo: puedeConstruirTodo,
            // Ocultos: biblioteca menos visibles
            // (visibles ya los excluye); mostrados:
            // los contados en la pasada.
            huerfanosOcultos: mostrarHuerfanos
                ? huerfanosEnVisibles
                : tienda.biblioteca.count
                    - visiblesAhora.count,
            chips: chips, cuentas: cuentas,
            filtro: filtroMostrado, continuar: continuar,
            nuevos: nuevos)
    }

    var body: some View {
        let r = resumen
        let tema = self.tema  // una vez (r158-07.4)
        return NavigationStack {
            ScrollViewReader { lector in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        cabecera(r)
                        if buscando { buscador }
                        if tienda.escaneando {
                            // En columna en
                            // tamaños accesibles
                            // (r258-08.4), como
                            // SenalEscaneo.
                            let disposicionEscaneo =
                                tamanoTexto
                                    .isAccessibilitySize
                                ? AnyLayout(
                                    VStackLayout(
                                        alignment:
                                            .leading,
                                        spacing: 8))
                                : AnyLayout(
                                    HStackLayout(
                                        spacing: 8))
                            disposicionEscaneo {
                                ProgressView()
                                Text("Escaneando tu carpeta de juegos…")
                                    .foregroundStyle(tema.texto2)
                            }
                            .accessibilityElement(
                                children: .combine)
                            .accessibilityLabel(
                                "Escaneando tu carpeta de juegos")
                        }
                        if constructor.esperandoPermiso
                            || constructor.enMarcha {
                            tarjetaConstruccion
                        }
                        if let error = tienda.errorEscaneo {
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(tema.peligro)
                        }
                        if let avisoEscaneo = tienda.avisoEscaneo {
                            Text(avisoEscaneo)
                                .font(.subheadline)
                                .foregroundStyle(tema.texto2)
                        }
                        if tienda.configuracion.carpetaElegida {
                            filtros(r)
                        }
                        contenido(r)
                    }
                    .padding(16)
                }
                // El buscador propio no es searchable: sin
                // esto, desplazar la lista no plegaba el
                // teclado y solo «Cancelar» lo cerraba,
                // perdiendo la búsqueda (r91).
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .trailing) {
                    // Rail del original: orden A-Z, 24 juegos o más,
                    // sin búsqueda, en vistas que desplazan (no las
                    // de tira) y no en Todos agrupado, que son tres
                    // tandas A-Z seguidas y el rail no se leería.
                    if orden == .nombre, r.juegos.count >= 24,
                       // trim() de Java como la búsqueda: un
                       // NBSP solo es búsqueda allí y el
                       // rail salía sobre la lista filtrada
                       // (r60). Solo con orden A-Z y
                       // 24 juegos se recorta, como
                       // antes por cortocircuito.
                       ModKits.recorteJavaVacio(
                           consultaAcotada(busqueda)), // r219-07.4
                       vista == .cuadricula || vista == .compacta
                            || vista == .caratulas,
                       r.filtro != .todos || !agrupado {
                        railLetras(lector: lector, juegos: r.juegos)
                    }
                }
            }
            .background(tema.fondo)
            .navigationBarHidden(true)
            .navigationDestination(item: $paginaJuegoID) { id in
                JuegoView(juegoID: id).id(id) // estado por juego (r67)
            }
            .onAppear {
                if let guardada = Vista(rawValue: tienda.ajustes.vistaInicio) {
                    vista = guardada
                }
                // Orden guardado artesanal (r219-07.5):
                // @AppStorage retenía una cadena de
                // megas restaurada y se comparaba en
                // cada render cayendo a «último jugado»;
                // se repone el defecto que ya se pintaba.
                if Orden(rawValue: ordenGuardado) == nil {
                    ordenGuardado = Orden.jugado.rawValue
                }
            }
            .onChange(of: vista) { _, nueva in
                tienda.ajustes.vistaInicio = nueva.rawValue
            }
            .onChange(of: tienda.ajustes.vistaInicio) { _, nueva in
                // Elegida en Ajustes (hoja sobre la
                // biblioteca): el original la enseña al
                // momento (Library.chooseView) y aquí
                // onAppear no vuelve a correr al cerrar
                // la hoja, así que el selector parecía
                // no hacer nada hasta reabrir la app.
                if let elegida = Vista(rawValue: nueva),
                   elegida != vista {
                    vista = elegida
                }
            }
            .onChange(of: r.chips) { _, chips in
                // Si el chip elegido desaparece (p. ej. ya
                // no queda ninguno por construir), el
                // filtro mostrado era Todos pero el estado
                // seguía puesto: al reaparecer el chip se
                // reaplicaba solo, sin toque del jugador
                // (r35).
                if !chips.contains(filtro) { filtro = .todos }
            }
            .fullScreenCover(isPresented: $jugando) { VentanaJuegoView() }
            .onChange(of: jugando) { _, ahora in
                // Al cerrar la ventana, la sesión se guarda entera
                // (TiempoJugado), igual que desde la página del juego.
                if !ahora { TiempoJugado.compartido.detener() }
            }
            .alert("Quitar de la biblioteca",
                   isPresented: Binding(
                        get: { confirmarQuitar != nil },
                        set: { if !$0 { confirmarQuitar = nil } })) {
                Button("Cancelar", role: .cancel) {}
                Button("Quitar", role: .destructive) {
                    if let juego = confirmarQuitar {
                        tienda.quitarDeBiblioteca(id: juego.id)
                    }
                    confirmarQuitar = nil
                    // La tarjeta quitada
                    // desaparece (r258-07.2),
                    // gemelo de la página de
                    // r254-07.4: el foco va a
                    // la cabecera, que queda
                    // siempre.
                    focoVozBiblioteca =
                        "cabecera-biblioteca"
                }
            } message: {
                Text("«\(confirmarQuitar?.catalogo.nombre ?? "")» ya no se "
                     + "encontró en tu carpeta. Se quita de la biblioteca "
                     + "con sus ajustes y su escenificado de mods/trucos; "
                     + "no se borra ningún archivo tuyo ni su partida "
                     + "guardada: sus copias en importadas y su kit .pnk "
                     + "registrado quedan en el iPhone, y al quitarlo se "
                     + "te dirá exactamente qué queda.")
            }
            .sheet(isPresented: $mostrandoAyuda) { AyudaBibliotecaView() }
            .sheet(isPresented: $mostrandoAjustes) { AjustesView(esHoja: true) }
            .alert("Peanuts Native", isPresented: Binding(
                        get: { aviso != nil },
                        set: { if !$0 { aviso = nil } })) {
                Button("Vale", role: .cancel) {}
            } message: { Text(aviso ?? "") }
            .alert("Construir igualmente",
                   isPresented: Binding(
                        get: { confirmarConstruirIgualmente != nil },
                        set: { if !$0 { confirmarConstruirIgualmente = nil } })) {
                Button("Cancelar", role: .cancel) {}
                Button("Construir igualmente") { avisoMotor(confirmarConstruirIgualmente) }
            } message: {
                Text(mensajeVersionNoProbada)
            }
            .fileImporter(isPresented: $eligiendoCarpeta,
                          allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { resultado in
                switch resultado {
                case .success(let urls):
                    if let url = urls.first {
                        tienda.registrarCarpetaJuegos(url)
                    } else {
                        aviso = "El selector no devolvió ninguna carpeta. "
                            + "Inténtalo de nuevo."
                    }
                case .failure(let error):
                    aviso = mensajeErrorSelector(error, que: "la carpeta de juegos")
                }
            }
            .refreshable { tienda.escanear() }
            // Error/aviso de escaneo en línea: aparecían
            // en silencio y con VoiceOver solo se
            // encontraban recorriendo la pantalla tras
            // el escaneo (r88). La alerta global ya se
            // anuncia sola; esto es lo que no es alerta.
            .onChange(of: tienda.errorEscaneo) { _, nuevo in
                if let nuevo {
                    AccessibilityNotification
                        .Announcement(nuevo).post()
                }
            }
            .onChange(of: tienda.avisoEscaneo) { _, nuevo in
                if let nuevo {
                    AccessibilityNotification
                        .Announcement(nuevo).post()
                }
            }
            // Fin de la construcción anunciado
            // también en Biblioteca (r240-08.8):
            // la tarjeta desaparece al terminar y
            // el anuncio solo vivía en la tarjeta
            // del área Construir; quien respondió
            // el permiso aquí y se quedó, no oía
            // si terminó, falló o espera otro sí.
            // Con la página de un juego empujada
            // manda aquella tarjeta, sin duplicar.
            .onChange(of: constructor.estado) {
                _, nuevo in
                guard paginaJuegoID == nil else {
                    return
                }
                // Foco de la tarjeta (r251-08.3):
                // «Permitir»/«No descargar nada»
                // desaparecen al responder; si el
                // foco seguía en ellos va al
                // progreso, o a la cabecera si la
                // tarjeta entera se va (error o
                // cancelada). Si espera otro
                // permiso, los botones siguen.
                if focoVozBiblioteca
                    == "permiso-kit-biblioteca"
                    || focoVozBiblioteca
                        == "no-descargar-biblioteca" {
                    switch nuevo {
                    case .enMarcha, .enCola:
                        focoVozBiblioteca =
                            "progreso-biblioteca"
                    case .esperandoPermisoKit:
                        break
                    default:
                        focoVozBiblioteca =
                            "cabecera-biblioteca"
                    }
                }
                // Con el juego (r262-08.3),
                // como la tarjeta.
                let deJuego = constructor
                    .nombreJuego.isEmpty ? ""
                    : " de "
                        + constructor.nombreJuego
                let texto: String? = switch nuevo {
                case .listo:
                    "Construcción\(deJuego) lista "
                        + "para jugar."
                case .error:
                    "La construcción\(deJuego) ha "
                        + "fallado. "
                        + constructor.detalle
                case .esperandoPermisoKit:
                    "La construcción\(deJuego) "
                        + "espera tu permiso para "
                        + "descargar el kit."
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
    }

    private var mensajeVersionNoProbada: String {
        guard let juego = confirmarConstruirIgualmente else { return "" }
        let probada = juego.catalogo
            .textoVersionesPantalla.map {
                "la probada es " + $0
            } ?? "no hay una versión probada registrada"
        return "Tu copia de «\(juego.catalogo.nombre)» es la versión "
            + "\(juego.versionDetectada ?? "desconocida") y \(probada). "
            + "Puede que no arranque o que dibuje mal."
    }

    /// Construcción en marcha o esperando el sí del kit,
    /// visible en Biblioteca (r92): antes solo se veía
    /// entrando en la página del juego y su área
    /// Construir, así que encolar desde aquí y quedarse
    /// en la biblioteca dejaba la cola parada en un
    /// permiso que nadie enseñaba. El sí/no se responde
    /// aquí con la misma guarda de trabajo mostrado de
    /// la tarjeta; el detalle y cancelar siguen en el
    /// área Construir de su página.
    private var tarjetaConstruccion: some View {
        // Tema una vez (r158-07.4), como
        // cabecera/rail (r157-07.9): cada
        // acceso pagaba cerrojo y
        // comparaciones de efectivo().
        let tema = self.tema
        return VStack(alignment: .leading, spacing: 10) {
            Label(constructor.esperandoPermiso
                      ? "La construcción espera tu permiso"
                      : "Construyendo en este iPhone",
                  systemImage: "hammer.fill")
                .font(.headline)
                .foregroundStyle(tema.texto)
                .accessibilityAddTraits(.isHeader) // r254-08.3
            if !constructor.nombreJuego.isEmpty {
                Text(constructor.nombreJuego)
                    .foregroundStyle(tema.texto2)
            }
            if constructor.enMarcha {
                ProgressView(
                    value: Double(constructor.porcentaje),
                    total: 100)
                    .accessibilityFocused(
                        $focoVozBiblioteca,
                        equals: "progreso-biblioteca")
                    // Etiqueta propia (r108-07.10): sin
                    // ella VoiceOver paraba en la barra
                    // con el porcentaje a secas y el
                    // texto de abajo lo repetía.
                    // Con el juego (r258-08.3),
                    // como el cancelar del
                    // feed: en el rotor todo
                    // era «Construcción» a
                    // secas.
                    .accessibilityLabel(
                        "Construcción"
                        + (constructor.nombreJuego
                            .isEmpty ? ""
                         : " de "
                            + constructor
                                .nombreJuego))
                    .accessibilityValue(
                        "\(constructor.porcentaje) %")
                Text("\(constructor.porcentaje) %"
                     + (constructor.enCola > 0
                        ? " · en cola: \(numeroEspanol(constructor.enCola))" // r279 (07-1)
                        : ""))
                    .font(.caption)
                    .foregroundStyle(tema.texto2)
                    .monospacedDigit()
                    // El % ya lo dice la barra; a
                    // VoiceOver solo le queda la cola.
                    .accessibilityHidden(
                        constructor.enCola == 0)
                    .accessibilityLabel(
                        constructor.enCola > 0
                            ? "en cola: \(numeroEspanol(constructor.enCola))" // r279 (07-1)
                            : "")
            }
            if constructor.esperandoPermiso {
                Text("Hace falta descargar el kit de "
                     + "construcción de este juego. Sin tu "
                     + "sí, la cola no sigue.")
                    .font(.subheadline)
                    .foregroundStyle(tema.texto2)
                Button("Permitir descargar kits de construcción") {
                    constructor.responderPermisoKit(permitir: true)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                // Con el juego (r258-08.3).
                .accessibilityLabel(
                    "Permitir descargar kits "
                    + "de construcción"
                    + (constructor.nombreJuego
                        .isEmpty ? ""
                     : " de "
                        + constructor.nombreJuego))
                .accessibilityFocused(
                    $focoVozBiblioteca,
                    equals: "permiso-kit-biblioteca")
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
                        + constructor.nombreJuego))
                .accessibilityFocused(
                    $focoVozBiblioteca,
                    equals: "no-descargar-biblioteca")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tema.tarjeta,
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .stroke(tema.bordeTarjeta))
    }

    // MARK: Cabecera (Find / Sort / View / Build all / FAQ / Settings)

    private func cabecera(_ r: Resumen) -> some View {
        // Tema y orden una vez (r157-07.9,
        // r157-07.10): cada acceso a tema
        // pagaba cerrojo y seis
        // comparaciones de la caché de
        // efectivo(), y orden reparseaba
        // su rawValue por opción del menú
        // y render. Mismos valores.
        let tema = self.tema
        let ordenActual = orden
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(tema.primario)
                    // Decorativa (r258-07.4):
                    // sin ocultar era una
                    // parada suelta antes del
                    // encabezado.
                    Image(systemName: "leaf.fill")
                        .accessibilityHidden(true)
                        // sobrePrimario (r248-07.1):
                        // hoja sobre primario daba
                        // 1,03-1,40:1 en todos los
                        // temas salvo Clasico claro
                        // (5,64:1) y la hoja casi no
                        // se veia; la pareja del
                        // primario da >=5,24:1.
                        .foregroundStyle(tema.sobrePrimario)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Peanuts Native")
                        .font(.headline)
                        // Encabezado del rotor
                        // (r255-07.3), gemelo de
                        // r254-07.1: la cabecera a
                        // mano no salía al saltar
                        // por encabezados.
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused(
                            $focoVozBiblioteca,
                            equals: "cabecera-biblioteca")
                        .foregroundStyle(tema.texto)
                    Text("peanuts-native-0.2.3-1")
                        .font(.caption)
                        .foregroundStyle(tema.texto2)
                }
                Spacer()
                if tienda.configuracion.carpetaElegida {
                    Button {
                        tienda.escanear()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(tema.acento)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    // Apagado escaneando (r234-07.2),
                    // como los demás «Volver a
                    // escanear»: repetir el toque
                    // cancelaba el escaneo en curso y
                    // lo empezaba de cero cada vez.
                    .disabled(tienda.escaneando)
                    .accessibilityLabel(
                        tienda.escaneando
                            ? "Volver a escanear: ya se "
                                + "está escaneando"
                            : "Volver a escanear")
                }
            }
            // HomeViews.tools (r68): sin juegos no hay
            // Buscar/Ordenar/Vista/Construir todo (eran
            // botones muertos o que solo avisaban);
            // Buscar/Ordenar desde dos juegos, Buscar
            // también con texto que limpiar, Construir
            // todo solo si construiría algo.
            // Del resumen (r150-07.3): visibles
            // refiltraba la biblioteca (hasta
            // 10 000) en cada acceso y la
            // cabecera lo tocaba tres veces por
            // render, contains incluido.
            let hayJuegos = r.visiblesCount > 0
            let varios = r.visiblesCount > 1
            let puedeConstruirTodo =
                r.puedeConstruirTodo
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if hayJuegos && (varios || !busqueda.isEmpty) {
                        botonCabecera("Buscar", icono: "magnifyingglass",
                                  tema: tema) {
                            buscando = true
                            // El campo nacía sin foco y había
                            // que tocarlo otra vez para teclear.
                            enfoqueBuscadorPendiente = true
                            focoBuscador = true
                        }
                        .accessibilityFocused(
                            $focoVozBiblioteca,
                            equals: "buscar")
                    }
                    if hayJuegos && varios {
                    Menu {
                        ForEach(Self.ordenes, id: \.self) { opcion in
                            Button { ordenGuardado = opcion.rawValue } label: {
                                if opcion == ordenActual {
                                    Label(opcion.etiqueta, systemImage: "checkmark")
                                } else { Text(opcion.etiqueta) }
                            }
                            .accessibilityAddTraits(
                                opcion == ordenActual
                                    ? AccessibilityTraits(
                                        [.isButton, .isSelected])
                                    : .isButton)
                        }
                        Divider()
                        // El interruptor del diálogo Sort del original.
                        Toggle("Mantener Listos, Falta construir y Sin perfil aparte",
                               isOn: $agrupado)
                    } label: { etiquetaCabecera("Ordenar", icono: "arrow.up.arrow.down", tema: tema) }
                    // Valor actual (r258-07.5): el
                    // menú solo se oía «Ordenar» y
                    // el orden puesto había que
                    // abrirlo para saberlo.
                    // Y el apartado por estado
                    // (r260-07.4): el valor de
                    // r258-07.5 solo decía el
                    // orden y el interruptor del
                    // menú no se oía sin abrirlo.
                    .accessibilityValue(
                        ordenActual.etiqueta
                        + (agrupado
                           ? ", con Listos, Falta "
                               + "construir y Sin "
                               + "perfil aparte"
                           : ", sin apartar por "
                               + "estado"))
                    }
                    if hayJuegos {
                    Menu {
                        ForEach(Self.vistas, id: \.self) { opcion in
                            Button { vista = opcion } label: {
                                if opcion == vista {
                                    Label(opcion.rawValue, systemImage: "checkmark")
                                } else { Text(opcion.rawValue) }
                            }
                            .accessibilityAddTraits(
                                opcion == vista
                                    ? AccessibilityTraits(
                                        [.isButton, .isSelected])
                                    : .isButton)
                        }
                        // Las columnas solo se cambiaban
                        // pellizcando la cuadrícula: sin
                        // pellizco (VoiceOver, una mano,
                        // motricidad) no había forma de
                        // llegar a ellas (r88). El pellizco
                        // del original se queda.
                        if vista == .cuadricula
                            || vista == .caratulas {
                            // Carátulas dibuja base+2 (r95):
                            // «ahora N» enseñaba la base y
                            // en pantalla había N+2.
                            let columnasVista =
                                vista == .caratulas
                                ? columnas + 2 : columnas
                            Divider()
                            Button {
                                tienda.ajustes
                                    .columnasBiblioteca =
                                    max(2, columnas - 1)
                            } label: {
                                Label("Menos columnas "
                                      + "(ahora \(columnasVista))",
                                      systemImage: "minus")
                            }
                            .disabled(columnas <= 2)
                            // Motivo en la etiqueta
                            // (r255-07.4), como
                            // r254-08.5: en el límite
                            // solo se oía en gris.
                            .accessibilityLabel(
                                columnas <= 2
                                ? "Menos columnas (ahora "
                                    + "\(columnasVista)): "
                                    + "ya es el mínimo"
                                : "Menos columnas (ahora "
                                    + "\(columnasVista))")
                            Button {
                                tienda.ajustes
                                    .columnasBiblioteca =
                                    min(6, columnas + 1)
                            } label: {
                                Label("Más columnas "
                                      + "(ahora \(columnasVista))",
                                      systemImage: "plus")
                            }
                            .disabled(columnas >= 6)
                            .accessibilityLabel(
                                columnas >= 6
                                ? "Más columnas (ahora "
                                    + "\(columnasVista)): "
                                    + "ya es el máximo"
                                : "Más columnas (ahora "
                                    + "\(columnasVista))")
                        }
                    } label: { etiquetaCabecera("Vista", icono: "square.grid.2x2", tema: tema) }
                    // Valor actual (r258-07.5),
                    // como Ordenar: la vista
                    // puesta no se oía sin abrir
                    // el menú.
                    // Y las columnas puestas
                    // (r260-07.4), como el
                    // apartado de Ordenar: en
                    // Cuadrícula/Carátulas el
                    // valor no decía cuántas hay.
                    .accessibilityValue(
                        vista.rawValue
                        + (vista == .cuadricula
                               || vista == .caratulas
                           ? ", \(vista == .caratulas ? columnas + 2 : columnas) columnas"
                           : ""))
                    }
                    if hayJuegos && puedeConstruirTodo {
                        botonCabecera("Construir todo", icono: "hammer",
                                  tema: tema) { construirTodo() }
                    }
                    botonCabecera("Ayuda", icono: "questionmark.circle",
                                  tema: tema) {
                        mostrandoAyuda = true
                    }
                    botonCabecera("Ajustes", icono: "gearshape",
                                  tema: tema) {
                        mostrandoAjustes = true
                    }
                }
            }
        }
    }

    private var buscador: some View {
        let tema = self.tema  // una vez (r158-07.4)
        // En columna en tamaños accesibles
        // (r254-07.2): campo, limpiar (44) y
        // «Cancelar» en una fila dejaban el
        // campo en una franja de pocos
        // caracteres; la lupa, decorativa,
        // solo sale en fila. En el resto,
        // la fila de siempre.
        let disposicion = tamanoTexto
            .isAccessibilitySize
            ? AnyLayout(VStackLayout(
                alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return disposicion {
            if !tamanoTexto.isAccessibilitySize {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(tema.texto2)
                    .accessibilityHidden(true)
            }
            // Find del original: «A game's name», solo el nombre.
            TextField("El nombre de un juego", text: $busqueda)
                .focused($focoBuscador)
                .accessibilityFocused(
                    $focoVozBiblioteca, equals: "campo")
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onChange(of: busqueda) { _, nuevo in
                    if nuevo.utf8.prefix(257).count > 256 {
                        busqueda = textoAcotado(nuevo, maximo: 256)
                    }
                }
            if !busqueda.isEmpty {
                Button {
                    busqueda = ""
                    focoVozBiblioteca = "campo"
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(tema.texto2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Limpiar búsqueda")
            }
            Button("Cancelar") {
                busqueda = ""
                buscando = false
                // El buscador entero desaparece
                // (r251-07.1): el foco vuelve a
                // «Buscar», de donde se abrió.
                focoVozBiblioteca = "buscar"
            }
            .foregroundStyle(tema.acento)
            // Objetivo 44 pt (r90): texto plano fuera de
            // Form medía ~22 pt de alto.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .padding(10)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tema.bordeTarjeta))
        .onAppear {
            if enfoqueBuscadorPendiente {
                enfoqueBuscadorPendiente = false
                focoBuscador = true
                // También el de VoiceOver
                // (r251-07.1): el teclado se
                // abría con el foco aún en
                // «Buscar», sobre la lista.
                focoVozBiblioteca = "campo"
            }
        }
    }

    private func etiquetaCabecera(
        _ titulo: String, icono: String,
        tema: TemaPeanuts) -> some View {
        Label(titulo, systemImage: icono)
            .font(.subheadline.bold())
            .foregroundStyle(tema.texto)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(tema.tarjeta, in: Capsule())
            .overlay(Capsule().stroke(tema.bordeTarjeta))
            // Objetivo 44 pt de alto (r89): la
            // píldora medía ~36 y es la navegación
            // principal; la cápsula se queda igual.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    private func botonCabecera(
        _ titulo: String, icono: String,
        tema: TemaPeanuts,
        accion: @escaping () -> Void) -> some View {
        Button(action: accion) {
            etiquetaCabecera(titulo, icono: icono,
                             tema: tema)
        }
    }

    /// Build all del original: encola cada juego con perfil que
    /// falta construir, uno tras otro en la cola del constructor.
    /// Sin claves/firmware avisa primero; los sin perfil y los de
    /// versión no probada no entran solos y se cuentan en el aviso.
    private func construirTodo() {
        // Disjuntos: Falta construir más Sin perfil (se cuentan como
        // saltados); quien ya construye no se reencola, y los
        // huérfanos ocultos no entran.
        // Un listo sin perfil (kit instalado) ya se juega:
        // contarlo como pendiente lo saltaba como «sin
        // perfil» y el aviso decía «Encolados: 0 de 1» de
        // un juego que no falta construir (r33).
        // Una pasada y guardas primero
        // (r156-07.4): pendientes filtraba
        // los visibles (10 000) juzgando
        // enFiltro dos veces por juego y
        // copiando los pendientes, antes
        // incluso de las guardas de carpeta
        // y claves que devuelven sin usarlos.
        // Los pendientes son los disjuntos
        // de siempre: con perfil y sin
        // construir/listo, o sin perfil y
        // sin construir/listo (sinPerfil ya
        // excluye listo). Mismo orden, mismos
        // saltados y mismo aviso.
        if !tienda.configuracion.carpetaElegida {
            aviso = "Elige primero tu carpeta de juegos."
            return
        }
        if !tienda.clavesImportadas || !tienda.firmwareImportado {
            aviso = "Antes de construir hacen falta tus claves (prod.keys) "
                + "y tu firmware. Añádelos en Importar."
            return
        }
        var pendientes = 0
        var hayVisibles = false
        var encolados = 0
        // Solo los 20 que se enseñan
        // (r157-07.2): se construía el
        // nombre de cada saltado (hasta
        // 10 000 cadenas) para enseñar
        // 20 y contar el resto.
        // Autoclosure: ni la cadena de
        // los que no salen se construye.
        var saltados: [String] = []
        var saltadosCuenta = 0
        func saltado(
            _ texto: @autoclosure () -> String) {
            saltadosCuenta += 1
            if saltados.count < 20 {
                saltados.append(texto())
            }
        }
        var primerMotivo: String?
        let hayHuerfanos =
            !tienda.idsHuerfanos.isEmpty
        // Por índices (r195-07.4): la copia
        // solo al encolar. Mismo conteo.
        for indiceBiblioteca
            in tienda.biblioteca.indices {
            if hayHuerfanos, !mostrarHuerfanos,
               tienda.idsHuerfanos.contains(
                   tienda.biblioteca[indiceBiblioteca].id) {
                continue
            }
            hayVisibles = true
            guard tienda.biblioteca[indiceBiblioteca]
                      .estado != .construyendo,
                  tienda.biblioteca[indiceBiblioteca]
                      .estado != .listo
            else { continue }
            pendientes += 1
            // Ya encolado de un «Construir todo»
            // anterior (r234-07.1): su estado en la
            // biblioteca sigue sin ser construyendo
            // (solo el actual se sincroniza) y repetir
            // lo contaba saltado con «ya está en la
            // cola», como si no hubiera entrado.
            if constructor.yaEnCola(
                titleID: tienda.biblioteca[indiceBiblioteca]
                    .catalogo.titleID) {
                encolados += 1
                continue
            }
            if !tienda.biblioteca[indiceBiblioteca]
                    .tienePerfil {
                saltado("\(tienda.biblioteca[indiceBiblioteca].catalogo.nombre) (sin perfil)")
                continue
            }
            if tienda.biblioteca[indiceBiblioteca]
                   .estado == .versionNoProbada {
                saltado("\(tienda.biblioteca[indiceBiblioteca].catalogo.nombre) (versión no probada: "
                                + "constrúyelo desde su página)")
                continue
            }
            if let motivo = encolarConstruccion(
                   tienda.biblioteca[indiceBiblioteca]) {
                primerMotivo = primerMotivo ?? motivo
                saltado(tienda.biblioteca[indiceBiblioteca]
                            .catalogo.nombre)
            } else {
                encolados += 1
            }
        }
        if pendientes == 0 {
            aviso = hayVisibles
                ? "No falta construir ningún juego."
                : "No se encontró ningún juego en tu carpeta."
            return
        }
        aviso = "Encolados para construir: \(numeroEspanol(encolados)) de " // r267-07.1
            + "\(numeroEspanol(pendientes)). Los pasos están en el área Construir "
            + "de cada juego."
            // Acotado: con miles de juegos sin perfil el
            // aviso era una alerta de megabytes con todos
            // los nombres, que congelaba al presentarse.
            + (saltadosCuenta == 0 ? ""
               : " No entraron: "
                 + saltados.joined(separator: "; ")
                 + (saltadosCuenta > 20
                    ? " y \(numeroEspanol(saltadosCuenta - 20)) más" : "") // r267-07.1
                 + ".")
            + (primerMotivo.map { " Motivo: \($0)" } ?? "")
    }

    /// Encola un juego en el constructor real (el mismo de la página
    /// del juego); nil si entró, el motivo en español si no.
    @discardableResult
    private func encolarConstruccion(_ juego: JuegoBiblioteca) -> String? {
        // Solo Jugar necesita el entorno. Guardarlo en el puente
        // para cada juego retenía todas las copias durante el
        // proceso, aunque el constructor no las consulta.
        return ConstructorJuego.compartido.construir(
            juego: juego, tienda: tienda)
    }

    private func avisoMotor(_ juego: JuegoBiblioteca? = nil) {
        guard let juego else {
            aviso = "Elige un juego de tu biblioteca para construirlo."
            return
        }
        aviso = encolarConstruccion(juego)
            ?? "Construcción en cola en este iPhone. Los pasos están en "
                + "el área Construir de su página."
    }

    /// Toque en una tarjeta, como el original: jugar o construir.
    private func accionPrincipal(_ juego: JuegoBiblioteca) {
        // Doble toque mientras la ventana se presenta: el
        // segundo resincronizaba mods/trucos y dejaba un
        // aviso falso («ya está preparado») bajo la ventana.
        guard !jugando else { return }
        if juego.estaListo {
            // Jugar de verdad, igual que en la página del juego:
            // sincronizar mods/trucos/companion antes de leer el
            // entorno (antes la biblioteca arrancaba con el
            // overlay viejo y sin filtrar el internet de Local),
            // y no arrancar si esa sincronización falló.
            let sincronizado = [
                ModsYTrucosAplicados.sincronizarMods(
                    tienda: tienda, juegoID: juego.id),
                ModsYTrucosAplicados.sincronizarTrucos(
                    tienda: tienda, juegoID: juego.id),
                CompanionRuntime.sincronizarLineaArranque(
                    tienda: tienda, juegoID: juego.id),
            ]
            if let motivo = ModsYTrucosAplicados
                .motivoNoAplicado(sincronizado) {
                aviso = motivo
                return
            }
            // Índice, no escaneo
            // (r184-07.5): first recorría
            // los hasta 10 000 juegos al
            // jugar desde Biblioteca, como
            // ya no hace la página
            // (r183-07.1). Mismo juego.
            let juegoFresco = tienda.juego(
                id: juego.id) ?? juego
            let env: String = CatalogoInterruptores.fusionando(
                entornoExtra: juegoFresco.ajustes.entornoExtra,
                sobre: CatalogoInterruptores.envTxt(
                    global: tienda.ajustes.interruptoresGlobales,
                    juego: juegoFresco.ajustes.interruptores),
                amiibo: juegoFresco.ajustes.amiiboEfectivo(
                    global: tienda.ajustes.amiiboGlobal),
                titleID: juegoFresco.catalogo.titleID)
            // Hora concreta, CRT y DRS por rango antes de las líneas
            // del jugador, que ganan (settingsEnv), igual que en la
            // página del juego.
            // Directo (r156-07.10): concatenar
            // [env], filtrar y unir copiaba
            // las líneas tres veces al jugar.
            var envParidad = ""
            for linea in LineasArranqueParidad.lineas(
                juego: juegoFresco.ajustes,
                global: tienda.ajustes)
            where !linea.isEmpty {
                if !envParidad.isEmpty {
                    envParidad += "\n"
                }
                envParidad += linea
            }
            if !env.isEmpty {
                if !envParidad.isEmpty {
                    envParidad += "\n"
                }
                envParidad += env
            }
            // Ready (r79): idJugador asegurado y
            // localPlay (ausente = "") dentro de
            // ArranqueJuego.lineasLocal; el consumo
            // solo si el armado casa con este juego.
            let localArranque = ArranqueJuego.lineasLocal(
                tienda: tienda, juego: juegoFresco)
            let resultado = ArranqueJuego.preparar(
                juego: juegoFresco,
                carpetaJuegos: tienda.urlCarpetaJuegosParaJugar(),
                envTxt: envParidad,
                ajustesGlobales: tienda.ajustes,
                lineasLocal: localArranque.lineas,
                consumirLocal: localArranque.consumir)
            if resultado.correcto {
                // El tiempo jugado empieza a contar con el juego en
                // pantalla (TiempoJugado, PlayTime); al cerrar la
                // ventana lo para el onChange de `jugando`.
                TiempoJugado.compartido.empezar(juegoID: juegoFresco.id)
                jugando = true
            } else {
                aviso = resultado.mensaje
            }
        } else if !juego.tienePerfil {
            paginaJuegoID = juego.id
        } else if !tienda.clavesImportadas || !tienda.firmwareImportado {
            aviso = "Antes de construir hacen falta tus claves (prod.keys) y tu "
                + "firmware. Añádelos en Importar."
        } else if juego.estado == .versionNoProbada {
            confirmarConstruirIgualmente = juego
        } else {
            avisoMotor(juego)
        }
    }

    // MARK: Filtros (All / Building / Ready / Build needed / Sin perfil)

    @ViewBuilder
    private func filtros(_ r: Resumen) -> some View {
        let tema = self.tema  // una vez (r158-07.4)
        // Chips de HomeFilters y, si hay huérfanos, su interruptor
        // «N ocultos · Mostrar/Ocultar» en la misma fila, como el
        // original; sin chips ni huérfanos no hay fila.
        if !r.chips.isEmpty || r.huerfanosOcultos > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(r.chips, id: \.self) { opcion in
                        // Elegido una vez
                        // (r190-07.7), como el chip
                        // del catálogo.
                        let elegido = r.filtro == opcion
                        Button { filtro = opcion } label: {
                            Text("\(opcion.rawValue) \(numeroEspanol(r.cuentas[opcion] ?? 0))")
                                .font(.subheadline.bold())
                                .foregroundStyle(elegido
                                                 ? tema.sobrePrimario : tema.texto)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(elegido
                                            ? tema.primario : tema.tarjeta,
                                            in: Capsule())
                                .overlay(Capsule().stroke(tema.bordeTarjeta))
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        // Elegido solo por color: a
                        // VoiceOver ningún chip decía
                        // ser el filtro puesto (r42/r43).
                        .accessibilityAddTraits(
                            elegido
                                ? AccessibilityTraits(
                                    [.isButton, .isSelected])
                                : .isButton)
                        .accessibilityFocused(
                            $focoVozBiblioteca,
                            equals: "filtro-"
                                + opcion.rawValue)
                    }
                    if r.huerfanosOcultos > 0 {
                        Button { mostrarHuerfanos.toggle() } label: {
                            Text(textoCantidad(r.huerfanosOcultos,
                                           "oculto", "ocultos")
                             + " · "
                                 + (mostrarHuerfanos ? "Ocultar" : "Mostrar"))
                                .font(.subheadline.bold())
                                .foregroundStyle(tema.acento)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(tema.tarjeta, in: Capsule())
                                .overlay(Capsule().stroke(tema.bordeTarjeta))
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityAddTraits(
                            mostrarHuerfanos
                                ? AccessibilityTraits(
                                    [.isButton, .isSelected])
                                : .isButton)
                        .accessibilityFocused(
                            $focoVozBiblioteca,
                            equals: "ocultos")
                    }
                }
            }
        }
    }

    // MARK: Salto por letra

    /// Letra bajo la que se archiva un nombre (`HomeOrder.letter`): la
    /// primera letra o dígito; A-Z en mayúscula sin acento, y dígitos y
    /// todo lo demás bajo «#».
    private func letra(de nombre: String) -> String {
        // ASCII directo sin caché
        // (r186-07.1): cerrojo y hash del
        // nombre por juego del rail (hasta
        // 10 000 por render) también cuando
        // la primera letra/dígito es ASCII,
        // que es lo normal. Mismo recorrido
        // que letraCalculada hasta la
        // primera unidad no ASCII; ahí
        // manda la caché de siempre.
        var hayNoASCII = false
        for unidad in nombre.utf16 {
            if unidad >= 48, unidad <= 57 {
                return "#"
            }
            if unidad >= 65, unidad <= 90,
               let escalar = Unicode.Scalar(
                   UInt32(unidad)) {
                return String(escalar)
            }
            if unidad >= 97, unidad <= 122,
               let escalar = Unicode.Scalar(
                   UInt32(unidad - 32)) {
                return String(escalar)
            }
            if unidad >= 128 {
                hayNoASCII = true
                break
            }
        }
        // Sin letra ASCII y sin no ASCII:
        // todo era signo ASCII o vacío, y
        // letraCalculada da «#» sin caché.
        // Sin reescanear (r189-07.7): el
        // allSatisfy recorría otra vez el
        // nombre (hasta 10 000 por render
        // con rail) para saber lo que el
        // bucle ya vio al parar. Misma
        // letra.
        if !hayNoASCII {
            return "#"
        }
        Self.cerrojoLetra.lock()
        let cacheada = Self.cacheLetra[nombre]
        Self.cerrojoLetra.unlock()
        if let cacheada { return cacheada }
        let calculada = letraCalculada(de: nombre)
        Self.cerrojoLetra.lock()
        if Self.cacheLetra.count < 4096 {
            Self.cacheLetra[nombre] = calculada
        }
        Self.cerrojoLetra.unlock()
        return calculada
    }

    /// Índice de la letra del rail
    /// (r190-07.10): 0...25 para A-Z y
    /// 26 para «#». letra(de:) asignaba
    /// una cadena por juego y el rail la
    /// hasheaba en el diccionario de
    /// destinos (hasta 10 000 por
    /// render). El camino ASCII da el
    /// índice sin asignar; con no ASCII
    /// manda letra(de:) de siempre y su
    /// única letra se traduce. Misma
    /// letra y mismo destino.
    private func indiceLetra(de nombre: String) -> Int {
        for unidad in nombre.utf16 {
            if unidad >= 48, unidad <= 57 {
                return 26
            }
            if unidad >= 65, unidad <= 90 {
                return Int(unidad - 65)
            }
            if unidad >= 97, unidad <= 122 {
                return Int(unidad - 97)
            }
            if unidad >= 128 {
                let letra = letra(de: nombre)
                guard let byte = letra.utf8.first,
                      byte >= 65, byte <= 90 else {
                    return 26
                }
                return Int(byte - 65)
            }
        }
        return 26
    }

    private func letraCalculada(
        de nombre: String) -> String {
        // HomeOrder.letter tal cual (r28): recorre
        // unidades UTF-16 como charAt de Java, dígito solo
        // decimal (Character.isDigit) y NFD canónico, no
        // folding. Antes «²…» caía en # sin mirar la letra
        // siguiente (isNumber incluye superíndices) y
        // æ/ø/ﬁ se archivaban distinto que en el original.
        for unidad in nombre.utf16 {
            // ASCII directo (r169-07.9): dígito
            // y letra ASCII pagaban CharacterSet,
            // categoría, descomposición y
            // uppercased por nombre (10 000 al
            // primer rail) para salir «#» o su
            // mayúscula, que es lo mismo.
            if unidad >= 48, unidad <= 57 {
                return "#"
            }
            if unidad >= 65, unidad <= 90,
               let escalar = Unicode.Scalar(
                   UInt32(unidad)) {
                return String(escalar)
            }
            if unidad >= 97, unidad <= 122,
               let escalar = Unicode.Scalar(
                   UInt32(unidad - 32)) {
                return String(escalar)
            }
            if unidad < 128 { continue }
            guard let escalar = Unicode.Scalar(UInt32(unidad))
            else { continue }
            // Dígito decimal por categoría
            // (r194-07.10): decimalDigits se
            // pedía por unidad no ASCII de cada
            // nombre (10 000 al primer rail) y
            // la categoría se reabría abajo.
            // decimalDigits es la categoría Nd.
            let categoria =
                escalar.properties.generalCategory
            if categoria == .decimalNumber {
                return "#"
            }
            // isLetter de Java es solo L: letters de
            // Foundation es L+M y una marca inicial
            // archivaba en # (U+0301, r57) o, si era Mc
            // (U+093E, que nonBaseCharacters no quita),
            // también, donde allí se salta y manda la
            // letra siguiente (r59).
            // Sin array literal por unidad
            // (r169-07.9).
            switch categoria {
            case .uppercaseLetter, .lowercaseLetter,
                 .titlecaseLetter, .modifierLetter,
                 .otherLetter:
                let descompuesta = String(escalar)
                    .decomposedStringWithCanonicalMapping
                guard let primero = descompuesta
                    .unicodeScalars.first
                else { return "#" }
                let mayuscula = String(primero).uppercased()
                if mayuscula.count == 1,
                   let valor = mayuscula.unicodeScalars
                       .first?.value,
                   valor >= 65, valor <= 90 {
                    return mayuscula
                }
                return "#"
            default:
                continue
            }
        }
        return "#"
    }

    private func railLetras(lector: ScrollViewProxy,
                            juegos: [JuegoBiblioteca]) -> some View {
        let tema = self.tema  // una vez (r157-07.9)
        // Las letras que hay, en el orden de la lista (HomeOrder.letters).
        // Primer destino por letra en la misma
        // pasada (r149-07.5): tocar una letra
        // recalculaba letra(de:) juego a juego
        // hasta dar con el destino, y el render
        // ya lo había calculado para las letras.
        var letras: [String] = []
        // Solo el id destino (r156-07.8):
        // el diccionario copiaba el
        // JuegoBiblioteca entero por letra
        // y render; tocar la letra solo
        // necesita su id para desplazar.
        // Destinos por índice
        // (r190-07.10): sin cadena ni hash
        // por juego; la letra se monta
        // solo al estrenarla (27 como
        // mucho). Mismas letras, orden y
        // destinos.
        var destinos: [String?] =
            Array(repeating: nil, count: 27)
        // Por índices (r195-07.4).
        for indiceJuego in juegos.indices {
            let indice = indiceLetra(
                de: juegos[indiceJuego].catalogo.nombre)
            if destinos[indice] == nil {
                destinos[indice] = juegos[indiceJuego].id
                letras.append(indice == 26
                    ? "#"
                    : String(Unicode.Scalar(
                        UInt8(65 + indice))))
                // Solo hay 27 letras posibles
                // (A-Z y «#», r155-07.2): con
                // todas, el resto de la
                // biblioteca (10 000) se
                // recorría con su cerrojo y
                // hash de nombre por render
                // sin poder añadir ninguna.
                if letras.count >= 27 { break }
            }
        }
        // LetterRail.show lo retira con menos de tres
        // letras: 24 juegos de una o dos letras enseñaban
        // aquí un rail que salta a donde ya estás.
        guard letras.count >= 3 else {
            return AnyView(EmptyView())
        }
        // Desplazable y acotado: 27 letras en horizontal
        // (o Dynamic Type enorme) pasaban del alto y las
        // de los extremos quedaban fuera e intocables.
        return AnyView(ScrollView(showsIndicators: false) {
        VStack(spacing: 2) {
            ForEach(letras, id: \.self) { letra in
                Button(letra) {
                    // Índice desde la letra ya
                    // montada (r190-07.10).
                    let indice = letra == "#"
                        ? 26
                        : Int((letra.utf8.first ?? 65)
                              - 65)
                    if let destino = destinos[indice] {
                        withAnimation {
                            lector.scrollTo("juego-\(destino)", anchor: .top)
                        }
                    }
                }
                .font(.caption2.bold())
                .foregroundStyle(tema.acento)
                .frame(minWidth: 24, minHeight: 24)
                // VoiceOver leía la letra suelta (r105):
                // decir a dónde salta.
                .accessibilityLabel(letra == "#"
                    ? "Ir a los juegos que no empiezan "
                        + "por letra"
                    : "Ir a los juegos con \(letra)")
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        }
        .containerRelativeFrame(.vertical) { alto, _ in
            alto * 0.92
        }
        .fixedSize(horizontal: true, vertical: false)
        .background(tema.tarjeta.opacity(0.85), in: Capsule())
        .padding(.trailing, 4))
    }

    // MARK: Contenido

    @ViewBuilder
    private func contenido(_ r: Resumen) -> some View {
        let tema = self.tema  // una vez (r158-07.4)
        if !tienda.configuracion.carpetaElegida {
            estadoVacio(
                titulo: "Elige tu carpeta de juegos",
                texto: "La carpeta donde guardas tus juegos, con una subcarpeta "
                    + "por juego o los archivos NSP, XCI, NSZ o XCZ dentro. "
                    + "La app los leerá de ahí para tu biblioteca.",
                boton: "Elegir carpeta") { eligiendoCarpeta = true }
        } else if tienda.biblioteca.isEmpty && !tienda.escaneando {
            estadoVacio(
                titulo: "No se encontró ningún juego",
                texto: "En «\(tienda.configuracion.nombreCarpetaJuegos ?? "tu carpeta")» "
                    + "no hay archivos NSP, XCI, NSZ, XCZ ni .nup, ni "
                    + "subcarpetas por ID del juego. Revisa la carpeta "
                    + "o elige otra.",
                boton: "Elegir otra carpeta") { eligiendoCarpeta = true }
        } else if tienda.biblioteca.isEmpty && tienda.escaneando {
            // Primer escaneo: el aviso «Escaneando…» de
            // arriba ya lo dice; sin esta rama caía en el
            // vacío de abajo y enseñaba «Ningún juego
            // está en este filtro» mientras aún buscaba
            // (r98).
            EmptyView()
        } else if r.visiblesVacio && r.huerfanosOcultos > 0 {
            // Todo lo que hay son huérfanos ocultos: se dice y se
            // ofrece mostrarlos, no una biblioteca vacía a secas.
            VStack(alignment: .leading, spacing: 10) {
                // Concordancia con 1 (r232-07.1):
                // «Hay 1 que ya no se encontraron
                // y están ocultos» no concordaba.
                Text("Ningún juego de tu carpeta está a la vista. "
                     + (r.huerfanosOcultos == 1
                        ? "Hay 1 que ya no se encontró "
                            + "en el último escaneo y está oculto."
                        : "Hay \(r.huerfanosOcultos) que ya no se encontraron "
                            + "en el último escaneo y están ocultos."))
                    .foregroundStyle(tema.texto2)
                Button("Mostrar los ocultos") {
                    mostrarHuerfanos = true
                    // Este botón desaparece
                    // (r251-07.2): el foco va a
                    // su interruptor de la fila
                    // de filtros, ya en
                    // «Ocultar».
                    focoVozBiblioteca = "ocultos"
                }
                    .foregroundStyle(tema.acento)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .padding(.top, 24)
        } else if r.juegos.isEmpty {
            // Sin resultados: una frase y Limpiar, como el noHit del
            // original, no una página vacía.
            VStack(alignment: .leading, spacing: 10) {
                // Búsqueda y filtro a la vez (r94): el
                // texto solo miraba la búsqueda y decía
                // «Ningún juego se llama así» de un
                // juego que sí existe pero está fuera
                // del filtro puesto (el Catálogo ya lo
                // distinguía; Biblioteca no).
                Text(ModKits.recorteJavaVacio(
                         consultaAcotada(busqueda)) // r219-07.4
                     ? (r.filtro == .listos
                        ? "Todavía no hay juegos listos. Construye uno y aparecerá aquí con su marca verde."
                        : "Ningún juego está en este filtro.")
                     : r.filtro != .todos
                        ? "Ningún juego de esta búsqueda está en el filtro «\(r.filtro.rawValue)»."
                        : "Ningún juego se llama así.")
                    .foregroundStyle(tema.texto2)
                if !busqueda.isEmpty {
                    // Como la x del buscador
                    // (r240-07.6, gemelo que
                    // faltaba r241-07.9): este
                    // botón también desaparece
                    // al tocarlo y el foco
                    // VoiceOver caía al
                    // principio; vuelve al campo
                    // sin abrir el teclado.
                    Button("Limpiar búsqueda") {
                        busqueda = ""
                        focoVozBiblioteca = "campo"
                    }
                        .foregroundStyle(tema.acento)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                if r.filtro != .todos {
                    Button("Ver todos los juegos") {
                        filtro = .todos
                        // Desaparece al tocarlo
                        // (r251-07.2): el foco va
                        // al chip «Todos» que
                        // acaba de ponerse.
                        focoVozBiblioteca =
                            "filtro-Todos"
                    }
                    .foregroundStyle(tema.acento)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
            }
            .padding(.top, 24)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                if let ultimo = r.continuar {
                    estante(titulo: "Continuar", juegos: [ultimo])
                }
                if !r.nuevos.isEmpty {
                    estante(titulo: "Nuevo", juegos: r.nuevos)
                }
                vistaActual(r.juegos)
            }
        }
    }

    private func estadoVacio(titulo: String, texto: String, boton: String,
                             accion: @escaping () -> Void) -> some View {
        let tema = self.tema  // una vez (r158-07.4)
        return VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "folder.badge.questionmark")
                .accessibilityHidden(true) // r258-07.4
                .font(.largeTitle)
                .foregroundStyle(tema.acento)
            Text(titulo).font(.title3.bold()).foregroundStyle(tema.texto)
                // Encabezado para el rotor
                // (r254-07.1): sin rasgo, los
                // títulos hechos a mano no
                // salían al saltar por
                // encabezados, como sí los
                // de Section.
                .accessibilityAddTraits(.isHeader)
            Text(texto).foregroundStyle(tema.texto2)
            Button(action: accion) {
                Label(boton, systemImage: "folder")
                    .font(.headline)
                    .foregroundStyle(tema.sobrePrimario)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(tema.primario, in: Capsule())
            }
            if tienda.configuracion.carpetaElegida {
                Button("Volver a escanear") { tienda.escanear() }
                    .foregroundStyle(tema.acento)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    // Apagado escaneando (r234-07.2),
                    // como los demás «Volver a
                    // escanear»: repetir el toque
                    // reiniciaba el escaneo en curso.
                    .disabled(tienda.escaneando)
                    .accessibilityLabel(
                        tienda.escaneando
                            ? "Volver a escanear: ya se "
                                + "está escaneando"
                            : "Volver a escanear")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(tema.bordeTarjeta))
        .padding(.top, 12)
    }

    private func estante(titulo: String, juegos: [JuegoBiblioteca]) -> some View {
        let tema = self.tema  // una vez (r158-07.4)
        return VStack(alignment: .leading, spacing: 10) {
            Text(titulo).font(.headline).foregroundStyle(tema.texto)
                .accessibilityAddTraits(.isHeader) // r254-07.1
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(juegos) { juego in
                        tarjetaTactil(juego, compacta: true)
                            .frame(width: 120)
                    }
                }
            }
        }
    }

    /// Columnas de Cuadrícula/Carátulas; el pellizco las cambia, como el
    /// HomePinch del original, y se recuerda en ajustes.
    private var columnas: Int { min(6, max(2, tienda.ajustes.columnasBiblioteca)) }

    private var pellizcoColumnas: some Gesture {
        MagnificationGesture().onEnded { escala in
            if escala > 1.15 {
                tienda.ajustes.columnasBiblioteca = max(2, columnas - 1)
            } else if escala < 0.87 {
                tienda.ajustes.columnasBiblioteca = min(6, columnas + 1)
            }
        }
    }

    // Columnas una vez (r159-07.9): el
    // array de GridItem se reconstruía en
    // cada render de Cuadrícula/Carátulas;
    // el recuento solo vale 2...6 (y +2).
    private static let columnasCuadricula:
        [[GridItem]] = (2...6).map {
            Array(repeating: GridItem(
                .flexible(), spacing: 14), count: $0)
        }
    private static let columnasCaratulas:
        [[GridItem]] = (4...8).map {
            Array(repeating: GridItem(
                .flexible(), spacing: 8), count: $0)
        }

    @ViewBuilder
    private func vistaActual(_ juegos: [JuegoBiblioteca]) -> some View {
        switch vista {
        case .cuadricula:
            LazyVGrid(columns: Self.columnasCuadricula[
                        columnas - 2],
                      spacing: 14) {
                ForEach(juegos) { juego in
                    tarjetaTactil(juego).id("juego-\(juego.id)")
                }
            }
            .simultaneousGesture(pellizcoColumnas)
        case .caratulas:
            // Covers del original: muchas carátulas pequeñas, sin nombre.
            LazyVGrid(columns: Self.columnasCaratulas[
                        columnas - 2],
                      spacing: 8) {
                ForEach(juegos) { juego in
                    CaratulaJuego(juego: juego)
                        .onTapGesture { accionPrincipal(juego) }
                        .onLongPressGesture { paginaJuegoID = juego.id }
                    .contextMenu {
                        Button("Página del juego") { paginaJuegoID = juego.id }
                        // La acción principal también aquí,
                        // como en la cuadrícula: en
                        // Carátulas/Carrusel/Compacta el menú
                        // no dejaba jugar ni construir.
                        Button(juego.estaListo ? "Jugar"
                               : juego.tienePerfil ? "Construir" : "Abrir") {
                            accionPrincipal(juego)
                        }
                        if !tienda.idsHuerfanos.isEmpty,
                           tienda.idsHuerfanos.contains(juego.id) {
                            Button("Quitar de la biblioteca", role: .destructive) {
                                confirmarQuitar = juego
                            }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(juego.catalogo.nombre)
                    .accessibilityValue(valorAccesible(juego))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(
                        pistaTarjeta(juego)) // r258-07.1
                    // Acciones de verdad (r248-07.2):
                    // toque y mantener eran solo
                    // gestos; VoiceOver no tenia
                    // accion por defecto ni la de
                    // la pagina en el rotor.
                    .accessibilityAction(.default) {
                        accionPrincipal(juego)
                    }
                    .accessibilityAction(
                        named: "Página del juego") {
                        paginaJuegoID = juego.id
                    }
                    .modifier(AccionQuitarHuerfano(
                        esHuerfano: !tienda
                            .idsHuerfanos.isEmpty
                            && tienda.idsHuerfanos
                                .contains(juego.id),
                        accion: {
                            confirmarQuitar = juego
                        })) // r258-07.1
                    .id("juego-\(juego.id)")
                }
            }
            .simultaneousGesture(pellizcoColumnas)
        case .compacta:
            LazyVStack(spacing: 8) {
                ForEach(juegos) { juego in
                    filaTactil(juego).id("juego-\(juego.id)")
                }
            }
        case .fila:
            vistaFila(juegos)
        case .carrusel:
            vistaCarrusel(juegos)
        }
    }

    /// Estado, versión y tiempo para VoiceOver (r104:
    /// solo el estado se anunciaba; tiempo y versión
    /// quedaban en pantalla sin decirse).
    private func valorAccesible(_ juego: JuegoBiblioteca) -> String {
        // Directo (r156-07.9): array +
        // joined por tarjeta y render.
        var salida = juego.textoEstado + ", "
            + juego.textoVersion
        if juego.tiempoJugadoSegundos > 0 {
            salida += ", Jugado: "
                + textoTiempo(juego.tiempoJugadoSegundos)
        }
        // Marca «Nuevo» de la carátula
        // (r258-07.3): con los hijos
        // ignorados no llegaba a
        // VoiceOver y el juego nuevo se
        // oía como uno más.
        if CaratulaJuego.esNuevo(juego) {
            salida = "Nuevo, " + salida
        }
        return salida
    }

    /// Pista de tarjeta/fila/carrusel/
    /// carátula (r258-07.1): en huérfanos
    /// nombra también la acción de quitar
    /// del rotor, como la de la página.
    private func pistaTarjeta(
        _ juego: JuegoBiblioteca) -> String {
        let base = "Toca dos veces para jugar "
            + "o construir; la acción «Página "
            + "del juego» del rotor abre su "
            + "página"
        return !tienda.idsHuerfanos.isEmpty
            && tienda.idsHuerfanos
                .contains(juego.id)
            ? base + " y «Quitar de la "
                + "biblioteca» lo quita de la "
                + "lista"
            : base
    }

    // Posición del elegido en Fila,
    // validada por id (r183-07.8):
    // first escaneaba hasta los
    // 10 000 juegos comparando ids en
    // cada render con el elegido al
    // final. La posición guardada
    // solo vale si sigue trayendo ese
    // id; si no, se escanea una vez.
    // Mismo elegido y mismo primero
    // si ya no está.
    nonisolated(unsafe) private static var
        posicionElegidoFila: (id: String,
                              indice: Int)?

    private func elegidoFila(
        _ juegos: [JuegoBiblioteca])
        -> JuegoBiblioteca? {
        guard let id = seleccionadoID else {
            return juegos.first
        }
        if let guardada = Self.posicionElegidoFila,
           guardada.id == id,
           juegos.indices.contains(guardada.indice),
           juegos[guardada.indice].id == id {
            return juegos[guardada.indice]
        }
        guard let indice = juegos.firstIndex(
            where: { $0.id == id }) else {
            return juegos.first
        }
        Self.posicionElegidoFila = (id, indice)
        return juegos[indice]
    }

    /// Row del original: tira horizontal con el elegido grande.
    private func vistaFila(_ juegos: [JuegoBiblioteca]) -> some View {
        // Sin escaneo si no hay elegido
        // (r156-07.5) y con posición
        // validada si lo hay (r183-07.8).
        let elegido = elegidoFila(juegos)
        let elegidoID = elegido?.id
        let tema = self.tema  // una vez (r158-07.4)
        return VStack(alignment: .leading, spacing: 14) {
            if let elegido {
                // Dynamic Type enorme: carátula de 150 y
                // textos en columna; en fila, en pantalla
                // pequeña, el nombre y los tres botones se
                // aplastaban en la franja que quedaba.
                let disposicion = tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading,
                                             spacing: 16))
                    : AnyLayout(HStackLayout(alignment: .top,
                                             spacing: 16))
                disposicion {
                    // Suelta era paradas de
                    // iniciales/icono/marca
                    // (r258-07.4); nombre,
                    // estado y versión van al
                    // lado y «Nuevo» en la
                    // etiqueta del estado.
                    CaratulaJuego(juego: elegido)
                        .frame(width: 150, height: 150)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(elegido.catalogo.nombre)
                            .font(.title3.bold()).foregroundStyle(tema.texto)
                            .accessibilityAddTraits(.isHeader) // r255-07.3
                        Text(elegido.textoEstado)
                            .accessibilityLabel(
                                (CaratulaJuego
                                    .esNuevo(elegido)
                                 ? "Nuevo, " : "")
                                + elegido.textoEstado)
                            .font(.subheadline.bold())
                            .foregroundStyle(elegido.estaListo ? tema.hoja : tema.texto)
                        Text(elegido.textoVersion)
                            .font(.subheadline).foregroundStyle(tema.texto2)
                        let botones = tamanoTexto.isAccessibilitySize
                            ? AnyLayout(VStackLayout(
                                alignment: .leading, spacing: 10))
                            : AnyLayout(HStackLayout(spacing: 10))
                        botones {
                            Button(elegido.estaListo ? "Jugar"
                                   : elegido.tienePerfil
                                       ? "Construir" : "Abrir") {
                                accionPrincipal(elegido)
                            }
                            .font(.headline)
                            .foregroundStyle(tema.sobrePrimario)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(tema.primario, in: Capsule())
                            // Objetivo 44 pt (r91): la
                            // píldora medía ~42 y los dos
                            // botones de texto ~22; no hay
                            // fila de Form que los cubra.
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            Button("Página del juego") { paginaJuegoID = elegido.id }
                                .foregroundStyle(tema.acento)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            if !tienda.idsHuerfanos.isEmpty,
                               tienda.idsHuerfanos.contains(elegido.id) {
                                Button("Quitar de la biblioteca",
                                       role: .destructive) {
                                    confirmarQuitar = elegido
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(juegos) { juego in
                        Button { seleccionadoID = juego.id } label: {
                            CaratulaJuego(juego: juego)
                                .frame(width: 76, height: 76)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(juego.id == elegidoID
                                                ? tema.primario : Color.clear,
                                                lineWidth: 3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(juego.catalogo.nombre)
                        // Estado y elegido también a
                        // VoiceOver: iban solo por el
                        // marco de color (r42) y quien
                        // no lo ve no sabía cuál estaba
                        // elegido ni si estaba listo.
                        .accessibilityValue(valorAccesible(juego))
                        .accessibilityAddTraits(
                            juego.id == elegidoID
                                ? AccessibilityTraits(
                                    [.isButton, .isSelected])
                                : .isButton)
                    }
                }
            }
        }
    }

    /// Carousel del original: elegido grande en el centro, con snap.
    private func vistaCarrusel(_ juegos: [JuegoBiblioteca]) -> some View {
        // Tema una vez (r158-07.4): se
        // leía por juego del carrusel.
        let tema = self.tema
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 16) {
                ForEach(juegos) { juego in
                    VStack(spacing: 10) {
                        CaratulaJuego(juego: juego)
                            .frame(width: 220, height: 220)
                        Text(juego.catalogo.nombre)
                            .font(.headline).foregroundStyle(tema.texto)
                            .multilineTextAlignment(.center)
                            // Accesible (r92): a 2 líneas
                            // el nombre se cortaba justo
                            // a quien más grande lo lee.
                            .lineLimit(tamanoTexto
                                .isAccessibilitySize ? nil : 2)
                        Text(juego.textoEstado)
                            .font(.subheadline.bold())
                            .foregroundStyle(juego.estaListo ? tema.hoja : tema.texto2)
                    }
                    .frame(width: 240)
                    .onTapGesture { accionPrincipal(juego) }
                    .onLongPressGesture { paginaJuegoID = juego.id }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(juego.catalogo.nombre)
                    .accessibilityValue(valorAccesible(juego))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(
                        pistaTarjeta(juego)) // r258-07.1
                    // Acciones de verdad (r248-07.2):
                    // toque y mantener eran solo
                    // gestos; VoiceOver no tenia
                    // accion por defecto ni la de
                    // la pagina en el rotor.
                    .accessibilityAction(.default) {
                        accionPrincipal(juego)
                    }
                    .accessibilityAction(
                        named: "Página del juego") {
                        paginaJuegoID = juego.id
                    }
                    .modifier(AccionQuitarHuerfano(
                        esHuerfano: !tienda
                            .idsHuerfanos.isEmpty
                            && tienda.idsHuerfanos
                                .contains(juego.id),
                        accion: {
                            confirmarQuitar = juego
                        })) // r258-07.1
                    .contextMenu {
                        Button("Página del juego") { paginaJuegoID = juego.id }
                        // La acción principal también aquí,
                        // como en la cuadrícula: en
                        // Carátulas/Carrusel/Compacta el menú
                        // no dejaba jugar ni construir.
                        Button(juego.estaListo ? "Jugar"
                               : juego.tienePerfil ? "Construir" : "Abrir") {
                            accionPrincipal(juego)
                        }
                        if !tienda.idsHuerfanos.isEmpty,
                           tienda.idsHuerfanos.contains(juego.id) {
                            Button("Quitar de la biblioteca", role: .destructive) {
                                confirmarQuitar = juego
                            }
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 40)
        }
        .scrollTargetBehavior(.viewAligned)
    }

    private func tarjetaTactil(_ juego: JuegoBiblioteca,
                               compacta: Bool = false) -> some View {
        TarjetaJuego(juego: juego, compacta: compacta)
            .contentShape(Rectangle())
            .onTapGesture { accionPrincipal(juego) }
            .onLongPressGesture { paginaJuegoID = juego.id }
            // Un solo elemento botón para VoiceOver: sin
            // esto la tarjeta eran carátula, nombre, estado
            // y versión sueltos y nada decía que se puede
            // tocar (ni que mantener abre la página).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(juego.catalogo.nombre)
            .accessibilityValue(valorAccesible(juego))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(
                pistaTarjeta(juego)) // r258-07.1
            // Acciones de verdad (r248-07.2):
            // toque y mantener eran solo
            // gestos; VoiceOver no tenia
            // accion por defecto ni la de
            // la pagina en el rotor.
            .accessibilityAction(.default) {
                accionPrincipal(juego)
            }
            .accessibilityAction(
                named: "Página del juego") {
                paginaJuegoID = juego.id
            }
            .modifier(AccionQuitarHuerfano(
                esHuerfano: !tienda
                    .idsHuerfanos.isEmpty
                    && tienda.idsHuerfanos
                        .contains(juego.id),
                accion: {
                    confirmarQuitar = juego
                })) // r258-07.1
        .contextMenu {
            Button("Página del juego") { paginaJuegoID = juego.id }
            Button(juego.estaListo ? "Jugar"
                   : juego.tienePerfil ? "Construir" : "Abrir") {
                accionPrincipal(juego)
            }
            if !tienda.idsHuerfanos.isEmpty,
                           tienda.idsHuerfanos.contains(juego.id) {
                Button("Quitar de la biblioteca", role: .destructive) {
                    confirmarQuitar = juego
                }
            }
        }
    }

    private func filaTactil(_ juego: JuegoBiblioteca) -> some View {
        FilaJuego(juego: juego)
            .contentShape(Rectangle())
            .onTapGesture { accionPrincipal(juego) }
            .onLongPressGesture { paginaJuegoID = juego.id }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(juego.catalogo.nombre)
            .accessibilityValue(valorAccesible(juego))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(
                pistaTarjeta(juego)) // r258-07.1
            // Acciones de verdad (r248-07.2):
            // toque y mantener eran solo
            // gestos; VoiceOver no tenia
            // accion por defecto ni la de
            // la pagina en el rotor.
            .accessibilityAction(.default) {
                accionPrincipal(juego)
            }
            .accessibilityAction(
                named: "Página del juego") {
                paginaJuegoID = juego.id
            }
            .modifier(AccionQuitarHuerfano(
                esHuerfano: !tienda
                    .idsHuerfanos.isEmpty
                    && tienda.idsHuerfanos
                        .contains(juego.id),
                accion: {
                    confirmarQuitar = juego
                })) // r258-07.1
        .contextMenu {
            Button("Página del juego") { paginaJuegoID = juego.id }
            Button(juego.estaListo ? "Jugar"
                   : juego.tienePerfil ? "Construir" : "Abrir") {
                accionPrincipal(juego)
            }
            if !tienda.idsHuerfanos.isEmpty,
                           tienda.idsHuerfanos.contains(juego.id) {
                Button("Quitar de la biblioteca", role: .destructive) {
                    confirmarQuitar = juego
                }
            }
        }
    }
}

/// Acción «Quitar de la biblioteca» del rotor
/// (r258-07.1): solo en huérfanos, como su
/// entrada del menú contextual; sin ella
/// VoiceOver no podía quitarlo desde la
/// tarjeta/fila/carrusel/carátula (el menú
/// contextual no es acción del rotor y la
/// pulsación larga ya abre la página).
private struct AccionQuitarHuerfano: ViewModifier {
    let esHuerfano: Bool
    let accion: () -> Void
    @ViewBuilder
    func body(content: Content) -> some View {
        if esHuerfano {
            content.accessibilityAction(
                named: "Quitar de la biblioteca") {
                accion()
            }
        } else {
            content
        }
    }
}

/// Carátula real leída de la carpeta del jugador; si no trae ninguna,
/// marcador con el tema y las iniciales, como el hueco del original.
struct CaratulaJuego: View {
    @EnvironmentObject var tienda: Tienda
    let juego: JuegoBiblioteca

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    /// Nuevo (`HomeOrder.isNew` + `Library.isNew`): visto hace menos
    /// de 14 días, nunca arrancado, con perfil y sin construir; la
    /// marca va hasta su primer arranque.
    private var esNuevo: Bool {
        Self.esNuevo(juego)
    }

    /// La misma marca para VoiceOver
    /// (r258-07.3): valorAccesible la
    /// nombra sin duplicar el juicio.
    static func esNuevo(
        _ juego: JuegoBiblioteca) -> Bool {
        guard juego.tienePerfil,
              juego.estado != .construyendo,
              juego.ultimoJugado == nil
        else { return false }
        let edad = Date()
            .timeIntervalSince(juego.fechaAnadido)
        return edad >= 0
            && edad < 14 * 24 * 60 * 60
    }

    var body: some View {
        // Tema una vez (r158-07.5): se
        // leía varias veces por carátula
        // visible y render.
        let tema = self.tema
        return ZStack(alignment: .topTrailing) {
            if let datos = tienda.caratulas[juego.id],
               let imagen = AmiiboBase.imagenAcotada(
                datos, maximoLado: 512,
                dueno: "caratula:" + juego.id) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(tema.tinte)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Image(uiImage: imagen)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(tema.tinte)
                    .aspectRatio(1, contentMode: .fit)
                VStack(spacing: 4) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.title)
                        .foregroundStyle(tema.acento)
                    Text(iniciales)
                        .font(.caption.bold())
                        .foregroundStyle(tema.texto2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if juego.estaListo {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(tema.hoja)
                    .background(Circle().fill(tema.tarjeta))
                    .padding(6)
            } else if juego.estado == .versionNoProbada {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(tema.peligro)
                    .background(Circle().fill(tema.tarjeta))
                    .padding(6)
            }
        }
        .overlay(alignment: .topLeading) {
            if esNuevo {
                Text("Nuevo")
                    .font(.caption2.bold())
                    .foregroundStyle(tema.sobrePrimario)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(tema.primario, in: Capsule())
                    .padding(6)
            }
        }
        // Decorativa siempre (r297 (05-1)):
        // en Biblioteca/Pagina ya se ocultaba
        // al usarla (r258-07.4), pero en el
        // menu de sesion y en el panel sin
        // companion de EnJuego quedaba suelta
        // y VoiceOver paraba en la imagen,
        // las iniciales, la marca y «Nuevo»
        // junto al nombre que ya lo dice.
        // Oculta aqui, ningun uso la resucita;
        // «Nuevo» va en el valor de la tarjeta.
        .accessibilityHidden(true)
    }

    private var iniciales: String {
        // Solo las dos primeras palabras
        // (r153-07.8): split partía el nombre
        // entero en cada render de la carátula
        // sin imagen. Mismas iniciales: primer
        // grafema de las dos primeras palabras
        // separadas por espacio (split omite
        // vacías), en mayúsculas.
        var salida = ""
        var enPalabra = false
        var palabras = 0
        for caracter in juego.catalogo.nombre {
            if caracter == " " {
                enPalabra = false
                continue
            }
            if !enPalabra {
                enPalabra = true
                palabras += 1
                if palabras > 2 { break }
                salida.append(caracter)
            }
        }
        // Ya en mayúsculas ASCII no se sube
        // (r179-07.10): uppercased() copiaba
        // las iniciales por render de la
        // carátula también sin minúsculas
        // ASCII ni no ASCII, donde subir es
        // la identidad. Mismas iniciales.
        return salida.utf8.allSatisfy({
            $0 < 128 && !(97...122).contains($0)
        }) ? salida : salida.uppercased()
    }
}

/// Tarjeta de la biblioteca: carátula, nombre, estado y versión.
struct TarjetaJuego: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var tamanoTexto
    let juego: JuegoBiblioteca
    var compacta: Bool = false

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    var body: some View {
        let tema = self.tema  // una vez (r158-07.5)
        return VStack(alignment: .leading, spacing: 8) {
            CaratulaJuego(juego: juego)
            Text(juego.catalogo.nombre)
                .font(compacta ? .caption.bold() : .subheadline.bold())
                .foregroundStyle(tema.texto)
                .lineLimit(tamanoTexto.isAccessibilitySize
                           ? nil : 2)
                .multilineTextAlignment(.leading)
            if !compacta {
                HStack(spacing: 6) {
                    Image(systemName: juego.estaListo
                          ? "checkmark.circle.fill" : "hammer.circle")
                        .foregroundStyle(juego.estaListo ? tema.hoja : tema.peligro)
                        .accessibilityHidden(true)
                    Text(juego.textoEstado)
                        .font(.caption.bold())
                        .foregroundStyle(juego.estaListo ? tema.hoja : tema.texto2)
                }
                Text(juego.textoVersion)
                    .font(.caption)
                    .foregroundStyle(tema.texto2)
                    .lineLimit(tamanoTexto.isAccessibilitySize
                               ? nil : 2)
                if juego.tiempoJugadoSegundos > 0 {
                    Text("Jugado: \(textoTiempo(juego.tiempoJugadoSegundos))")
                        .font(.caption)
                        .foregroundStyle(tema.texto2)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tema.bordeTarjeta))
    }
}

/// Fila de la vista compacta: carátula pequeña, nombre, estado, tiempo jugado.
struct FilaJuego: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var tamanoTexto
    let juego: JuegoBiblioteca

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    var body: some View {
        let tema = self.tema  // una vez (r158-07.5)
        return HStack(spacing: 12) {
            CaratulaJuego(juego: juego)
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(juego.catalogo.nombre)
                    .font(.subheadline.bold())
                    .foregroundStyle(tema.texto)
                    // Accesible (r92/r104): 2 líneas
                    // antes que truncar en Compacta.
                    .lineLimit(tamanoTexto.isAccessibilitySize
                               ? nil : 2)
                Text("\(juego.textoEstado) · \(juego.textoVersion)")
                    .font(.caption)
                    .foregroundStyle(tema.texto2)
                    .lineLimit(tamanoTexto.isAccessibilitySize
                               ? nil : 2)
                if juego.tiempoJugadoSegundos > 0 {
                    Text("Jugado: \(textoTiempo(juego.tiempoJugadoSegundos))")
                        .font(.caption)
                        .foregroundStyle(tema.texto2)
                }
            }
            Spacer()
            Image(systemName: juego.estaListo
                  ? "checkmark.circle.fill" : "chevron.right")
                .foregroundStyle(juego.estaListo ? tema.hoja : tema.texto2)
                .accessibilityHidden(true)
        }
        .padding(10)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(tema.bordeTarjeta))
    }
}

/// Ayuda (FAQ) de la cabecera, con las respuestas del original traducidas.
struct AyudaBibliotecaView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dismiss) private var cerrar

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    var body: some View {
        NavigationStack {
            List {
                Section("Primeros pasos") {
                    Text("Añade tus claves (prod.keys), tu firmware y tu carpeta de juegos en la configuración inicial. Solo tus propios archivos, volcados de tu consola: la app no contiene ni descarga claves, firmware ni juegos.")
                    Text("Cada juego se construye una vez en el propio iPhone: la app reescribe su código y traduce sus shaders a Metal. En Android tarda de 5 a 40 minutos según el juego; al terminar, la carátula lleva la marca verde de Listo.")
                }
                Section("Versiones") {
                    Text("Cada juego tiene una versión con perfil, la que la app sabe construir. Si tu copia es otra versión, la app te avisa antes de construir igualmente.")
                }
                Section("Espacio") {
                    Text("Al construir se crea una segunda copia del juego y durante el proceso conviven las dos. Cuando esté listo puedes borrar el archivo original y quedarte con el construido.")
                }
                Section("Comprobación") {
                    LabeledContent("Claves", value: tienda.clavesImportadas ? "Añadidas" : "Faltan")
                    LabeledContent("Firmware", value: tienda.firmwareImportado ? "Añadido" : "Falta")
                    LabeledContent("Carpeta de juegos",
                                   value: tienda.configuracion.nombreCarpetaJuegos ?? "Sin elegir")
                    LabeledContent("Juegos encontrados", value: numeroEspanol(juegosEncontrados(tienda))) // r260-07.5
                    Text("Para jugar hará falta el JIT de LiveContainer y la memoria ampliada activada.")
                        // texto2 (r248-07.4), como SenalEscaneo.
                        .font(.caption).foregroundStyle(tema.texto2)
                }
            }.temaFormulario()
            .navigationTitle("Ayuda")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { cerrar() }
                }
            }
        }
        .tint(tema.acento)
    }
}

// MARK: - Importar / construir

struct ImportarView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r254-08.1
    // Para los captions (r248-08.2): texto2 del
    // tema, no .secondary (~3,4:1 en claro).
    private var tema: TemaPeanuts {
        TemaPeanuts.efectivo(tienda.ajustes)
    }
    /// Kit del feed en curso en Ajustes (r97): abrir
    /// la configuración inicial cambia la raíz y
    /// destruye Ajustes, y el segundo sí de un kit
    /// sin firmar se perdería con los kits bloqueados.
    @ObservedObject private var trabajoKits =
        TrabajoKitsUI.compartido
    @State private var eligiendo: Selector?
    @State private var aviso: String?
    @State private var confirmarQuitarKit: String?
    @State private var importandoKit = false
    /// Foco VoiceOver de Importar
    /// (r251-08.1/08.2): quitar un kit
    /// borra su fila y el botón de
    /// importar se apaga importando
    /// con el progreso apareciendo
    /// sin foco; el foco va al botón
    /// de importar o al progreso,
    /// solo si seguía en el control
    /// que desaparece o se apaga.
    @AccessibilityFocusState
    private var focoVozImportar: String?

    enum Selector: String, Identifiable {
        case carpeta, kit
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Primera vez") {
                    LabeledContent("Claves (prod.keys)",
                                   value: tienda.configuracion.nombreClaves ?? "Faltan")
                    LabeledContent("Firmware",
                                   value: tienda.configuracion.nombreFirmware ?? "Falta")
                    LabeledContent("Carpeta de juegos",
                                   value: tienda.configuracion.nombreCarpetaJuegos ?? "Sin elegir")
                    Button("Abrir la configuración inicial") {
                        tienda.reabrirConfiguracion()
                    }
                    // También con una importación
                    // manual en curso (r240-08.3):
                    // abrir el asistente destruye
                    // esta vista y el aviso de fin
                    // de la importación se perdía,
                    // como el sí del feed.
                    .disabled(trabajoKits.instalando != nil
                              || trabajoKits.esperandoSi
                              || importandoKit)
                    // Motivo en la etiqueta
                    // (r254-08.5), como «Volver a
                    // escanear» de abajo: apagado
                    // solo se oía el título en
                    // gris y el porqué iba en la
                    // nota siguiente.
                    .accessibilityLabel(
                        trabajoKits.instalando != nil
                            || trabajoKits.esperandoSi
                        ? "Abrir la configuración "
                            + "inicial: espera a que "
                            + "termine el kit en curso"
                        : importandoKit
                        ? "Abrir la configuración "
                            + "inicial: espera a que "
                            + "termine la importación"
                        : "Abrir la configuración "
                            + "inicial")
                    if trabajoKits.instalando != nil
                        || trabajoKits.esperandoSi {
                        Text("Un kit se está descargando o espera tu sí en Ajustes: termina eso antes de abrir la configuración inicial, o ese sí se perdería.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2)
                    }
                    if importandoKit {
                        Text("Se está importando un kit: espera a que termine antes de abrir la configuración inicial, o su aviso de fin se perdería.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2)
                    }
                    Text("Solo tus propios archivos, volcados de tu consola. La app no contiene ni descarga claves, firmware ni juegos.")
                        .font(.caption).foregroundStyle(tema.texto2)
                }
                Section("Juegos") {
                    Button("Elegir carpeta de juegos") { eligiendo = .carpeta }
                    Button("Volver a escanear la carpeta") { tienda.escanear() }
                        .disabled(!tienda.configuracion.carpetaElegida || tienda.escaneando)
                        // Motivo en la etiqueta
                        // (r240-08.5), como su gemelo
                        // de Ajustes (r116-07.7): sin
                        // carpeta o escaneando solo
                        // se oía el título en gris.
                        .accessibilityLabel(
                            !tienda.configuracion
                                .carpetaElegida
                                ? "Volver a escanear la "
                                    + "carpeta: elige "
                                    + "primero tu carpeta "
                                    + "de juegos"
                                : tienda.escaneando
                                    ? "Volver a escanear "
                                        + "la carpeta: ya "
                                        + "se está escaneando"
                                    : "Volver a escanear "
                                        + "la carpeta")
                    SenalEscaneo()
                    LabeledContent("Juegos encontrados",
                                   value: numeroEspanol(juegosEncontrados(tienda))) // r260-07.5
                    Text("Se detectan NSP, XCI, NSZ, XCZ y .nup, subcarpetas por ID del juego y carpetas volcadas (romfs/exefs). Al construir, la app reescribe el código del juego y traduce sus shaders a Metal en el propio iPhone.")
                        .font(.caption).foregroundStyle(tema.texto2)
                }
                Section("Kits de construcción (.pnk)") {
                    if tienda.ajustes.kitsImportados.isEmpty {
                        Text("Ningún kit importado todavía.")
                            .foregroundStyle(tema.texto2)
                    } else {
                        // Quitar de la lista (r93): un kit
                        // importado por error quedaba
                        // registrado para siempre y el
                        // constructor podía elegirlo; solo
                        // se podía sustituir por otro con
                        // el mismo nombre.
                        // Nombre una vez e identidad por
                        // posición (r159-07.2): URL se
                        // construía dos veces por kit
                        // (hasta 1 000) y la identidad
                        // hasheaba la ruta entera.
                        ForEach(tienda.ajustes.kitsImportados.indices,
                                id: \.self) { indiceKit in
                            let kit = tienda.ajustes
                                .kitsImportados[indiceKit]
                            let nombreKit = URL(
                                fileURLWithPath: kit)
                                .lastPathComponent
                            // Pintado saneado (r219-08.1),
                            // como el aviso de importar.
                            let nombreVisibleKit = {
                                let seguro =
                                    textoSeguroAcotado(
                                        nombreKit,
                                        maximo: 512)
                                return seguro.isEmpty
                                    ? "kit" : seguro
                            }()
                            // En columna en tamaños
                            // accesibles (r254-08.1):
                            // nombre largo y papelera
                            // (44) en fila aplastaban
                            // el nombre, como la fila
                            // del feed antes de
                            // r248-08.1.
                            let disposicionKit =
                                tamanoTexto
                                    .isAccessibilitySize
                                ? AnyLayout(VStackLayout(
                                    alignment: .leading,
                                    spacing: 8))
                                : AnyLayout(
                                    HStackLayout())
                            disposicionKit {
                                // Falta el archivo
                                // (r256-08.2): la fila
                                // enseñaba el kit como
                                // importado igual que
                                // los demás, el conteo
                                // de Ajustes ya lo
                                // excluía y el
                                // constructor no lo
                                // puede elegir.
                                Text(nombreVisibleKit
                                     + (Self.faltaArchivoKit(kit)
                                        ? " · falta el archivo"
                                        : ""))
                                if !tamanoTexto
                                    .isAccessibilitySize {
                                    Spacer()
                                }
                                Button(role: .destructive) {
                                    confirmarQuitarKit = kit
                                } label: {
                                    Image(systemName: "trash")
                                        .frame(minWidth: 44,
                                               minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                // Apagada importando
                                // (r240-08.3): quitar el
                                // kit que se está
                                // importando (o su
                                // gemelo de nombre) lo
                                // volvía a registrar al
                                // terminar, contra lo
                                // que promete el
                                // diálogo de quitar.
                                // Y con el feed en
                                // curso/esperando su sí
                                // (r241-08.4): instalar
                                // registra el suyo al
                                // terminar y deshacía
                                // el quitar igual.
                                .disabled(importandoKit
                                    || trabajoKits
                                        .instalando != nil
                                    || trabajoKits
                                        .esperandoSi)
                                .accessibilityLabel(
                                    importandoKit
                                        || trabajoKits
                                            .instalando != nil
                                        || trabajoKits
                                            .esperandoSi
                                        ? "Quitar de la "
                                            + "lista el kit "
                                            + nombreVisibleKit
                                            + ": espera a "
                                            + "que termine "
                                            + "el kit en curso"
                                        : "Quitar de la "
                                            + "lista el kit "
                                            + nombreVisibleKit)
                            }
                        }
                    }
                    Button("Importar kit (.pnk o kit antiguo .zip)") { eligiendo = .kit }
                        .disabled(importandoKit)
                        .accessibilityLabel(
                            importandoKit
                            ? "Importar kit: espera a "
                                + "que termine la "
                                + "importación en curso"
                            : "Importar kit (.pnk o kit "
                                + "antiguo .zip)") // r254-08.5
                        .accessibilityFocused(
                            $focoVozImportar,
                            equals: "importar-kit")
                    if importandoKit {
                        // En columna en tamaños
                        // accesibles
                        // (r258-08.4).
                        let disposicionImportando =
                            tamanoTexto
                                .isAccessibilitySize
                            ? AnyLayout(VStackLayout(
                                alignment: .leading,
                                spacing: 8))
                            : AnyLayout(HStackLayout(
                                spacing: 8))
                        disposicionImportando {
                            ProgressView()
                            Text("Importando el kit… "
                                 + "espera a que termine.")
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Importando el kit")
                        .accessibilityFocused(
                            $focoVozImportar,
                            equals: "importando-kit")
                    }
                    // Sin prometer firma (r246-08.2):
                    // un .pnk importado a mano puede
                    // venir sin firmar (nivel 2) y el
                    // resumen lo dice; solo el .zip
                    // antiguo se convierte sin firmar
                    // siempre.
                    Text("Los kits dicen cómo construir y ejecutar cada juego; cada .pnk se comprueba antes de registrarlo y el resumen dice su nivel de confianza. Un kit antiguo .zip se convierte a .pnk sin firmar en el propio iPhone. Nada se descarga sin tu permiso.")
                        .font(.caption).foregroundStyle(tema.texto2)
                }
            }.temaFormulario()
            .navigationTitle("Importar")
            .fileImporter(isPresented: Binding(
                            get: { eligiendo != nil },
                            set: { if !$0 { eligiendo = nil } }),
                          allowedContentTypes: eligiendo == .carpeta ? [.folder] : [.item],
                          allowsMultipleSelection: false) { resultado in
                let destino = eligiendo
                eligiendo = nil
                switch resultado {
                case .success(let urls):
                    guard let url = urls.first else {
                        aviso = "El selector no devolvió ningún archivo. "
                            + "Inténtalo de nuevo."
                        return
                    }
                    switch destino {
                    case .carpeta:
                        tienda.registrarCarpetaJuegos(url)
                    case .kit:
                        importandoKit = true
                        Self.importarKitEnSegundoPlano(
                            url, tienda: tienda) { mensaje, _ in
                            importandoKit = false
                            aviso = mensaje
                        }
                    case nil:
                        aviso = "No se supo qué ibas a importar. "
                            + "Elige de nuevo la carpeta o el kit."
                    }
                case .failure(let error):
                    aviso = mensajeErrorSelector(
                        error,
                        que: destino == .kit ? "el kit" : "la carpeta de juegos")
                }
            }
            // r229-08.1: salir y volver recreaba
            // importandoKit a false con la importación
            // global en curso: ni progreso ni botón
            // apagado, y reimportar solo daba el error
            // de «ya se está importando». Se sincroniza
            // al aparecer y se sondea hasta que acabe
            // (el aviso de fin va a la vista que lanzó).
            .onAppear {
                importandoKit = Self.hayImportacionKitEnCurso
            }
            .onChange(of: importandoKit) { _, ahora in
                // Ida y vuelta del foco
                // (r251-08.2), como el feed
                // en Ajustes (r240-08.2).
                if ahora,
                   focoVozImportar == "importar-kit" {
                    focoVozImportar = "importando-kit"
                } else if !ahora,
                          focoVozImportar
                              == "importando-kit" {
                    focoVozImportar = "importar-kit"
                }
            }
            .task(id: importandoKit) {
                guard importandoKit else { return }
                while Self.hayImportacionKitEnCurso {
                    try? await Task.sleep(
                        for: .milliseconds(500),
                        tolerance: .milliseconds(100)) // r266 (01-4)
                    if Task.isCancelled { return }
                }
                importandoKit = false
            }
            .alert("Importar", isPresented: Binding(
                        get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
                Button("Vale", role: .cancel) {}
            } message: { Text(aviso ?? "") }
            .confirmationDialog(
                "¿Quitar este kit de la lista?",
                isPresented: Binding(
                    get: { confirmarQuitarKit != nil },
                    set: { if !$0 { confirmarQuitarKit = nil } }),
                titleVisibility: .visible) {
                Button("Seguir con el kit", role: .cancel) {}
                Button("Quitar de la lista", role: .destructive) {
                    if let kit = confirmarQuitarKit {
                        // Todas las formas de la
                        // misma referencia
                        // (r223-08.1): quitar solo la
                        // exacta dejaba la gemela
                        // pelada/absoluta/por caja y
                        // el constructor lo seguía
                        // eligiendo, contra el diálogo.
                        let nombreKit = URL(
                            fileURLWithPath: kit)
                            .lastPathComponent
                        // Solo si la fila quitada es
                        // de kits/: una ruta de fuera
                        // con el mismo nombre es otro
                        // archivo y quitarla no
                        // desregistra el de kits/.
                        let esDeKits = Self
                            .esMismoKitRegistrado(
                                kit, nombreKit: nombreKit)
                        tienda.ajustes.kitsImportados
                            .removeAll {
                                $0 == kit
                                    || (esDeKits && Self
                                        .esMismoKitRegistrado(
                                            $0,
                                            nombreKit:
                                                nombreKit))
                            }
                    }
                    confirmarQuitarKit = nil
                    // La fila quitada desaparece
                    // (r251-08.1): el foco va al
                    // botón de importar, que
                    // queda siempre en la
                    // sección.
                    focoVozImportar = "importar-kit"
                }
            } message: {
                // Nombre saneado como en la fila
                // (r232-08.1): el diálogo enseñaba
                // el crudo y un U+202E en el
                // nombre importado lo disfrazaba
                // justo al confirmar quitarlo.
                Text("«\(confirmarQuitarKit.map {
                    let seguro = textoSeguroAcotado(
                        URL(fileURLWithPath: $0)
                            .lastPathComponent,
                        maximo: 512)
                    return seguro.isEmpty ? "kit" : seguro
                } ?? "")» deja de estar registrado y el "
                     + "constructor ya no lo elegirá. El "
                     + "archivo sigue en la app: importarlo "
                     + "otra vez lo vuelve a registrar.")
            }
        }
    }

    /// Importa un kit: un `.pnk` o un kit antiguo `.zip`
    /// (≤0.2.2, convertido a `.pnk` sin firmar en el propio
    /// iPhone, como el `OldKit` del original; r102-08.1).
    /// Lo sondea con el verificador antes de copiarlo y
    /// registrarlo en Application Support/kits: un kit que
    /// no verifica entero (corrupto, de otro formato, con
    /// `missing`) no queda registrado como si valiera
    /// (r102-08.6; el original sondea antes de instalar,
    /// `KitFile.probeKit`). Si ya existe el mismo kit
    /// (mismos bytes), avisa y no lo copia de nuevo; si es
    /// otro con el mismo nombre, solo sustituye al de antes
    /// si el nuevo verifica entero.
    /// Compartido con el área Construir de la página del
    /// juego («Usar un archivo de kit…» de la tarjeta):
    /// devuelve el aviso para que cada pantalla lo enseñe.
    /// Importación manual en curso (r102, 06-1): leer,
    /// convertir, verificar y copiar hasta 64 MiB iban
    /// en el hilo principal y congelaban la pantalla.
    /// Ahora el archivo se trabaja fuera y el registro
    /// se aplica en el principal al terminar; de una en
    /// una y sin pisar una instalación del feed, como
    /// cuando el hilo principal lo serializaba todo.
    /// Solo se toca en el hilo principal.
    nonisolated(unsafe) private static var
        importandoKitEnCurso = false

    /// ¿Hay una importación manual en curso?
    /// (r221-08.1): la manual ya se negaba si el
    /// feed instalaba/esperaba su sí, pero el feed
    /// no miraba la manual; cambiar de pestaña con
    /// una importación en curso y bajar el kit del
    /// feed del mismo nombre ponía a las dos a
    /// sustituir/rebobinar el mismo kits/<nombre>.pnk.
    static var hayImportacionKitEnCurso: Bool {
        importandoKitEnCurso
    }

    /// ¿Esta referencia registrada es el kit
    /// `kits/<nombreKit>` en alguna de sus
    /// formas (r223-08.1)? Nombre pelado,
    /// `kits/<nombre>`, `./kits/<nombre>`,
    /// absoluta vieja `…/kits/<nombre>` y las
    /// gemelas por caja del nombre o de
    /// `kits` —el mismo archivo en APFS—.
    /// Una ruta de fuera con el mismo nombre
    /// no es este kit y no se toca.
    /// ¿El archivo de este registro ya no
    /// está (r256-08.2)? Como
    /// existeKitRegistrado de Ajustes: el
    /// nombre pelado se resuelve contra
    /// kits/ de hoy y una carpeta o un
    /// enlace con ese nombre no es el kit.
    /// Ni uno vacío, de más de 64 MiB o
    /// sin .pnk (r261-08.1): el
    /// constructor no lo puede elegir y
    /// la fila lo enseñaba importado.
    static func faltaArchivoKit(
        _ registrada: String) -> Bool {
        func esArchivo(_ ruta: String) -> Bool {
            guard !ruta.isEmpty,
                  ruta.utf8.prefix(1025).count <= 1024,
                  !ruta.utf8.contains(0)
            else { return false }
            let cola = Array(ruta.utf8.suffix(4)).map {
                (65...90).contains($0) ? $0 + 32 : $0
            }
            guard cola == [46, 112, 110, 107]
            else { return false }
            var st = stat()
            return Darwin.lstat(ruta, &st) == 0
                && st.st_mode & S_IFMT == S_IFREG
                && st.st_size >= 1
                && st.st_size <= 64 * 1024 * 1024
        }
        if !registrada.contains("/"),
           let soporte = FileManager.default.urls(
               for: .applicationSupportDirectory,
               in: .userDomainMask).first,
           esArchivo(soporte.path + "/kits/"
                     + registrada) {
            return false
        }
        return !esArchivo(registrada)
    }

    static func esMismoKitRegistrado(
        _ registrada: String,
        nombreKit: String) -> Bool {
        let componentes = registrada.split(
            separator: "/",
            omittingEmptySubsequences: true)
            .filter { $0 != "." }
        guard let ultimo = componentes.last,
              plegadoAPFS(String(ultimo))
                  == plegadoAPFS(nombreKit)
        else { return false }
        // Penúltimo con plegado APFS
        // (r224-08.3): «kitſ/<nombre>» o
        // «Kits/<nombre>» es la misma
        // carpeta kits/ en APFS y el
        // plegado solo ASCII no lo casaba,
        // así la gemela quedaba registrada
        // al reimportar/quitar.
        return componentes.count == 1
            || plegadoAPFS(String(
                componentes[componentes.count - 2]))
                == "kits"
    }

    static func importarKitEnSegundoPlano(
        _ url: URL, tienda: Tienda,
        titleEsperado: String? = nil,
        alTerminar: @escaping (String, Bool) -> Void) {
        guard !importandoKitEnCurso else {
            alTerminar("Ya se está importando un kit; "
                       + "espera a que termine.", false)
            return
        }
        guard TrabajoKitsUI.compartido.instalando == nil,
              !TrabajoKitsUI.compartido.esperandoSi else {
            alTerminar("Hay un kit del catálogo "
                       + "instalándose o esperando tu sí en "
                       + "Ajustes; termina eso y vuelve a "
                       + "importarlo.", false)
            return
        }
        importandoKitEnCurso = true
        // Sin suspensión a mitad (r103, 06-2), como las
        // operaciones de partidas.
        let tareaFondo = TareaFondoOperacion()
        tareaFondo.empezar(nombre: "Importar kit")
        Task.detached(priority: .userInitiated) {
            let resultado = importarKitArchivo(
                url, titleEsperado: titleEsperado)
            await MainActor.run {
                importandoKitEnCurso = false
                if resultado.registrado,
                   let nombreKit = resultado.nombreKit,
                   let rutaDestino = resultado.rutaDestino {
                    // Ruta registrada (sustituye un
                    // registro viejo solo con el nombre).
                    // También la forma absoluta vieja del
                    // mismo nombre (r222-08.1): solo salía
                    // el nombre pelado y quedaban las dos
                    // referencias al mismo kits/<nombre>;
                    // quitar una de la lista dejaba la
                    // otra y el constructor lo seguía
                    // eligiendo contra lo que dice el
                    // diálogo. El destino es ese nombre
                    // en kits/, así que manda él.
                    // Y las demás formas de la
                    // misma referencia (r223-08.1):
                    // relativa, con «./» o gemela
                    // por caja quedaban junto a la
                    // nueva y quitar una dejaba la
                    // otra para el constructor.
                    tienda.ajustes.kitsImportados.removeAll {
                        Self.esMismoKitRegistrado(
                            $0, nombreKit: nombreKit)
                    }
                    tienda.ajustes.registrarKitImportado(
                        rutaDestino)
                }
                // Registrar y guardar el estado ANTES de
                // cerrar la tarea en segundo plano (r104,
                // 06-8): el didSet solo programa el
                // guardado con 400 ms de pausa, y si el
                // jugador salió de la app durante la
                // importación iOS podía matar el proceso
                // en esa ventana con el kit copiado pero
                // sin registro al reabrir.
                tienda.guardarEstadoAhora()
                tareaFondo.terminar()
                alTerminar(resultado.mensaje,
                           resultado.registrado)
            }
        }
    }

    /// El trabajo de archivos de importar un kit, sin
    /// tocar Tienda (@MainActor): devuelve el aviso y,
    /// si el kit quedó en la app, su nombre y ruta para
    /// registrarlo en el hilo principal.
    private static func importarKitArchivo(
        _ url: URL, titleEsperado: String? = nil)
        -> (mensaje: String, registrado: Bool,
            nombreKit: String?, rutaDestino: String?) {
        let extensionKit = minusculasASCII(url.pathExtension)
        guard extensionKit == "pnk" || extensionKit == "zip" else {
            return ("Eso no es un kit .pnk ni un kit antiguo .zip.", false, nil, nil)
        }
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        guard let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
        else {
            return ("No se pudo abrir la carpeta de la app para guardar el kit.", false, nil, nil)
        }
        let carpeta = base.appendingPathComponent("kits", isDirectory: true)
        // kits/ como enlace: importar escribía el .pnk en la
        // carpeta apuntada (FeedKits ya lo rechazaba al
        // instalar; esta vía manual no lo miraba).
        guard !PartidasJuegoView.esEnlace(carpeta) else {
            return ("En la app, kits/ es un enlace simbólico: "
                + "no se ha importado ni registrado el kit. "
                + "Quita el enlace y deja una carpeta de verdad.", false, nil, nil)
        }
        // Mismo tope que un kit del feed: copiar sin límite
        // llenaba el disco con cualquier archivo renombrado
        // a .pnk y bloqueaba la app mientras tanto.
        guard let datosElegidos = url.datosSiNoPasaDe(64 << 20) else {
            return ("Ese kit pesa más de 64 MB o no se pudo "
                + "leer: no se ha copiado.", false, nil, nil)
        }
        var nombreKit = url.lastPathComponent
        var datosKit = datosElegidos
        var avisoConversion = ""
        if extensionKit == "zip" {
            // Kit antiguo: se convierte antes de sondear, y
            // lo que se registra es el .pnk convertido (sin
            // firmar, nivel 2: pedirá el sí del jugador).
            let convertido = convertirKitAntiguo(datosElegidos)
            guard let datosConvertidos = convertido.datos else {
                return (convertido.aviso, false, nil, nil)
            }
            datosKit = datosConvertidos
            let baseNombre = String(
                url.lastPathComponent.dropLast(4))
            nombreKit = (baseNombre.isEmpty
                ? "kit-antiguo" : baseNombre) + ".pnk"
            avisoConversion = "Kit antiguo convertido a .pnk "
                + "sin firmar. " + convertido.aviso
        }
        let destino = carpeta.appendingPathComponent(nombreKit)
        // Solo para pintar (r219-08.1): el nombre
        // real manda en destino/registro, pero un
        // archivo artesanal con bidi/invisibles
        // disfrazaba el aviso que lo nombra; el
        // kit antiguo ya saneaba sus rutas así.
        let nombreVisibleKit = {
            let seguro = textoSeguroAcotado(
                nombreKit, maximo: 512)
            return seguro.isEmpty ? "kit" : seguro
        }()
        var sustituyendo = false
        if FileManager.default.fileExists(atPath: destino.path) {
            // Una carpeta o un enlace con ese nombre no es
            // un kit: registrarlo dejaba un kit fantasma
            // que al construir se descartaba en silencio.
            var esDirectorio: ObjCBool = false
            _ = FileManager.default.fileExists(
                atPath: destino.path, isDirectory: &esDirectorio)
            guard !esDirectorio.boolValue,
                  !PartidasJuegoView.esEnlace(destino) else {
                return ("En la app ya hay algo llamado "
                    + "«\(nombreVisibleKit)» que no es un "
                    + "archivo de kit, así que no se ha "
                    + "importado ni registrado.", false, nil, nil)
            }
            if destino.datosSiNoPasaDe(datosKit.count) == datosKit {
                // El mismo kit ya está: se sondea igual
                // antes de registrarlo (r102-08.6); un kit
                // corrupto copiado por una versión anterior
                // no se registra por reimportarlo.
                let verificacion = verificarKit(
                    ruta: destino.path,
                    titleEsperado: titleEsperado)
                guard verificacion.correcto else {
                    return ("Ese kit ya existe en la app "
                        + "(«\(nombreVisibleKit)»), pero no ha "
                        + "verificado entero y no queda "
                        + "registrado. " + verificacion.resumen, false, nil, nil)
                }
                return ("Ese kit ya existe en la app: "
                    + "\(nombreVisibleKit). No se ha copiado de nuevo. "
                    + avisoConversion + verificacion.resumen,
                    true, nombreKit, destino.path)
            }
            sustituyendo = true
        }
        // Sondeo en temporal antes de copiar/registrar,
        // haya kit previo o no (r102-08.6). Sin .pnk: si la
        // app muere verificando, el temporal que quede no
        // se confunde con un kit importado al escanear kits/.
        let temporal = carpeta.appendingPathComponent(
            ".importando-\(UUID().uuidString).tmp")
        // Espacio antes de copiar (r243-08.2),
        // como el feed: la escritura atómica
        // duplica el kit un momento y con el
        // disco justo moría a mitad con el
        // genérico tras verificar/sondear.
        if let libre = (try? base.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage,
           libre < Int64(datosKit.count) {
            // Con cantidades (r255-08.3),
            // como el feed: sin ellas no se
            // sabía cuánto liberar.
            return ("No hay espacio libre para copiar el kit "
                + "«\(nombreVisibleKit)» a la app: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: Int64(datosKit.count))
                + ". Libera espacio y vuelve a "
                + "importarlo.",
                false, nil, nil)
        }
        do {
            try FileManager.default.createDirectory(
                at: carpeta, withIntermediateDirectories: true)
            try datosKit.write(to: temporal, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: temporal)
            return (mensajeErrorArchivo(
                error,
                accion: "copiar el kit «\(nombreVisibleKit)» a la app",
                consejo: "Revisa que el archivo sigue donde estaba y que "
                    + "queda espacio libre, y vuelve a importarlo."), false, nil, nil)
        }
        let verificacion = verificarKit(
            ruta: temporal.path,
            titleEsperado: titleEsperado)
        guard verificacion.correcto else {
            try? FileManager.default.removeItem(at: temporal)
            return ((sustituyendo
                ? "No se ha sustituido el kit que ya tenías "
                    + "(«\(nombreVisibleKit)»): el nuevo no ha "
                    + "verificado entero y el de antes queda "
                    + "como estaba. "
                : "No se ha importado ni registrado el kit "
                    + "«\(nombreVisibleKit)»: no ha verificado "
                    + "entero. ")
                + avisoConversion + verificacion.resumen, false, nil, nil)
        }
        do {
            if sustituyendo {
                _ = try FileManager.default.replaceItemAt(
                    destino, withItemAt: temporal)
            } else {
                try FileManager.default.moveItem(
                    at: temporal, to: destino)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporal)
            return (mensajeErrorArchivo(
                error,
                accion: "guardar el kit «\(nombreVisibleKit)» en la app",
                consejo: "Revisa que queda espacio libre y "
                    + "vuelve a importarlo; el kit de antes "
                    + "no se ha tocado."), false, nil, nil)
        }
        return ("Kit copiado a la app: \(nombreVisibleKit). "
            + avisoConversion + verificacion.resumen,
            true, nombreKit, destino.path)
    }

    /// Kit antiguo `.zip` ya leído -> `.pnk` sin firmar, con
    /// `KitsPnk.desdeCarpeta` (el `OldKit` del original).
    /// El zip se desempaqueta en un temporal propio con las
    /// rutas juzgadas (nada de `..`, absolutas, barras
    /// invertidas ni duplicados que en APFS sean el mismo
    /// archivo) y el temporal se borra siempre. Devuelve
    /// los bytes del `.pnk` y el aviso de lo que la
    /// conversión descartó, o el motivo en español.
    private static func convertirKitAntiguo(_ datosZip: Data)
        -> (datos: Data?, aviso: String) {
        var entradas: [(nombre: String, datos: Data)]
        do {
            // Tope total el de oldkit (256 MiB) y de
            // entradas generoso para un kit de tablas.
            entradas = try ZipPnc.leer(
                datosZip, maximoTotal: 256 << 20,
                maximoEntradas: 10_000)
        } catch {
            return (nil, "Ese .zip no se pudo leer como "
                + "kit antiguo: no se ha importado nada.")
        }
        let fm = FileManager.default
        // Disco antes de desempaquetar
        // (r243-08.2): la expansión temporal
        // (hasta 256 MiB), el temporal atómico
        // de la entrada mayor y la salida .pnk
        // (hasta 64 MiB) conviven; sin mirarlo
        // se llenaba a mitad y el aviso era el
        // genérico de desempaquetar.
        var totalEntradas = 0
        var mayorEntrada = 0
        for indiceEntrada in entradas.indices {
            totalEntradas += entradas[indiceEntrada].datos.count
            mayorEntrada = max(
                mayorEntrada,
                entradas[indiceEntrada].datos.count)
        }
        let necesarioConvertir = Int64(totalEntradas)
            + Int64(mayorEntrada) + Int64(64 << 20)
        if let libre = (try? fm.temporaryDirectory
                .resourceValues(forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage,
           libre < necesarioConvertir {
            return (nil, "No hay espacio libre para "
                + "desempaquetar y convertir el kit "
                + "antiguo: "
                + textoEspacioInsuficiente(
                    libre: libre,
                    necesario: necesarioConvertir)
                + ". Libera espacio y vuelve "
                + "a importarlo.") // r255-08.3
        }
        let raiz = fm.temporaryDirectory.appendingPathComponent(
            "kit-antiguo-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: raiz) }
        var vistas: Set<String> = []
        // Carpetas ya creadas
        // (r158-08.10): createDirectory
        // se pedía por entrada (10 000)
        // aunque el padre fuera el mismo.
        var carpetasCreadas: Set<String> = []
        do {
            try fm.createDirectory(
                at: raiz, withIntermediateDirectories: true)
            // Por índices (r200-08.10): el for copiaba
            // cada entrada (nombre y Data retenidos,
            // hasta 10 000) y hasSuffix buscaba la
            // barra final por grafemas; el byte 47
            // final dice lo mismo y los datos se
            // escriben desde el sitio.
            for indiceEntrada in entradas.indices {
                let nombre = entradas[indiceEntrada].nombre
                if nombre.utf8.last == 47 { continue }
                // Componentes sin array (r163-08.10):
                // split materializaba todos los de
                // cada nombre (hasta 4 096 entradas)
                // y reduce los recorría otra vez
                // para el destino; una pasada valida
                // y construye el destino, con los
                // mismos rechazos.
                var destino = raiz
                // Padre al construir (r188-08.10):
                // deletingLastPathComponent y
                // .path rehacían la ruta por
                // entrada (hasta 10 000); el
                // destino anterior al último
                // componente es el mismo padre.
                var padre = raiz
                var componentesValidos = !nombre.isEmpty
                var inicioComponente = nombre.startIndex
                while componentesValidos {
                    let corte = nombre[inicioComponente...]
                        .firstIndex(of: "/")
                        ?? nombre.endIndex
                    let componente =
                        nombre[inicioComponente..<corte]
                    if componente.isEmpty
                        || componente == "."
                        || componente == ".." {
                        componentesValidos = false
                        break
                    }
                    padre = destino
                    destino = destino
                        .appendingPathComponent(
                            String(componente))
                    if corte == nombre.endIndex { break }
                    inicioComponente =
                        nombre.index(after: corte)
                }
                // Nombre en una pasada
                // (r188-08.9): hasPrefix y dos
                // contains reescaneaban cada
                // nombre y allSatisfy lo recorría
                // otra vez por entrada del zip
                // (hasta 10 000). Los tres signos
                // son bytes ASCII, que nunca van
                // dentro de un carácter
                // multibyte; mismos rechazos y
                // misma clave de vistas.
                var nombreValido = true
                var asciiMinusculas = true
                var primerByte = true
                for byte in nombre.utf8 {
                    if primerByte, byte == 47 {
                        nombreValido = false
                    }
                    primerByte = false
                    if byte == 92 || byte == 58 {
                        nombreValido = false
                    }
                    if byte >= 128
                        || (65...90).contains(byte) {
                        asciiMinusculas = false
                    }
                }
                // Clave APFS de verdad
                // (r224-08.1): descompuesto +
                // lowercased no pliega ſ/ß, así
                // «ſkyline/x» y «skyline/x»
                // (o «straße/x» y
                // «strasse/x») pasaban como
                // rutas distintas y la segunda
                // pisaba a la primera al
                // desempaquetar en APFS.
                guard nombreValido,
                      componentesValidos,
                      vistas.insert(asciiMinusculas
                          ? nombre
                          : ModKits.claveAPFS(nombre))
                          .inserted
                else {
                    return (nil, "Ese kit antiguo trae una "
                        + "ruta que no se puede desempaquetar "
                        + "con seguridad («\(textoSeguroAcotado(nombre, maximo: 128))»): "
                        + "no se ha importado nada.")
                }
                if carpetasCreadas.insert(
                    padre.path).inserted {
                    try fm.createDirectory(
                        at: padre,
                        withIntermediateDirectories: true)
                }
                try entradas[indiceEntrada].datos
                    .write(to: destino, options: .atomic)
                // Soltarla ya (r243-08.2): las
                // 256 MiB descomprimidas seguían
                // en memoria mientras se escribían
                // en disco y durante desdeCarpeta.
                entradas[indiceEntrada] = (nombre, Data())
            }
        } catch {
            return (nil, mensajeErrorArchivo(
                error,
                accion: "desempaquetar el kit antiguo",
                consejo: "Revisa que queda espacio libre y "
                    + "vuelve a importarlo."))
        }
        // kit.tsv en la raíz del zip, o dentro de la única
        // carpeta que lo envuelve.
        var carpetaKit = raiz
        if !fm.fileExists(
            atPath: raiz.appendingPathComponent("kit.tsv").path) {
            let hijos = (try? fm.contentsOfDirectory(
                at: raiz, includingPropertiesForKeys: nil)) ?? []
            // Sin filter (r199-08.9): se
            // copiaba cada hijo y se stataba
            // kit.tsv en todos aunque ya
            // hubiera dos con kit y el
            // veredicto (no es único) no
            // pudiera cambiar.
            var unica: URL?
            var conKit = 0
            for indiceHijo in hijos.indices
            where fm.fileExists(
                atPath: hijos[indiceHijo]
                    .appendingPathComponent(
                        "kit.tsv").path) {
                conKit += 1
                if conKit > 1 { break }
                unica = hijos[indiceHijo]
            }
            guard conKit == 1, let unica else {
                return (nil, "Eso no es un kit antiguo: "
                    + "no trae kit.tsv y no se ha importado nada.")
            }
            carpetaKit = unica
        }
        // Fuera de la carpeta del kit: oldkit rechaza una
        // salida dentro de ella (se leería como un archivo
        // más del kit).
        let salida = fm.temporaryDirectory.appendingPathComponent(
            "kit-convertido-\(UUID().uuidString).pnk")
        defer { try? fm.removeItem(at: salida) }
        entradas = []
        vistas = []
        carpetasCreadas = []
        let resultado = KitsPnk.desdeCarpeta(
            directorio: carpetaKit.path, salida: salida.path)
        guard resultado.esCorrecto,
              let datos = salida.datosSiNoPasaDe(64 << 20) else {
            return (nil, "El kit antiguo no se pudo "
                + "convertir a .pnk: "
                + (resultado.errorTexto
                    ?? "no se ha importado nada."))
        }
        // Lo que la conversión dejó fuera se dice, no se
        // pierde en silencio (r102-08.9).
        var aviso = ""
        if let crudo = resultado.json.data(using: .utf8),
           !ValorJSON.anidamientoExcesivo(crudo),
           let objeto = try? JSONSerialization
               .jsonObject(with: crudo) as? [String: Any],
           let descartados = objeto["descartados"] as? [Any],
           !descartados.isEmpty {
            // La lista viene capada a 64 nombres; el
            // total real viaja aparte (r103-08.19).
            let totalDescartados = max(
                descartados.count,
                KitsPnk.enteroJSON(
                    objeto["total_descartados"])
                    .map { Int(clamping: $0) } ?? 0)
            // Sin truncar antes de filtrar
            // (r261-08.4): no-texto, blancos
            // o repetidos entre los ocho
            // primeros ocupaban su hueco (o
            // salían como nombre en blanco)
            // y los descartados de verdad
            // que venían detrás no se
            // nombraban en el aviso.
            var nombres: [String] = []
            var vistos: Set<String> = []
            for elemento in descartados.prefix(256) {
                if nombres.count >= 8 { break }
                guard let texto = elemento as? String
                else { continue }
                let nombre = textoSeguroAcotado(
                    texto, maximo: 128)
                if nombre.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                    .isEmpty
                    || !vistos.insert(nombre).inserted {
                    continue
                }
                nombres.append(nombre)
            }
            aviso = "Al convertir se dejaron fuera "
                + textoCantidad(totalDescartados,
                                "archivo", "archivos")
                + (nombres.isEmpty ? ". "
                    : ": \(nombres.joined(separator: ", "))"
                        + (totalDescartados > nombres.count
                            ? "…" : "") + ". ")
        }
        return (datos, aviso)
    }

    /// Verificar con la confianza guardada reaplicada:
    /// sin ella el nivel enseñado era el de solo claves
    /// raíz y un kit revocado salía firmado en el aviso.
    /// Si no se puede aplicar (y hay verificador), no se
    /// finge un nivel: se dice y al construir no se
    /// encolará. `correcto` exige además `missing`
    /// vacío, title ID de verdad y que el
    /// `profile/runtime.toml` compile a `profile.bin`
    /// para ese juego (`compilarPerfil`, r102-08.1),
    /// como la ficha de verificarDetallado: es lo que
    /// deja registrar o sustituir un kit. El resumen
    /// añade, cuando toca, la diferencia de impacto
    /// sobre el kit ya instalado de ese juego y, si
    /// falta algo, qué declara esta app (características
    /// y GPU Metal) para explicar el rechazo.
    private static func verificarKit(
        ruta: String, titleEsperado: String? = nil)
        -> (resumen: String, correcto: Bool) {
        do {
            // Aplicar y verificar en la misma sección
            // (KitsPnk.cerrojoConfianza, residual datos
            // r36): sin mantenerlo, una sincronización
            // concurrente del feed podía fijar delegaciones
            // aún sin aceptar entre aplicar la guardada y
            // verificar, y el aviso enseñaba el nivel de esa
            // confianza a medias (o al revés: la guardada
            // pisaba la nueva de la sincronización, que
            // juzgaba el feed con la vieja).
            return try KitsPnk.conCerrojoConfianza {
                () throws -> (resumen: String, correcto: Bool) in
                let aplicada =
                    try FeedKits.aplicarConfianzaGuardada()
                guard aplicada.esCorrecto || aplicada.noEnlazado
                else {
                    return ("Verificación: no se pudo aplicar la "
                        + "confianza guardada del feed, así que su "
                        + "nivel no es fiable y no se usará al "
                        + "construir hasta buscar kits de nuevo.",
                        false)
                }
                let resultado = KitsPnk.verificar(ruta: ruta)
                var correcto = false
                var titleID = ""
                var hayFaltan = false
                var missingVacio = false
                var nivel = 2
                if let datos = resultado.json.data(using: .utf8),
                   !ValorJSON.anidamientoExcesivo(datos),
                   let objeto = try? JSONSerialization
                       .jsonObject(with: datos),
                   let diccionario = objeto as? [String: Any] {
                    if let lista = diccionario["missing"] as? [Any] {
                        // Vacío de verdad: un missing con
                        // elementos no texto no es «no falta
                        // nada» aunque no se puedan nombrar.
                        missingVacio = lista.isEmpty
                        // Hay faltantes aunque los
                        // primeros 64 no sean texto
                        // (r261-08.3): la explicación
                        // de abajo se decidía con
                        // esos textos y un missing
                        // no legible se quedaba sin
                        // decir qué declara esta app.
                        hayFaltan = !lista.isEmpty
                    }
                    titleID = diccionario["title_id"] as? String ?? ""
                    nivel = KitsPnk.nivelConfianza(
                        texto: diccionario["tier"] as? String,
                        nivel: KitsPnk.enteroJSON(
                            diccionario["tier_level"])
                            .map { Int(clamping: $0) })
                    correcto = resultado.esCorrecto
                        && missingVacio
                        && titleID.utf8.prefix(17).count
                            == 16
                        && titleID.utf8.allSatisfy({
                            (48...57).contains($0)
                                || (65...70).contains($0)
                                || (97...102).contains($0)
                        })
                }
                var resumen = resumenVerificacion(resultado)
                // Desde la página de un juego, un kit de
                // otro juego no se registra en silencio
                // (r103-08.16).
                if correcto, let esperado = titleEsperado,
                   !esperado.isEmpty,
                   mayusculasASCII(titleID)
                       != mayusculasASCII(esperado) {
                    correcto = false
                    resumen += " Es el kit de otro juego ("
                        + textoSeguroAcotado(
                            titleID, maximo: 64)
                        + "), no de este: no se ha "
                        + "registrado desde aquí. Impórtalo "
                        + "desde Importar si lo quieres en "
                        + "la lista."
                }
                if correcto {
                    let perfil = motivoPerfilNoCompila(
                        ruta: ruta, titleID: titleID)
                    if let motivo = perfil.motivo {
                        correcto = false
                        resumen += " " + motivo
                    } else if let aviso = perfil.aviso {
                        // Perfil no juzgado se declara
                        // (r103-08.11), no se finge juzgado.
                        resumen += " " + aviso
                    }
                }
                if hayFaltan {
                    resumen += " " + explicacionFaltan()
                }
                if correcto {
                    if nivel >= 2 {
                        resumen += " Sin firmar (nivel 2): "
                            + "pedirá tu sí antes de usarlo."
                    }
                    if let diferencia = resumenDiferencia(
                        ruta: ruta, titleID: titleID) {
                        resumen += " " + diferencia
                    }
                }
                return (resumen, correcto)
            }
        } catch {
            return ("Verificación: la confianza guardada del "
                + "feed no se pudo leer, así que su nivel no "
                + "es fiable y no se usará al construir hasta "
                + "buscar kits de nuevo.", false)
        }
    }

    /// El `profile/runtime.toml` del kit tiene que compilar
    /// a `profile.bin` para su juego (`compilarPerfil` del
    /// original): un kit que verifica pero cuyo perfil no
    /// compila moría al instalar/construir sin decirlo en
    /// la ficha. Sin runtime.toml en el kit, o sin poder
    /// leer el zip con nuestro lector (zip64), no se juzga
    /// aquí: manda el verificador. Devuelve el motivo si
    /// no compila o compila para otro juego.
    private static func motivoPerfilNoCompila(
        ruta: String, titleID: String)
        -> (motivo: String?, aviso: String?) {
        guard KitsPnk.enlazado else {
            return (nil, "Su perfil no se ha podido "
                + "juzgar aquí (sin verificador enlazado).")
        }
        // Solo runtime.toml sale del zip
        // (r243-08.3): datos (64 MiB) y todas
        // las entradas infladas (otros 64)
        // seguían retenidos mientras se
        // escribía el toml y compilaba el
        // perfil. La clausura los suelta al
        // salir; mismo juicio y mismos avisos.
        let lectura: (leido: Bool, runtime: Data?) = {
            guard let datos = URL(fileURLWithPath: ruta)
                      .datosSiNoPasaDe(64 << 20),
                  let entradas = try? ZipPnc.leer(
                      datos, maximoTotal: 64 << 20,
                      maximoEntradas: 10_000)
            else { return (false, nil) }
            // Por índices (r199-08.10):
            // first(where:) copiaba la tupla
            // (nombre y Data retenidos) de
            // cada entrada (hasta 10 000)
            // hasta dar con runtime.toml.
            for indiceEntrada in entradas.indices
            where entradas[indiceEntrada].nombre
                    == "profile/runtime.toml" {
                return (true,
                        entradas[indiceEntrada].datos)
            }
            return (true, nil)
        }()
        guard lectura.leido else {
            return (nil, "Su perfil no se ha podido "
                + "juzgar aquí (no se pudo leer el kit "
                + "como zip).")
        }
        var runtime = lectura.runtime
        guard runtime != nil
        else {
            return (nil, "Este kit no trae perfil "
                + "(profile/runtime.toml) que juzgar.")
        }
        let fm = FileManager.default
        let raiz = fm.temporaryDirectory.appendingPathComponent(
            "perfil-kit-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: raiz) }
        let toml = raiz.appendingPathComponent("runtime.toml")
        let bin = raiz.appendingPathComponent("profile.bin")
        do {
            try fm.createDirectory(
                at: raiz, withIntermediateDirectories: true)
            try runtime?.write(to: toml, options: .atomic)
        } catch {
            return (nil, "Su perfil no se ha podido "
                + "juzgar aquí (sin sitio temporal).")
        }
        runtime = nil
        let resultado = KitsPnk.compilarPerfil(
            runtimeToml: toml.path, salida: bin.path)
        guard resultado.esCorrecto else {
            return ("Su perfil (profile/runtime.toml) no "
                + "compila: " + (resultado.errorTexto
                    ?? "el verificador no dio el motivo."),
                    nil)
        }
        // ok sin title_id legible no es
        // «compila para este kit»
        // (r244-08.1): el verificador lo
        // emite siempre al compilar, y sin
        // él el perfil quedaba dado por
        // juzgado sin haberlo comparado.
        guard let crudo = resultado.json.data(using: .utf8),
              !ValorJSON.anidamientoExcesivo(crudo),
              let objeto = try? JSONSerialization
                  .jsonObject(with: crudo) as? [String: Any],
              let tituloPerfil = objeto["title_id"] as? String
        else {
            return (nil, "Su perfil no se ha podido "
                + "juzgar aquí (el verificador no "
                + "dijo para qué juego compila).")
        }
        if mayusculasASCII(tituloPerfil) != mayusculasASCII(titleID) {
            return ("Su perfil compila para otro juego "
                + "(\(textoSeguroAcotado(tituloPerfil, maximo: 64))), "
                + "no para este kit.", nil)
        }
        return (nil, nil)
    }

    /// Qué declara esta app (características y GPU Metal),
    /// para explicar un `missing` sin adivinar: el kit
    /// pide algo que aquí no hay y la ficha dice qué hay.
    private static func explicacionFaltan() -> String {
        var partes: [String] = []
        let caracteristicas = KitsPnk.caracteristicas()
        // Solo campos de una respuesta ok
        // (r244-08.2): sin mirar esCorrecto,
        // un error con «features»/«group»
        // de una librería distinta se
        // enseñaba como lo que esta app
        // declara.
        if caracteristicas.esCorrecto,
           let crudo = caracteristicas.json.data(using: .utf8),
           !ValorJSON.anidamientoExcesivo(crudo),
           let objeto = try? JSONSerialization
               .jsonObject(with: crudo) as? [String: Any],
           let lista = objeto["features"] as? [Any] {
            // Vacías fuera (r257-08.1): una
            // característica en blanco salía
            // «Esta app declara: .» Y sin
            // truncar antes de filtrar
            // (r261-08.3): 16 no-texto, en
            // blanco o repetidas al principio
            // tapaban las declaradas de
            // verdad que venían detrás.
            var nombres: [String] = []
            var vistos: Set<String> = []
            for elemento in lista.prefix(256) {
                if nombres.count >= 16 { break }
                guard let texto = elemento as? String
                else { continue }
                let nombre = textoSeguroAcotado(
                    texto, maximo: 64)
                if nombre.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                    .isEmpty
                    || !vistos.insert(nombre).inserted {
                    continue
                }
                nombres.append(nombre)
            }
            if !nombres.isEmpty {
                partes.append("Esta app declara: "
                    // En español (r247-08.1), como
                    // los faltantes de abajo.
                    + KitsPnk.textoFaltan(nombres) + ".")
            }
        }
        let nombreGPU = MTLCreateSystemDefaultDevice()?.name
            ?? "Apple"
        let gpu = KitsPnk.gpuMetal(nombre: nombreGPU)
        if gpu.esCorrecto,
           let crudo = gpu.json.data(using: .utf8),
           !ValorJSON.anidamientoExcesivo(crudo),
           let objeto = try? JSONSerialization
               .jsonObject(with: crudo) as? [String: Any],
           let grupo = objeto["group"] as? String,
           let driver = objeto["driver"] as? String,
           // En blanco no es grupo/driver
           // (r257-08.1): salía «GPU: Apple ( / )».
           !grupo.trimmingCharacters(
               in: .whitespacesAndNewlines).isEmpty,
           !driver.trimmingCharacters(
               in: .whitespacesAndNewlines).isEmpty {
            partes.append("GPU: "
                + textoSeguroAcotado(nombreGPU, maximo: 64)
                + " (\(textoSeguroAcotado(grupo, maximo: 32))/"
                + "\(textoSeguroAcotado(driver, maximo: 32))).")
        }
        return partes.joined(separator: " ")
    }

    /// Diferencia de impacto sobre el kit ya instalado de
    /// este juego (`diferencia`, el `nativeDiffKitImpact`
    /// del original): qué pasos pediría este kit sobre el
    /// pack desempaquetado. Sin kit instalado no hay
    /// diferencia que enseñar. Se llama con el cerrojo de
    /// confianza y la guardada ya aplicada, como verificar.
    private static func resumenDiferencia(
        ruta: String, titleID: String) -> String? {
        guard let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask).first else { return nil }
        let instalado = base
            .appendingPathComponent("kits-instalados", isDirectory: true)
            .appendingPathComponent(
                mayusculasASCII(titleID), isDirectory: true)
        var esDirectorio: ObjCBool = false
        guard FileManager.default.fileExists(
                atPath: instalado.path, isDirectory: &esDirectorio),
              esDirectorio.boolValue,
              !PartidasJuegoView.esEnlace(instalado)
        else { return nil }
        let resultado = KitsPnk.diferencia(
            ruta: ruta, packActual: instalado.path)
        guard resultado.esCorrecto else {
            return "No se pudo calcular la diferencia con "
                + "el kit ya instalado de este juego: "
                + (resultado.errorTexto ?? "sin motivo.")
        }
        guard let crudo = resultado.json.data(using: .utf8),
              !ValorJSON.anidamientoExcesivo(crudo),
              let objeto = try? JSONSerialization
                  .jsonObject(with: crudo) as? [String: Any]
        else { return nil }
        // Campos escalares de la respuesta, saneados y
        // acotados: el JSON es del verificador y no se
        // inventa un resumen que no dice.
        // Solo los ocho primeros que valen
        // (r178-07.9): keys.sorted() ordenaba
        // todas las claves del JSON del
        // verificador aunque solo viajan ocho
        // campos, y enteroJSON se calculaba
        // dos veces por número. Se guardan
        // los ocho menores que valen.
        // Por UTF-16 (r235-07.3), como el
        // JSON canónico del feed: con el
        // «>» de Swift una clave fuera del
        // BMP quedaba tras una en
        // U+E000–U+FFFF y entraba o salía
        // de los ocho al revés que allí.
        var elegidos: [(clave: String, campo: String)] = []
        for clave in objeto.keys where clave != "ok" {
            // Con ocho elegidos, una clave mayor
            // que el octavo no entra valga lo
            // que valga: ni su valor se mira.
            if elegidos.count == 8,
               antesUTF16(elegidos[7].clave, clave) {
                continue
            }
            let valor: String?
            switch objeto[clave] {
            case let texto as String:
                valor = textoSeguroAcotado(texto, maximo: 128)
            case let numero as NSNumber:
                valor = KitsPnk.enteroJSON(numero)
                    .map { String($0) }
            case let lista as [Any]:
                // Sin truncar antes de filtrar
                // (r261-08.5): no-texto, blancos
                // o repetidos entre los ocho
                // primeros salían como huecos
                // («a, , a») o tapaban los
                // valores de verdad de detrás.
                var textos: [String] = []
                var vistos: Set<String> = []
                for elemento in lista.prefix(256) {
                    if textos.count >= 8 { break }
                    guard let texto = elemento as? String
                    else { continue }
                    let limpio = textoSeguroAcotado(
                        texto, maximo: 64)
                    if limpio.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                        .isEmpty
                        || !vistos.insert(limpio)
                            .inserted {
                        continue
                    }
                    textos.append(limpio)
                }
                valor = textos.isEmpty ? nil
                    : textos.joined(separator: ", ")
            default:
                valor = nil
            }
            // En blanco tampoco es un campo
            // (r261-08.5): «clave:    » ocupaba
            // uno de los ocho y tapaba un
            // campo con valor de verdad.
            guard let valor,
                  !valor.trimmingCharacters(
                      in: .whitespacesAndNewlines)
                      .isEmpty else { continue }
            var posicion = elegidos.count
            while posicion > 0,
                  antesUTF16(clave,
                             elegidos[posicion - 1].clave) {
                posicion -= 1
            }
            if posicion < 8 {
                elegidos.insert(
                    (clave: clave,
                     campo: "\(textoSeguroAcotado(clave, maximo: 64)): \(valor)"),
                    at: posicion)
                if elegidos.count > 8 {
                    elegidos.removeLast()
                }
            }
        }
        let campos = elegidos.map { $0.campo }
        guard !campos.isEmpty else { return nil }
        return "Diferencia con el kit ya instalado: "
            + campos.joined(separator: "; ") + "."
    }

    /// Tier y `missing` del JSON del verificador, en español y sin
    /// fingir: si el verificador no está enlazado, se dice su motivo.
    private static func resumenVerificacion(_ resultado: KitsPnk.Resultado) -> String {
        guard let datos = resultado.json.data(using: .utf8),
              !ValorJSON.anidamientoExcesivo(datos),
              let objeto = try? JSONSerialization.jsonObject(with: datos),
              let diccionario = objeto as? [String: Any] else {
            return "El verificador de kits no devolvió un resultado legible."
        }
        if let error = diccionario["error"] as? String,
           diccionario["tier"] == nil {
            return "Verificación: \(textoSeguroAcotado(error, maximo: 512))"
        }
        // En español como la fila/diálogo del feed
        // (r107-07.2): el tier crudo no se enseña.
        // El nivel enseñado es el que manda al
        // instalar (r231-08.1): solo se leía
        // `tier`, así que un `tier_level` 2 con
        // `tier` «official» salía «oficial» en el
        // resumen y pedía el sí como sin firmar,
        // y un tier solo en `tier_level` salía
        // «sin determinar». Manda el peor, como
        // nivelConfianza/verificarDetallado; un
        // tier numérico fuera de 0...2 también
        // es sin firmar, como lo juzga la
        // instalación.
        let numeroTier =
            KitsPnk.enteroJSON(diccionario["tier"])
        var nivel = KitsPnk.nivelConfianza(
            texto: diccionario["tier"] as? String,
            nivel: KitsPnk.enteroJSON(
                diccionario["tier_level"])
                .map { Int(clamping: $0) })
        if let numeroTier {
            nivel = (0...2).contains(numeroTier)
                ? max(nivel, Int(numeroTier)) : 2
        }
        let tier = nivel == 0 ? "oficial"
            : nivel == 1 ? "de confianza"
            : "sin firmar"
        // var, no let: con más de 64 faltantes se le
        // añade el «y N más» y un let no compila (r33).
        var faltan: [String]
        if let lista = diccionario["missing"] as? [Any] {
            // Acotado como en verificarDetallado: el JSON del
            // verificador no pinta un aviso de MiB.
            faltan = lista.prefix(64).map { elemento in
                if let texto = elemento as? String {
                    let limpio = textoSeguroAcotado(
                        texto, maximo: 256)
                    // En blanco no dice qué falta
                    // (r231-08.2), como en
                    // verificarDetallado: salía
                    // «Falta: , .».
                    return limpio.isEmpty
                        ? "elemento no legible" : limpio
                }
                if let numero = KitsPnk.enteroJSON(elemento) {
                    return String(numero)
                }
                return "elemento no legible"
            }
            if lista.count > 64 {
                faltan.append("y \(numeroEspanol(lista.count - 64)) más")
            }
        } else if let texto = diccionario["missing"] as? String,
                  case let limpio = textoSeguroAcotado(
                      texto, maximo: 512),
                  !limpio.isEmpty {
            faltan = [limpio]
        } else {
            // Ausente o de otro tipo no es «no
            // falta nada» (r231-08.2), espejo de
            // verificarDetallado: el resumen lo
            // decía y correcto ya era false por
            // no venir la lista vacía.
            faltan = ["respuesta del verificador sin la lista de faltantes"]
        }
        return "Nivel: \(tier). "
            + (faltan.isEmpty
               ? "No falta nada."
               : "Falta: \(KitsPnk.textoFaltan(faltan)).") // r247-08.1
    }
}

// Ajustes globales: ver AjustesGlobales.swift (10 secciones + buscador).

/// Acerca de › Juegos del original: catálogo completo con buscador y
/// contadores. No es la biblioteca: aquí están todos los perfiles.
struct CatalogoView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r254-07.5
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    @Environment(\.dismiss) private var cerrar
    @State private var busqueda = ""
    @State private var filtro = "Todos"
    /// Foco VoiceOver del Catálogo
    /// (r251-07.3): «Limpiar búsqueda»
    /// y «Ver todos los juegos» del
    /// vacío desaparecen al tocarlos
    /// y el foco caía al principio;
    /// va al chip del filtro puesto,
    /// sin abrir el teclado del
    /// buscador del sistema (el
    /// residual de r241-07.9 para
    /// esta pantalla).
    @AccessibilityFocusState
    private var focoVozCatalogo: String?

    // trim() de Java (r68): un NBSP solo es
    // búsqueda sin resultados allí; el recorte
    // Unicode enseñaba el catálogo entero.
    // Se juzga en el cuerpo, una vez
    // (r158-07.7).

    // Rango conservado (r182-07.3):
    // encontrados calculaba el rango
    // de los 282 y lo descartaba, y
    // cada fila lo recalculaba entero
    // para el motivo. Se conserva
    // (rango, índice); sin buscar el
    // rango es nil y el motivo no se
    // pide. Mismos resultados, orden
    // y motivos.
    private func encontrados(
        consulta q: String,
        buscando: Bool)
        -> [(rango: Int?, indice: Int)] {
        // GameSearch del original: sin acentos, palabras
        // en cualquier orden, iniciales, aka y title ID
        // (también el de actualización/DLC), ordenado
        // por rango y luego por orden del catálogo. Una
        // consulta de solo signos («!!!») no encuentra
        // nada, como el fold vacío del original: antes
        // enseñaba el catálogo entero (r30).
        // Consulta y buscando ya ligados
        // en el cuerpo (r158-07.7): se
        // acotaba y recortaba otra vez
        // aquí y otra en `buscando`.
        if !buscando {
            return tienda.catalogoCompleto.indices
                .map { (rango: nil, indice: $0) }
        }
        if JuegoCatalogo.consultaPlanaVacia(q) {
            return []
        }
        // Solo (rango, índice) (r155-07.8):
        // las tuplas copiaban cada
        // JuegoCatalogo entero al recoger y
        // al ordenar, por tecla. Mismo orden:
        // rango y luego índice del catálogo.
        // Rango opcional desde el
        // principio (r183-07.7): el map
        // final copiaba las parejas a un
        // segundo array por tecla solo
        // para envolver el rango.
        // Buscando nunca es nil; mismo
        // orden por rango e índice.
        var parejas: [(rango: Int?, indice: Int)] = []
        // Con reserva (r204-07.9):
        // parejas y filtrados crecían
        // realojando por tecla; el tope
        // es el catálogo. Mismos
        // resultados y orden.
        parejas.reserveCapacity(
            tienda.catalogoCompleto.count)
        // Por índices (r195-07.4).
        for indice in tienda.catalogoCompleto.indices {
            if let rango = tienda.catalogoCompleto[indice]
                .rangoBusquedaCatalogo(consulta: q) {
                parejas.append((rango, indice))
            }
        }
        parejas.sort {
            (($0.rango ?? 0), $0.indice)
                < (($1.rango ?? 0), $1.indice)
        }
        return parejas
    }

    /// Versión de los «nuevos» según el catálogo
    /// (`nuevoEn`, el VERSION del generador): la etiqueta
    /// iba fija en 0.2.3 y al subir de versión mentía
    /// aunque `esNuevo` saliera bien (r32 lo nombró; r33
    /// lo cierra). Catálogo viejo sin el campo: 0.2.3.
    var body: some View {
        // Una vez por render: `encontrados` buscaba en
        // los 282 juegos en cada acceso (chips, conteos,
        // lista) y el cuerpo lo tocaba nueve veces (r31).
        // Una vez (r156-07.7): cada fila
        // recalculaba buscando (recorte de
        // la consulta) y consultaAcotada
        // por fila pintada y render. El
        // cuerpo también lo releía dos
        // veces en el vacío (r157-07.6).
        // Y una sola acotada/recorte para
        // cuerpo y encontrados
        // (r158-07.7): eran tres.
        let consulta = consultaAcotada(busqueda)
        let buscandoAhora =
            !ModKits.recorteJavaVacio(consulta)
        let encontrados = encontrados(
            consulta: consulta,
            buscando: buscandoAhora)
        // Cuentas y hay en una pasada cada
        // una (r155-07.7): dos filter
        // retenían los nuevos/companion de
        // la búsqueda solo para contarlos,
        // dos contains recorrían el
        // catálogo y versionNuevos lo
        // recorría otra vez, por render.
        var cuentaNuevos = 0
        var cuentaCompanion = 0
        // Filtrados en la misma pasada
        // (r159-07.6): con chip puesto, un
        // filter posterior recorría los
        // encontrados otra vez por render.
        // Mismo conjunto y orden.
        var filtrados: [(rango: Int?, indice: Int)] = []
        filtrados.reserveCapacity(
            encontrados.count)
        // Campos por índice (r197-07.7):
        // el juego entero se copiaba por
        // encontrado y render para leer
        // esNuevo/companion.
        // Por índices (r203-07.10): el for
        // copiaba cada pareja rango/índice
        // por render y tecla para leerla.
        for indicePareja in encontrados.indices {
            if tienda.catalogoCompleto[
                    encontrados[indicePareja].indice]
                .esNuevo {
                cuentaNuevos += 1
                if filtro == "Nuevos" {
                    filtrados.append(
                        encontrados[indicePareja])
                }
            }
            if tienda.catalogoCompleto[
                    encontrados[indicePareja].indice]
                .companion {
                cuentaCompanion += 1
                if filtro == "Companion" {
                    filtrados.append(
                        encontrados[indicePareja])
                }
            }
        }
        let juegos = filtro == "Nuevos"
            || filtro == "Companion"
            ? filtrados : encontrados
        // Hay/versión del catálogo una
        // vez en la tienda (r183-07.6):
        // buscando se reescaneaba el
        // catálogo (282) en cada tecla y
        // sin buscar se buscaba el primer
        // nuevo otra vez, para valores
        // que no cambian en el proceso.
        // Mismos chips y versión.
        let hayNuevos = tienda.hayNuevosCatalogo
        let hayCompanion =
            tienda.hayCompanionCatalogo
        let versionNuevos =
            tienda.versionNuevosCatalogo
        // Sin conjunto de ids (r182-07.2):
        // hashear los hasta 10 000 ids en
        // cada render/tecla para responder
        // «En tu biblioteca» de como mucho
        // 282 filas sobraba; cada fila
        // pregunta al índice cacheado y
        // validado de la tienda (con sus
        // ausentes cacheados por
        // generación de biblioteca).
        let tema = self.tema  // una vez (r158-07.4)
        NavigationStack {
            List {
                // Chips de About › Games del original, con
                // su conteo dentro de la búsqueda; el de
                // nuevos/companion solo sale si el catálogo
                // tiene juegos para ese filtro (`has` del
                // original: buscando se queda con su conteo,
                // también 0, pero no aparece de la nada —con
                // ningún nuevo en 0.2.3 salía «Nuevos (0)»
                // en cada búsqueda, r31—).
                Section {
                    // Desplazables como los chips de la
                    // biblioteca: «Nuevos en 0.2.3 (n)» +
                    // «Con companion (n)» no cabían en
                    // pantalla pequeña o texto grande y
                    // se aplastaban/recortaban.
                    ScrollView(.horizontal,
                               showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("Todos", "Todos",
                             encontrados.count,
                             tema: tema)
                        if hayNuevos {
                            chip("Nuevos en \(versionNuevos)", "Nuevos",
                                 cuentaNuevos,
                                 tema: tema)
                        }
                        if hayCompanion {
                            chip("Con companion", "Companion",
                                 cuentaCompanion,
                                 tema: tema)
                        }
                    }
                    }
                }
                if juegos.isEmpty {
                    // El vacío de la búsqueda manda sobre el
                    // del filtro: si la búsqueda encontró
                    // juegos y el chip los deja fuera, no es
                    // «ningún juego se llama así» ni salen
                    // parecidos por errata (el original solo
                    // los enseña sin resultados, r31).
                    if buscandoAhora, !encontrados.isEmpty {
                        Text("Ningún juego de esta búsqueda "
                             + "pasa este filtro.")
                            .foregroundStyle(tema.texto2) // r250-07.2
                    } else if buscandoAhora,
                       JuegoCatalogo
                           .consultaEsTitleIDDesconocido(
                               consulta,
                               en: tienda.catalogoCompleto) {
                        Text("Ningún juego de esta app tiene "
                             + "ese title ID. Puede ser de un "
                             + "juego que aún no tiene perfil.")
                            .foregroundStyle(tema.texto2) // r250-07.2
                    } else if buscandoAhora {
                        Text("Ningún juego con perfil se llama "
                             + "así. Prueba con su nombre corto "
                             + "o su title ID.")
                            .foregroundStyle(tema.texto2) // r250-07.2
                    } else {
                        Text("Ningún juego con este filtro.")
                            .foregroundStyle(tema.texto2) // r250-07.2
                    }
                    // Salida en pantalla (r93): el vacío
                    // no ofrecía limpiar y el «Cancelar»
                    // de searchable solo sale con el
                    // campo enfocado.
                    if buscandoAhora {
                        Button("Limpiar búsqueda") {
                            busqueda = ""
                            focoVozCatalogo =
                                "filtro-" + filtro
                        }
                    }
                    if filtro != "Todos" {
                        Button("Ver todos los juegos") {
                            filtro = "Todos"
                            focoVozCatalogo =
                                "filtro-Todos"
                        }
                    }
                    // Parecidos por errata, apartados como
                    // en el original, solo sin resultados.
                    let parecidos = buscandoAhora
                        && encontrados.isEmpty
                        ? JuegoCatalogo.parecidosCatalogo(
                            tienda.catalogoCompleto,
                            consulta: consulta)
                        : []
                    if !parecidos.isEmpty {
                        Section("Parecidos") {
                            ForEach(parecidos) { juego in
                                fila(juego, rango: nil,
                                 buscando: buscandoAhora,
                                 consulta: consulta,
                                 tema: tema)
                            }
                        }
                    }
                }
                ForEach(juegos, id: \.indice) { pareja in
                    fila(tienda.catalogoCompleto[
                            pareja.indice],
                         rango: pareja.rango,
                                 buscando: buscandoAhora,
                                 consulta: consulta,
                                 tema: tema)
                }
            }.temaFormulario()
            .searchable(text: $busqueda, prompt: "Buscar por nombre o ID del juego")
            // Sin autocorrección ni mayúscula
            // inicial (r252-07.5), como el
            // buscador propio de Biblioteca: un
            // nombre de juego o un title ID no
            // es una palabra del diccionario.
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        .onChange(of: busqueda) { _, nuevo in
            if nuevo.utf8.prefix(257).count > 256 {
                busqueda = textoAcotado(nuevo, maximo: 256)
            }
        }
            .navigationTitle("Juegos (\(numeroEspanol(tienda.catalogoCompleto.count)))")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { cerrar() }
                }
            }
        }
    }

    private func chip(_ texto: String, _ valor: String,
                      _ conteo: Int,
                      tema: TemaPeanuts) -> some View {
        // Elegido una vez (r190-07.7): se
        // comparaba tres veces por chip y
        // render (fondo, texto y rasgos),
        // como en los chips de Biblioteca.
        let elegido = filtro == valor
        return Button {
            filtro = valor
        } label: {
            Text("\(texto) (\(numeroEspanol(conteo)))")
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    // Elegido como los chips de Biblioteca
                    // (primario/sobrePrimario): el acento del
                    // sistema es azul, no el acento del
                    // tema, y blanco sobre el acento oscuro
                    // (amarillo) no se leía (r85).
                    elegido
                        ? tema.primario
                        : Color.secondary.opacity(0.15),
                    in: Capsule())
                .foregroundStyle(
                    elegido ? tema.sobrePrimario : tema.texto) // r265-07.3
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        // Como los chips de la biblioteca: el elegido
        // iba solo por color (r42).
        .accessibilityAddTraits(
            elegido
                ? AccessibilityTraits([.isButton, .isSelected])
                : .isButton)
        .accessibilityFocused(
            $focoVozCatalogo,
            equals: "filtro-" + valor)
    }

    @ViewBuilder
    private func fila(_ juego: JuegoCatalogo,
                      rango: Int?,
                      buscando: Bool,
                      consulta: String,
                      tema: TemaPeanuts) -> some View {
        // En biblioteca por el índice de
        // la tienda (r182-07.2), una vez
        // para destino y etiqueta; el
        // titleID es el id del juego.
        let enBiblioteca =
            tienda.indiceJuego(id: juego.titleID) != nil
        return NavigationLink {
            // En biblioteca ya juzgado con
            // el índice de la fila
            // (r158-07.2, r182-07.2): la
            // ficha escaneaba la biblioteca
            // entera (10 000 comparaciones)
            // en cada render. Al publicar la
            // tienda, el catálogo se repinta
            // y el destino se reconstruye,
            // como antes el escaneo en vivo.
            DetalleCatalogoView(
                juego: juego,
                enBiblioteca: enBiblioteca)
                .id(juego.titleID) // (r67)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(juego.nombreParaCatalogo)
                Text("\(juego.titleID) · versión con perfil "
                     + (juego.textoVersionesPantalla
                        ?? "sin registrar"))
                    .font(.caption).foregroundStyle(tema.texto2) // r250-07.2
                // En columna en tamaños
                // accesibles (r254-07.5): las
                // dos cápsulas en fila se
                // repartían el ancho y cada
                // una partía su texto en
                // sílabas; en el resto, la
                // fila de siempre.
                let disposicionEtiquetas =
                    tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(
                        alignment: .leading,
                        spacing: 6))
                    : AnyLayout(HStackLayout(
                        spacing: 6))
                disposicionEtiquetas {
                    // Una etiqueta, como la tarjeta del
                    // original: nuevo manda sobre companion.
                    if juego.esNuevo {
                        etiqueta("Nuevo en \(juego.nuevoEn ?? "0.2.3")",
                                 tema: tema)
                    } else if juego.companion {
                        etiqueta("Companion", tema: tema)
                    }
                    if enBiblioteca {
                        etiqueta("En tu biblioteca", tema: tema)
                    }
                }
                if buscando,
                   let motivo = juego.motivoBusquedaCatalogo(
                       consulta: consulta,
                       rango: rango) {
                    Text(motivo)
                        .font(.caption.bold())
                        .foregroundStyle(tema.acento)
                }
            }
        }
    }

    private func etiqueta(_ texto: String,
                          tema: TemaPeanuts) -> some View {
        Text(texto)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tema.acento.opacity(0.15),
                        in: Capsule())
    }
}

/// Ficha de un juego del catálogo (GameCatalogPage del
/// original): versiones que construye, qué volcar,
/// companion y quién lo trajo.
struct DetalleCatalogoView: View {
    let juego: JuegoCatalogo
    /// Del índice de la tienda al pintar
    /// la fila: con la ficha abierta un
    /// escaneo que añade o quita el
    /// juego repinta el catálogo y este
    /// valor (r35), sin escanear la
    /// biblioteca aquí (r158-07.2).
    let enBiblioteca: Bool

    var body: some View {
        Form {
            Section {
                LabeledContent("Title ID", value: juego.titleID)
                    .textSelection(.enabled)
                if juego.nombreParaCatalogo != juego.nombre {
                    LabeledContent("Nombre del perfil",
                                   value: juego.nombre)
                }
                LabeledContent(
                    "Versiones con perfil",
                    value: juego.textoVersionesPantalla
                        ?? "Sin registrar")
                if enBiblioteca {
                    LabeledContent("En tu biblioteca", value: "Sí")
                }
                if juego.esNuevo {
                    LabeledContent(
                        "Nuevo en \(juego.nuevoEn ?? "0.2.3")",
                        value: "Sí")
                }
            }
            Section("Qué volcar") {
                // Una vez (r182-07.8): se
                // calculaba para isEmpty y
                // otra vez para cuales.
                let cuales = juego.actualizacionesPantalla
                if cuales.isEmpty {
                    Text("Vuelca el juego base. Esta app lo "
                         + "construye sin actualización.")
                } else {
                    let texto = cuales.count == 1
                        ? cuales[0]
                        : cuales.dropLast()
                            .joined(separator: ", ")
                            + " o " + (cuales.last ?? "")
                    // Solo un title ID de 16 hex tiene
                    // actualización …800: con uno corto o
                    // SINID-… el recorte inventaba un ID
                    // («800» a secas) en la ficha (r33).
                    let updateID: String? =
                        juego.titleID.utf8.prefix(17)
                            .count == 16
                        && juego.titleID.utf8.allSatisfy({
                            (48...57).contains($0)
                                || (65...70).contains($0)
                                || (97...102).contains($0)
                        })
                        ? String(juego.titleID.dropLast(3))
                            + "800" : nil
                    Text("Vuelca el juego base y una de sus "
                         + "actualizaciones (\(texto)"
                         + (updateID.map {
                             "; title ID de la "
                                 + "actualización \($0)"
                           } ?? "")
                         + ")."
                         + (cuales.count > 1
                            ? " La más nueva es "
                                + "\(cuales.last ?? "")."
                            : "")
                         + (juego.construyeBaseSolo
                            ? " Sin actualización, el juego "
                                + "base también se construye."
                            : ""))
                }
            }
            if juego.companion {
                Section("Companion") {
                    Text("Tiene companion de doble pantalla: "
                         + "en iOS va como panel sobre el "
                         + "juego, desde su página, en "
                         + "Pantalla compañera.")
                }
            }
            if !juego.colaboradores.isEmpty {
                Section("Traído por") {
                    ForEach(juego.colaboradores, id: \.self) {
                        Text($0)
                    }
                }
            }
        }.temaFormulario()
            .navigationTitle(juego.nombreParaCatalogo)
    }
}

// Menú en el juego, companion en panel y overlay: ver EnJuego.swift.

// MARK: - Errores en español accionable

/// Un fallo del selector de documentos, en español y con qué hacer;
/// nunca el `localizedDescription` crudo del sistema. Cancelar el
/// selector no es un fallo: devuelve nil y no se avisa de nada.
func mensajeErrorSelector(_ error: Error, que: String) -> String? {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain,
       ns.code == NSUserCancelledError {
        return nil
    }
    if ns.domain == NSCocoaErrorDomain,
       ns.code == NSFileReadNoPermissionError {
        return "iOS no dio permiso para leer \(que). "
            + "Elígelo de nuevo en el selector; si está en iCloud, "
            + "descárgalo antes en Archivos."
    }
    return "No se pudo abrir el selector para elegir \(que). "
        + "Inténtalo de nuevo; si se repite, cierra y vuelve a abrir la app."
}

/// El motivo de un fallo, en español y en minúscula para
/// meterlo tras «No se pudo…:». Nunca el
/// `localizedDescription` crudo del sistema (en inglés en
/// muchos iPhone); los errores propios de Partidas ya traen
/// su motivo en español y se conserva.
func motivoErrorArchivo(_ error: Error) -> String {
    let ns = error as NSError
    if ns.domain == "Partidas" {
        return ns.localizedDescription
    }
    if ns.domain == NSURLErrorDomain {
        switch ns.code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "no hay conexión o el servidor no responde"
        case NSURLErrorTimedOut:
            return "la conexión tardó demasiado"
        case NSURLErrorCancelled:
            return "se canceló"
        default:
            return "la conexión falló"
        }
    }
    if ns.domain == NSCocoaErrorDomain {
        switch ns.code {
        case NSFileWriteOutOfSpaceError:
            return "no queda espacio libre en el iPhone"
        case NSFileReadNoSuchFileError, NSFileNoSuchFileError:
            return "el archivo ya no está donde estaba"
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
            return "iOS no dio permiso para leerlo o escribirlo"
        case NSFileWriteFileExistsError:
            return "ya existe un archivo con ese nombre"
        case NSUserCancelledError:
            return "se canceló"
        default:
            return "iOS lo rechazó"
        }
    }
    return "iOS lo rechazó"
}

/// Un fallo de archivo, en español y con qué hacer.
func mensajeErrorArchivo(_ error: Error, accion: String,
                         consejo: String) -> String {
    "No se pudo \(accion): \(motivoErrorArchivo(error)). \(consejo)"
}

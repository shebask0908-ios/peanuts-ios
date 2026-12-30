import CoreGraphics // r134 (06-4): CGFloat abajo, no via SwiftUI/UIKit
import CryptoKit
import Foundation // r134 (06-4): Data abajo
import SwiftUI
import UIKit

/// Temas de Peanuts Native, con sus colores exactos
/// (`app/src/main/res/values/peanuts_themes.xml` y `peanuts_classic_colors.xml`).
/// Sebastián: replicar los menús y el aspecto tal cual, en español.
struct TemaPeanuts: Identifiable {
    let nombre: String
    let fondo: Color
    let tarjeta: Color
    let bordeTarjeta: Color
    let tinte: Color
    let primario: Color
    let sobrePrimario: Color
    let texto: Color
    let texto2: Color
    let acento: Color
    let hoja: Color          // "Listo" (Ready)
    let peligro: Color
    var id: String { nombre }

    static func hex(_ valor: UInt32) -> Color {
        Color(red: Double((valor >> 16) & 0xFF) / 255,
              green: Double((valor >> 8) & 0xFF) / 255,
              blue: Double(valor & 0xFF) / 255)
    }

    /// Color que sigue el modo claro/oscuro del sistema, como
    /// los dos juegos de colores del Clásico del original
    /// (values/ y values-night/peanuts_classic_colors.xml).
    /// Aviso (naranja) legible en los dos esquemas: el
    /// naranja del sistema da 2,1:1 sobre las tarjetas
    /// claras (Clásico de día, Papel, Escarcha) y los
    /// avisos en caption no se leían; este da ≥4,5:1
    /// sobre tarjeta clara y conserva el del sistema
    /// en oscuro, donde ya daba ~8:1 (r85). Dinámico:
    /// sigue el esquema que temaFormulario fuerza.
    static let aviso = dinamico(claro: 0x9A5200,
                                 oscuro: 0xFF9F0A)

    static func dinamico(claro: UInt32, oscuro: UInt32) -> Color {
        Color(uiColor: UIColor { rasgos in
            let valor: UInt32 = rasgos.userInterfaceStyle == .dark
                ? oscuro : claro
            return UIColor(
                red: CGFloat((valor >> 16) & 0xFF) / 255,
                green: CGFloat((valor >> 8) & 0xFF) / 255,
                blue: CGFloat(valor & 0xFF) / 255,
                alpha: 1)
        })
    }

    /// Clásico: crema cálida de día y marrón noche de noche;
    /// sigue el modo oscuro del sistema, como el original
    /// («Follows Android's dark mode», Themes.line).
    static let clasico = TemaPeanuts(
        nombre: "Clásico",
        fondo: dinamico(claro: 0xFFF6E0, oscuro: 0x17120C),
        tarjeta: dinamico(claro: 0xFFFDF6, oscuro: 0x241C14),
        bordeTarjeta: dinamico(claro: 0xF1DFAE, oscuro: 0x3A2E20),
        tinte: dinamico(claro: 0xFFF0C2, oscuro: 0x3A2D17),
        primario: hex(0xFFD43B), sobrePrimario: hex(0x3B2611),
        texto: dinamico(claro: 0x3B2A1A, oscuro: 0xFFF1D2),
        texto2: dinamico(claro: 0x7A6347, oscuro: 0xCDB48C),
        acento: dinamico(claro: 0x9A6400, oscuro: 0xFFD43B),
        hoja: dinamico(claro: 0x1E5B3A, oscuro: 0x7FC79A),
        peligro: dinamico(claro: 0xB83A12, oscuro: 0xFF9670))

    /// Invierno (Winter): el tema limitado del original. No
    /// está en `todos`: solo sale en la lista, el primero,
    /// una vez desbloqueado por archivo (Themes.shown).
    static let invierno = TemaPeanuts(
        nombre: "Invierno",
        fondo: hex(0x0B1426), tarjeta: hex(0x13203A),
        bordeTarjeta: hex(0x26385A), tinte: hex(0x1B2B47),
        primario: hex(0xF4C866), sobrePrimario: hex(0x2B1B04),
        texto: hex(0xF2F6FC), texto2: hex(0xB7C4DA),
        acento: hex(0x8FCBFF), hoja: hex(0x86DDAA),
        peligro: hex(0xFF8F8F))

    /// En el orden de la página de temas del original
    /// (`Themes.ALL`, sin Personalizado, que va aparte y al
    /// final, y sin Invierno, que es limitado).
    static let todos: [TemaPeanuts] = [
        clasico,
        // Negro: negro verdadero, tarjetas apenas por encima
        TemaPeanuts(nombre: "Negro",
                    fondo: hex(0x000000), tarjeta: hex(0x141210), bordeTarjeta: hex(0x2A2622),
                    tinte: hex(0x221F1B), primario: hex(0xFFD43B), sobrePrimario: hex(0x3B2611),
                    texto: hex(0xF7F2EA), texto2: hex(0xADA497), acento: hex(0xFFD43B),
                    hoja: hex(0x7FC79A), peligro: hex(0xFF8A65)),
        // Aurora: verde azulado nocturno, botones violeta
        TemaPeanuts(nombre: "Aurora",
                    fondo: hex(0x071219), tarjeta: hex(0x0F1F27), bordeTarjeta: hex(0x1C333D),
                    tinte: hex(0x163039), primario: hex(0xB9A4FF), sobrePrimario: hex(0x1A0F3D),
                    texto: hex(0xE7F3F2), texto2: hex(0x9DBAB7), acento: hex(0xB9A4FF),
                    hoja: hex(0x74E0AE), peligro: hex(0xFF8F85)),
        // Contornos: pizarra y naranja sendero
        TemaPeanuts(nombre: "Contornos",
                    fondo: hex(0x12171A), tarjeta: hex(0x1A2125), bordeTarjeta: hex(0x2A3338),
                    tinte: hex(0x232C31), primario: hex(0xFF9F5A), sobrePrimario: hex(0x2E1404),
                    texto: hex(0xECEFEA), texto2: hex(0xA3AEAA), acento: hex(0xFF9F5A),
                    hoja: hex(0x8BD3A4), peligro: hex(0xFF8C82)),
        // Horizonte: noche ciruela y ámbar atardecer
        TemaPeanuts(nombre: "Horizonte",
                    fondo: hex(0x1B1230), tarjeta: hex(0x22172F), bordeTarjeta: hex(0x3A2A4A),
                    tinte: hex(0x31233F), primario: hex(0xFFB36B), sobrePrimario: hex(0x3A1A05),
                    texto: hex(0xFBF0F2), texto2: hex(0xCDB0C2), acento: hex(0xFFB36B),
                    hoja: hex(0x8EDDB0), peligro: hex(0xFF8A8A)),
        // Papel: el claro, papel cálido y botones azul tinta
        TemaPeanuts(nombre: "Papel",
                    fondo: hex(0xF5F2EA), tarjeta: hex(0xFFFDF8), bordeTarjeta: hex(0xE3DDD0),
                    tinte: hex(0xECE6DA), primario: hex(0x2D5BA8), sobrePrimario: hex(0xFFFFFF),
                    texto: hex(0x1E2226), texto2: hex(0x5A616B), acento: hex(0x2D5BA8),
                    hoja: hex(0x2E7A4E), peligro: hex(0xB3261E)),
        // Monocromo: solo grises
        TemaPeanuts(nombre: "Monocromo",
                    fondo: hex(0x111111), tarjeta: hex(0x1B1B1B), bordeTarjeta: hex(0x2E2E2E),
                    tinte: hex(0x262626), primario: hex(0xEDEDED), sobrePrimario: hex(0x111111),
                    texto: hex(0xF2F2F2), texto2: hex(0xA8A8A8), acento: hex(0xEDEDED),
                    hoja: hex(0xD4D4D4), peligro: hex(0xE6E6E6)),
        // Escarcha (Liquid frost): cristal helado claro, azul hielo
        TemaPeanuts(nombre: "Escarcha",
                    fondo: hex(0xE6EEF5), tarjeta: hex(0xF8FBFD), bordeTarjeta: hex(0xD2DEE8),
                    tinte: hex(0xE2EBF2), primario: hex(0x2C6CAA), sobrePrimario: hex(0xFFFFFF),
                    texto: hex(0x13202D), texto2: hex(0x4C5D6E), acento: hex(0x2C6CAA),
                    hoja: hex(0x2E7A4E), peligro: hex(0xB3261E)),
        // Iridiscente: noche, botones lila, foco cian
        TemaPeanuts(nombre: "Iridiscente",
                    fondo: hex(0x0E0B16), tarjeta: hex(0x17131F), bordeTarjeta: hex(0x2C2538),
                    tinte: hex(0x221C2E), primario: hex(0xF0A8E8), sobrePrimario: hex(0x2A0A28),
                    texto: hex(0xF5F0FA), texto2: hex(0xB9AFC8), acento: hex(0x8FE3E0),
                    hoja: hex(0x9BE8B4), peligro: hex(0xFF8F8F)),
        // Cristal (Lens): tinta profunda, paneles de cristal, perla
        TemaPeanuts(nombre: "Cristal",
                    fondo: hex(0x070A14), tarjeta: hex(0x161C30), bordeTarjeta: hex(0x2E3757),
                    tinte: hex(0x222A47), primario: hex(0xEAF2FF), sobrePrimario: hex(0x0B1430),
                    texto: hex(0xF5F8FF), texto2: hex(0xCDD5EC), acento: hex(0x9CCFFF),
                    hoja: hex(0x7FE3B0), peligro: hex(0xFF8FA0)),
        // Arte del juego: grises neutros bajo cualquier carátula
        TemaPeanuts(nombre: "Arte del juego",
                    fondo: hex(0x0E0D0C), tarjeta: hex(0x191714), bordeTarjeta: hex(0x2C2925),
                    tinte: hex(0x242120), primario: hex(0xFFD43B), sobrePrimario: hex(0x3B2611),
                    texto: hex(0xF7F2EA), texto2: hex(0xB8AFA3), acento: hex(0xFFD43B),
                    hoja: hex(0x7FC79A), peligro: hex(0xFF8A65)),
    ]

    /// Nombres en el orden que muestra la página de temas:
    /// Invierno primero si está desbloqueado, luego `todos` y
    /// Personalizado al final (Themes.shown + ALL).
    // Las dos listas una vez (r153-07.10): la
    // página de temas las reconstruía con map
    // en cada render. Devolver el array
    // estático comparte almacenamiento; quien
    // lo mute copia antes (CoW).
    private static let nombresSinInvierno: [String] =
        todos.map { $0.nombre } + ["Personalizado"]
    private static let nombresConInvierno: [String] =
        [invierno.nombre] + nombresSinInvierno

    static func nombresEnOrden(inviernoDesbloqueado: Bool) -> [String] {
        inviernoDesbloqueado
            ? nombresConInvierno : nombresSinInvierno
    }

    /// Una línea sobre qué es el tema (`Themes.line`, en español).
    static func descripcion(_ nombre: String) -> String {
        switch nombre {
        case "Negro": return "Negro verdadero, y nada se mueve."
        case "Aurora":
            return "Auroras boreales moviéndose despacio."
        case "Contornos":
            return "Las líneas de un mapa, quietas."
        case "Horizonte":
            return "Cielo arriba, colinas abajo. Estrellitas a la deriva."
        case "Papel":
            return "Claro y tranquilo, igual de día que de noche."
        case "Monocromo":
            return "Solo grises, del blanco al negro. Nada se mueve."
        case "Escarcha":
            return "Cristal helado, con formas de luz fluyendo detrás."
        case "Iridiscente":
            return "Colores que cambian como una pompa de jabón, despacio."
        case "Cristal":
            return "Paneles de cristal claro que doblan la luz de detrás."
        case "Arte del juego":
            return "El juego en el que estás llena la pantalla, difuminado."
        case "Personalizado":
            return "Tu propio color de fondo, con tu acento."
        case "Invierno":
            return "Edición limitada, invierno de 2026. Nieve cayendo suave."
        default:
            return "Cacahuetes a la deriva. Sigue el modo oscuro del sistema."
        }
    }

    // Por nombre en diccionario
    // (r173-07.8): buscar() recorria los
    // temas comparando nombres en cada
    // nombreVisible (buscador por tecla y
    // pagina de temas por render) y el
    // color personalizado se buscaba
    // lineal entre los doce en cada
    // personalizado()/atenuacionMinima().
    // El primero gana, como first.
    private static let porNombre: [String: TemaPeanuts] = {
        var salida: [String: TemaPeanuts] = [:]
        for tema in todos where salida[tema.nombre] == nil {
            salida[tema.nombre] = tema
        }
        return salida
    }()

    // Nombre enorme = desconocido (r175-07.7):
    // un tema/fondo/acento/color restaurado de
    // megas no se cacheaba (r174-07.3) pero se
    // hasheaba en porNombre/colorPorNombre y se
    // comparaba en los switch de suelo/acento en
    // cada acceso a `tema` de cada vista. Ningún
    // nombre real pasa de 64 bytes: más largo ya
    // caía al defecto, como ahora sin tocarlo.
    private static func corto(_ nombre: String) -> String {
        nombre.utf8.prefix(65).count <= 64 ? nombre : ""
    }

    static func buscar(_ nombre: String) -> TemaPeanuts {
        let nombre = corto(nombre)
        if nombre == invierno.nombre { return invierno }
        return porNombre[nombre] ?? clasico
    }

    /// Tema personalizado del original: un fondo (página, tarjetas, texto,
    /// Listo y avisos) + un acento (botones y foco), colores exactos de
    /// PeanutsGround.* y PeanutsAccent.* en peanuts_themes.xml.
    static let fondosPersonalizados = ["Carbón", "Medianoche", "Bosque", "Claro"]
    static let acentosPersonalizados = ["Amarillo", "Naranja", "Coral", "Rosa",
                                        "Violeta", "Azul", "Cian", "Verde",
                                        "Lima", "Plata"]

    /// Colores de fondo del personalizado (CustomTheme
    /// COLOURS/COLOUR_NAMES, en su orden, nombres en español).
    static let coloresPersonalizados: [(nombre: String, valor: UInt32)] = [
        ("Pizarra", 0x2B3A55), ("Verde azulado", 0x1F4E5F),
        ("Pino", 0x2F5D3A), ("Bronce", 0x5C4A1E),
        ("Ladrillo", 0x6B2E2E), ("Ciruela", 0x5A2D5E),
        ("Iris", 0x3B3355), ("Grafito", 0x3A3A3A),
        ("Niebla", 0xC9D6E8), ("Arena", 0xE8D9C4),
        ("Salvia", 0xD5E8D4), ("Rosa", 0xF0D3DC),
    ]

    /// Nombres de los colores, una vez
    /// (r191-07.8): el map se remontaba
    /// al decodificar los ajustes.
    /// Mismos nombres y orden.
    static let nombresColoresPersonalizados:
        [String] = coloresPersonalizados.map {
            $0.nombre
        }
    private static let colorPorNombre: [String: UInt32] = {
        var salida: [String: UInt32] = [:]
        for color in coloresPersonalizados
        where salida[color.nombre] == nil {
            salida[color.nombre] = color.valor
        }
        return salida
    }()

    static func personalizado(fondo: String, acento: String) -> TemaPeanuts {
        personalizado(fondo: fondo, acento: acento,
                      color: nil, atenuacion: 0)
    }

    /// Personalizado con color de fondo: el color elegido,
    /// atenuado hacia el fondo (ground) al menos lo que el
    /// texto tranquilo necesita para leerse (Shade.least,
    /// contraste 4,6:1) y más si el jugador pide más
    /// atenuación (CustomTheme.dim). Sin color, el fondo es
    /// el del ground, como antes. La imagen de fondo, los
    /// paneles/esquinas/foco y exportar/importar del original
    /// aún no están: el fondo de las pantallas es un Color y
    /// eso pide tocar su render (otro frente).
    static func personalizado(fondo: String, acento: String,
                              color: String?,
                              atenuacion: Double) -> TemaPeanuts {
        let g = suelo(corto(fondo))
        let acento = corto(acento)
        // Acento en versión para fondos oscuros o para Claro, como el original.
        let claro = g.8 == 1
        let a: (UInt32, UInt32)
        switch (acento, claro) {
        case ("Naranja", false): a = (0xFF9F5A, 0x2E1404)
        case ("Naranja", true): a = (0xB04E18, 0xFFFFFF)
        case ("Coral", false): a = (0xFF8A7A, 0x3A0F0A)
        case ("Coral", true): a = (0xB83A2E, 0xFFFFFF)
        case ("Rosa", false): a = (0xFF8FC8, 0x3A0A24)
        case ("Rosa", true): a = (0xA83370, 0xFFFFFF)
        case ("Violeta", false): a = (0xB9A4FF, 0x1A0F3D)
        case ("Violeta", true): a = (0x5B45B8, 0xFFFFFF)
        case ("Azul", false): a = (0x8DB8FF, 0x0A1A3A)
        case ("Azul", true): a = (0x2D5BA8, 0xFFFFFF)
        case ("Cian", false): a = (0x6FD8E8, 0x062A30)
        case ("Cian", true): a = (0x0B6E80, 0xFFFFFF)
        case ("Verde", false): a = (0x8EDDB0, 0x0E2619)
        case ("Verde", true): a = (0x2E7A4E, 0xFFFFFF)
        case ("Lima", false): a = (0xCBE36A, 0x1F2A05)
        case ("Lima", true): a = (0x4F6B0E, 0xFFFFFF)
        case ("Plata", false): a = (0xE4E0D8, 0x24211D)
        case ("Plata", true): a = (0x4A4F57, 0xFFFFFF)
        case (_, true): a = (0x8A6400, 0xFFFFFF)
        default: a = (0xFFD43B, 0x3B2611)
        }
        var fondoPagina: UInt32 = g.0
        if let color,
           let elegido = colorPorNombre[corto(color)] {
            let minima: Double = atenuacionMinima(
                color: elegido, fondo: g.0, textoTranquilo: g.5)
            // NaN guardado (r136-07.1): max/min lo
            // dejaban pasar y mezclado lo leía como
            // parte 0, fondo sin atenuar y texto
            // tranquilo ilegible; manda la mínima,
            // como valorAtenuacion en el deslizador.
            // Al paso de 1 % (r228-07.1), como
            // valorAtenuacion: el % enseñado es el
            // que mezcla, sin fracción escondida.
            let parte: Double = atenuacion.isFinite
                ? min(0.95, max(minima,
                    (atenuacion * 100).rounded() / 100))
                : minima
            fondoPagina = mezclado(elegido, hacia: g.0,
                                   parte: parte)
        }
        return TemaPeanuts(nombre: "Personalizado",
                           fondo: hex(fondoPagina), tarjeta: hex(g.1), bordeTarjeta: hex(g.2),
                           tinte: hex(g.3), primario: hex(a.0), sobrePrimario: hex(a.1),
                           texto: hex(g.4), texto2: hex(g.5), acento: hex(a.0),
                           hoja: hex(g.6), peligro: hex(g.7))
    }

    private static func suelo(_ fondo: String)
        -> (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
            UInt32, UInt32, UInt32) {
        switch fondo {
        case "Medianoche": return (0x0B1020, 0x141A2E, 0x26304A, 0x1C2440, 0xEEF2F8, 0xA9B4C8, 0x7FD6A6, 0xFF8F85, 0)
        case "Bosque": return (0x0C1511, 0x14201A, 0x25352C, 0x1C2B23, 0xEDF3EE, 0xA6B8AD, 0x8EDDB0, 0xFF8C82, 0)
        case "Claro": return (0xF4F1EC, 0xFFFFFF, 0xE2DDD4, 0xECE7DF, 0x1E2226, 0x59606A, 0x2E7A4E, 0xB3261E, 1)
        default: return (0x0E0D0C, 0x191714, 0x2C2925, 0x242120, 0xF7F2EA, 0xB8AFA3, 0x7FC79A, 0xFF8A65, 0)
        }
    }

    /// La mínima del color/fondo elegidos: el slider de
    /// atenuación nace ahí, como ThemePage (r61).
    static func atenuacionMinima(fondo: String,
                                 color: String?) -> Double {
        guard let color,
              let elegido = colorPorNombre[corto(color)]
        else { return 0 }
        let g = suelo(corto(fondo))
        return atenuacionMinima(color: elegido,
                                fondo: g.0, textoTranquilo: g.5)
    }

    /// Tema efectivo según ajustes (incluye Personalizado).
    /// Invierno sin desbloquear lee como Clásico, como
    /// `Themes.current` con una elección restaurada.
    // Último tema efectivo, cacheado
    // (r153-07.1): cada vista pide `tema` por
    // acceso (una tarjeta de biblioteca, 4-6
    // veces entre carátula y textos; cada
    // Form, otras tantas vía TemaFormulario)
    // y con Personalizado cada acceso montaba
    // el tema entero: suelo, acento, búsqueda
    // del color, atenuación mínima con su
    // cerrojo y diccionario, mezcla y once
    // Color. Función pura de estos seis
    // campos; una entrada con cerrojo, como
    // la caché de atenuación. La atenuación
    // se normaliza en la clave: no finita
    // manda la mínima en personalizado() y
    // fuera de 0...0,95 se recorta igual, así
    // que esos valores comparten entrada sin
    // cambiar el tema. Sin cachear si algún
    // nombre es enorme (ajuste restaurado):
    // comparar la clave costaría lo que
    // buscar() ya paga.
    private static let cerrojoEfectivo = NSLock()
    nonisolated(unsafe) private static var
        cacheEfectivo: (tema: String, fondo: String,
                        acento: String, color: String,
                        invierno: Bool,
                        atenuacion: Double,
                        efectivo: TemaPeanuts)?

    static func efectivo(_ ajustes: AjustesApp) -> TemaPeanuts {
        let atenuacion = ajustes
            .temaAtenuacionPersonalizado
        // Sin array clave (r155-07.6): cada
        // acceso a `tema` de cada vista y
        // tarjeta asignaba el array de
        // cuatro cadenas y lo recorría con
        // allSatisfy antes del cerrojo.
        // Mismos campos, misma comparación.
        let atenuacionClave = atenuacion.isFinite
            ? min(0.95, max(0, atenuacion)) : -1
        // Tope por prefijo (r174-07.3): un
        // nombre restaurado de megas se
        // contaba entero (cuatro veces) en
        // cada acceso a `tema` de cada
        // vista/tarjeta solo para no
        // cachearlo. Mismo cacheable.
        // Campos del personalizado solo
        // con ese tema (r193-07.2): con un
        // tema normal (lo común) fondo,
        // acento y color no entran en el
        // efectivo, pero se contaban por
        // prefijo y se comparaban contra
        // la caché en cada acceso a `tema`
        // de cada vista/tarjeta. Sin ellos
        // el tema y su caché son los
        // mismos; con Personalizado se
        // juzgan y comparan como antes.
        let esPersonalizado =
            ajustes.tema == "Personalizado"
        let cacheable = ajustes.tema.utf8
                .prefix(65).count <= 64
            && (!esPersonalizado
                || (ajustes.temaFondoPersonalizado.utf8
                        .prefix(65).count <= 64
                    && ajustes
                        .temaAcentoPersonalizado.utf8
                        .prefix(65).count <= 64
                    && ajustes
                        .temaColorPersonalizado.utf8
                        .prefix(65).count <= 64))
        if cacheable {
            cerrojoEfectivo.lock()
            let guardado = cacheEfectivo
            cerrojoEfectivo.unlock()
            if let guardado,
               guardado.tema == ajustes.tema,
               !esPersonalizado
                   || (guardado.fondo
                           == ajustes
                               .temaFondoPersonalizado
                       && guardado.acento
                           == ajustes
                               .temaAcentoPersonalizado
                       && guardado.color
                           == ajustes
                               .temaColorPersonalizado
                       && guardado.atenuacion
                           == atenuacionClave),
               guardado.invierno
                   == ajustes.temaInviernoDesbloqueado {
                return guardado.efectivo
            }
        }
        let tema: TemaPeanuts
        if esPersonalizado {
            tema = personalizado(
                fondo: ajustes.temaFondoPersonalizado,
                acento: ajustes.temaAcentoPersonalizado,
                color: ajustes.temaColorPersonalizado,
                atenuacion: atenuacion)
        } else if ajustes.tema == invierno.nombre,
                  !ajustes.temaInviernoDesbloqueado {
            tema = clasico
        } else {
            tema = buscar(ajustes.tema)
        }
        if cacheable {
            cerrojoEfectivo.lock()
            cacheEfectivo = (ajustes.tema,
                             ajustes.temaFondoPersonalizado,
                             ajustes.temaAcentoPersonalizado,
                             ajustes.temaColorPersonalizado,
                             ajustes.temaInviernoDesbloqueado,
                             atenuacionClave, tema)
            cerrojoEfectivo.unlock()
        }
        return tema
    }

    /// Nombre que se enseña como elegido: el del tema efectivo
    /// (Invierno sin desbloquear y un nombre desconocido leen
    /// como Clásico, `Themes.current`).
    static func nombreVisible(_ ajustes: AjustesApp) -> String {
        // Sin construir el tema (r152-07.3):
        // con Personalizado, efectivo()
        // montaba el tema entero (atenuación
        // y colores) solo para leer su
        // nombre, y se pide en el buscador
        // por tecla y dos veces por render
        // de la página de temas. Mismos
        // nombres que efectivo().
        if ajustes.tema == "Personalizado" {
            return "Personalizado"
        }
        if ajustes.tema == invierno.nombre,
           !ajustes.temaInviernoDesbloqueado {
            return clasico.nombre
        }
        return buscar(ajustes.tema).nombre
    }

    // MARK: - Atenuación (Shade)

    /// `color` con la parte `parte` de `hacia` encima, opaco
    /// (Shade.blend).
    static func mezclado(_ color: UInt32, hacia: UInt32,
                         parte: Double) -> UInt32 {
        // parte fuera de 0...1 (o NaN de un ajuste
        // guardado roto) salía de 0...255 y UInt32(...)
        // crasheaba al pintar el tema.
        let parte = parte.isFinite
            ? min(1, max(0, parte)) : 0
        func canal(_ desplazamiento: UInt32) -> UInt32 {
            let a: Double = Double((color >> desplazamiento) & 0xFF)
            let b: Double = Double((hacia >> desplazamiento) & 0xFF)
            return UInt32((a * (1 - parte) + b * parte).rounded())
        }
        return (canal(16) << 16) | (canal(8) << 8) | canal(0)
    }

    /// La menor atenuación (0...0,95) con la que el texto
    /// tranquilo da 4,6:1 sobre el color atenuado
    /// (Shade.least de un color).
    // Cacheada (r148-07.6): efectivo() se pide
    // por render y cada vez recorría hasta 96
    // pasos con tres pow() por luminancia,
    // para 12 colores x 4 fondos reales.
    // Función pura de la terna; tope y cerrojo.
    private static let cerrojoAtenuacion = NSLock()
    // Clave sin array (r174-07.4): el
    // literal [color, fondo, texto]
    // asignaba y hasheaba un array en
    // cada llamada (slider y buscador
    // por tecla/render).
    private struct ClaveAtenuacion: Hashable {
        let color: UInt32
        let fondo: UInt32
        let textoTranquilo: UInt32
    }
    nonisolated(unsafe) private static var
        cacheAtenuacion: [ClaveAtenuacion: Double] = [:]

    static func atenuacionMinima(color: UInt32, fondo: UInt32,
                                 textoTranquilo: UInt32) -> Double {
        let clave = ClaveAtenuacion(
            color: color, fondo: fondo,
            textoTranquilo: textoTranquilo)
        cerrojoAtenuacion.lock()
        let cacheada = cacheAtenuacion[clave]
        cerrojoAtenuacion.unlock()
        if let cacheada { return cacheada }
        var minima = 0.95
        // Luminancia del texto una vez
        // (r174-07.4): contraste la
        // recalculaba (tres pow) en cada
        // uno de los 96 pasos, y el texto
        // no cambia entre pasos. Mismo
        // contraste y misma mínima.
        let luminanciaTexto = luminancia(textoTranquilo)
        for paso in 0...95 {
            let parte: Double = Double(paso) / 100
            let luminanciaMezcla = luminancia(
                mezclado(color, hacia: fondo, parte: parte))
            if contraste(luminanciaA: luminanciaMezcla,
                         luminanciaB: luminanciaTexto) >= 4.6 {
                minima = parte
                break
            }
        }
        cerrojoAtenuacion.lock()
        if cacheAtenuacion.count < 256 {
            cacheAtenuacion[clave] = minima
        }
        cerrojoAtenuacion.unlock()
        return minima
    }

    private static func contraste(luminanciaA: Double,
                                  luminanciaB: Double) -> Double {
        (max(luminanciaA, luminanciaB) + 0.05)
            / (min(luminanciaA, luminanciaB) + 0.05)
    }

    private static func luminancia(_ color: UInt32) -> Double {
        func lineal(_ desplazamiento: UInt32) -> Double {
            let v: Double = Double((color >> desplazamiento) & 0xFF) / 255
            return v <= 0.03928 ? v / 12.92
                : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lineal(16) + 0.7152 * lineal(8)
            + 0.0722 * lineal(0)
    }

    // MARK: - Desbloqueo de Invierno (ThemeUnlock)

    /// SHA-256 del código de Invierno, el mismo que guarda el
    /// original (`ThemeUnlock.KNOWN`): el archivo no se puede
    /// fabricar desde las fuentes.
    private static let huellaInvierno: String =
        "8c5a3cff8e66aa65609fb9296ffce665137c5bda075cd6cdb6fe51013b7fcbdc"

    /// ¿El nombre de entrada es el de desbloqueo,
    /// por bytes (r149-07.8)? Se construía un
    /// String UTF-8 por entrada (cientos de
    /// miles mínimas en 16 MiB, dos pasadas del
    /// central y el escaneo local) solo para
    /// compararlo con el literal. Mismo
    /// veredicto: el literal es ASCII y un
    /// nombre que no sea esos 18 bytes no casa,
    /// sea UTF-8 válido o no.
    private static let nombreDesbloqueoBytes: [UInt8] =
        Array("peanuts-unlock.txt".utf8)

    private static func esNombreDesbloqueo(
        _ bytes: [UInt8], _ inicio: Int,
        _ largo: Int) -> Bool {
        let buscado = nombreDesbloqueoBytes
        guard largo == buscado.count,
              inicio >= 0,
              inicio + largo <= bytes.count
        else { return false }
        for k in 0..<largo
        where bytes[inicio + k] != buscado[k] {
            return false
        }
        return true
    }

    /// El tema que desbloquea este archivo, o nil: un zip con
    /// una entrada `peanuts-unlock.txt` de líneas
    /// `theme=<clave>` y `code=<código>`, como el original.
    /// Devuelve el nombre en español («Invierno»).
    static func temaDesbloqueado(porArchivo datos: Data) -> String? {
        guard let texto = entradaDesbloqueo(datos) else { return nil }
        var tema: String?
        var codigo: String?
        // Como ThemeUnlock: split("\\r?\\n") y trim()
        // de Java. .newlines partía también por
        // U+2028/CR suelto y .whitespaces recortaba el
        // NBSP: un archivo que allí no desbloquea
        // desbloqueaba aquí (r54).
        // Sin split (r204-07.10): split
        // materializaba el array de
        // trozos de todas las líneas
        // (hasta 4 KB) antes de mirar
        // la primera. Se recorre por
        // índices con las vacías
        // incluidas, como split con
        // omittingEmptySubsequences en
        // false (la vacía no trae «=» y
        // se salta igual). Mismas
        // líneas y mismo veredicto.
        var inicioLinea = texto.startIndex
        while true {
            // Por grafema, como split:
            // un CRLF es un solo
            // Character y no parte.
            var finLinea = inicioLinea
            while finLinea < texto.endIndex,
                  texto[finLinea] != "\n" {
                finLinea = texto.index(
                    after: finLinea)
            }
            let linea = texto[
                inicioLinea..<finLinea]
            let esUltima = finLinea
                == texto.endIndex
            if !esUltima {
                inicioLinea = texto.index(
                    after: finLinea)
            }
            if let corte = linea.firstIndex(of: "=") {
            // Clave por trozo y valor solo si manda
            // (r177-07.9): clave y valor se copiaban
            // y recortaban por línea (hasta 4 KB)
            // aunque la clave no fuera theme/code.
            let clave = ModKits.recortarJavaTrozo(
                linea[..<corte])
            if clave == "theme" || clave == "code" {
                let valor = String(ModKits
                    .recortarJavaTrozo(
                        linea[linea.index(after: corte)...]))
                if clave == "theme" { tema = valor }
                if clave == "code" { codigo = valor }
            }
            }
            if esUltima { break }
        }
        guard tema == "winter", let codigo else { return nil }
        // Huella con la tabla de siempre
        // (r177-07.9): String(format:) por byte y
        // joined asignaban 33 cadenas.
        let huella = ModKits.sha256Hex(Data(codigo.utf8))
        return huella == huellaInvierno ? invierno.nombre : nil
    }

    /// La entrada de desbloqueo del zip (máx. 4 KB, como el
    /// original), guardada o deflate (Inflar, el lector de
    /// FormatoPncV2). Solo se mira la primera entrada con ese
    /// nombre; un zip ilegible no desbloquea nada.
    private static func entradaDesbloqueo(_ datos: Data) -> String? {
        // Primero el directorio central: un zip escrito en
        // flujo (data descriptor, bit 3) lleva los tamaños
        // a cero en la cabecera local y el escaneo local no
        // encontraba la entrada ni saltaba a la siguiente,
        // aunque el ZipInputStream del original lo lee sin
        // problema (r35). Sin directorio central legible se
        // cae al escaneo local de siempre.
        // Una sola copia a bytes (r146-07.5): el
        // central y el escaneo local copiaban cada
        // uno el archivo entero (hasta 16 MiB del
        // llamador) a [UInt8].
        let bytes = [UInt8](datos)
        let central = entradaDesbloqueoCentral(bytes)
        if central.encontrada { return central.texto }
        return entradaDesbloqueoLocal(bytes)
    }

    /// La entrada según el directorio central (EOCD +
    /// cabeceras PK\x01\x02), con el extra zip64 cuando un
    /// tamaño o el desplazamiento vienen saturados.
    /// `encontrada` distingue «no hay directorio/entrada»
    /// (se prueba el escaneo local) de «la entrada está
    /// pero no vale» (no desbloquea, como el original).
    private static func entradaDesbloqueoCentral(
        _ bytes: [UInt8]) -> (encontrada: Bool, texto: String?) {
        func u16(_ i: Int) -> Int? {
            guard i >= 0, i + 1 < bytes.count else { return nil }
            return Int(bytes[i]) | Int(bytes[i + 1]) << 8
        }
        func u32(_ i: Int) -> Int? {
            guard i >= 0, i + 3 < bytes.count else { return nil }
            return Int(bytes[i]) | Int(bytes[i + 1]) << 8
                | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
        }
        func u64(_ i: Int) -> UInt64? {
            guard i >= 0, i + 7 < bytes.count else { return nil }
            var valor: UInt64 = 0
            for k in 0..<8 {
                valor |= UInt64(bytes[i + k]) << UInt64(8 * k)
            }
            return valor
        }
        guard bytes.count >= 22 else { return (false, nil) }
        // EOCD: firma PK\x05\x06 con su comentario cerrando
        // el archivo, en los últimos 64 KB + 22.
        var eocd: Int?
        let suelo = max(0, bytes.count - 22 - 65_535)
        var i = bytes.count - 22
        while i >= suelo {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B,
               bytes[i + 2] == 0x05, bytes[i + 3] == 0x06,
               let comentario = u16(i + 20),
               i + 22 + comentario == bytes.count {
                eocd = i
                break
            }
            i -= 1
        }
        guard let eocd, let entradas16 = u16(eocd + 10),
              let cdTam32 = u32(eocd + 12),
              let cdInicio32 = u32(eocd + 16)
        else { return (false, nil) }
        var entradas = entradas16
        var cdTam = cdTam32
        var cdInicio = cdInicio32
        if entradas == 0xFFFF || cdTam == 0xFFFF_FFFF
            || cdInicio == 0xFFFF_FFFF {
            // EOCD zip64 (localizador PK\x06\x07 justo
            // antes del EOCD y registro PK\x06\x06):
            // un zip pequeño escrito con extensiones
            // zip64 saturaba los campos clásicos y
            // caía al escaneo local, que con
            // descriptor de datos no encuentra la
            // entrada; el lector en flujo del
            // original lo desbloquea (r73).
            let loc = eocd - 20
            guard loc >= 0,
                  bytes[loc] == 0x50, bytes[loc + 1] == 0x4B,
                  bytes[loc + 2] == 0x06,
                  bytes[loc + 3] == 0x07,
                  u32(loc + 4) == 0, u32(loc + 16) == 1,
                  let rec64 = u64(loc + 8),
                  rec64 <= UInt64(bytes.count),
                  let total64 = u64(Int(rec64) + 32),
                  let tam64 = u64(Int(rec64) + 40),
                  let inicio64 = u64(Int(rec64) + 48),
                  Int(rec64) + 56 <= loc,
                  bytes[Int(rec64)] == 0x50,
                  bytes[Int(rec64) + 1] == 0x4B,
                  bytes[Int(rec64) + 2] == 0x06,
                  bytes[Int(rec64) + 3] == 0x06,
                  u32(Int(rec64) + 16) == 0,
                  u32(Int(rec64) + 20) == 0,
                  total64 <= UInt64(bytes.count),
                  tam64 <= UInt64(bytes.count),
                  inicio64 <= UInt64(bytes.count)
            else { return (false, nil) }
            entradas = Int(total64)
            cdTam = Int(tam64)
            cdInicio = Int(inicio64)
        }
        guard cdInicio + cdTam <= bytes.count
        else { return (false, nil) }
        // Duplicadas con el mismo nombre: el original lee
        // en flujo y gana la primera del archivo; el
        // central puede listarlas en otro orden y aquí
        // ganaba la primera del central, otra entrada
        // (r55). Se elige la de menor desplazamiento
        // local antes de procesar ninguna.
        var posElegida: Int?
        var posPrimera: Int?
        var offsetElegido = UInt64.max
        var pre = cdInicio
        for _ in 0..<entradas {
            guard pre + 46 <= cdInicio + cdTam,
                  bytes[pre] == 0x50, bytes[pre + 1] == 0x4B,
                  bytes[pre + 2] == 0x01, bytes[pre + 3] == 0x02,
                  let nLargo = u16(pre + 28),
                  let eLargo = u16(pre + 30),
                  let cLargo = u16(pre + 32),
                  let comprimido32 = u32(pre + 20),
                  let sinComprimir32 = u32(pre + 24),
                  let off32 = u32(pre + 42),
                  pre + 46 + nLargo + eLargo + cLargo
                      <= cdInicio + cdTam
            else { return (false, nil) }
            if esNombreDesbloqueo(bytes, pre + 46,
                                  nLargo) {
                if posPrimera == nil { posPrimera = pre }
                // Desplazamiento ZIP64 también al elegir
                // (r124-07.1): con el clásico saturado, una
                // duplicada posterior con offset clásico
                // menor ganaba a la primera real del flujo.
                var off: UInt64? = UInt64(off32)
                if off32 == 0xFFFF_FFFF {
                    off = nil
                    let extraInicio = pre + 46 + nLargo
                    var campo = extraInicio
                    while campo + 4 <= extraInicio + eLargo {
                        guard let id = u16(campo),
                              let tam = u16(campo + 2),
                              campo + 4 + tam
                                <= extraInicio + eLargo
                        else { break }
                        if id == 0x0001 {
                            let finCampo = campo + 4 + tam
                            var cursor = campo + 4
                            if sinComprimir32 == 0xFFFF_FFFF {
                                cursor += 8
                            }
                            if comprimido32 == 0xFFFF_FFFF {
                                cursor += 8
                            }
                            if cursor + 8 <= finCampo {
                                off = u64(cursor)
                            }
                            break
                        }
                        campo += 4 + tam
                    }
                }
                if let off, off < offsetElegido {
                    offsetElegido = off
                    posElegida = pre
                }
            }
            pre += 46 + nLargo + eLargo + cLargo
        }
        // Sin desplazamiento resoluble, la primera
        // encontrada sigue siendo la que la segunda
        // pasada rechaza como inválida (r124-07.1).
        posElegida = posElegida ?? posPrimera
        // Sin segunda pasada (r190-07.1):
        // la primera ya validó la
        // estructura de todas las entradas
        // (firma, largos y cotas) y eligió
        // la del desbloqueo; recorrer el
        // central otra vez desde el
        // principio revalidaba hasta
        // cientos de miles de entradas
        // mínimas de un zip artesanal para
        // llegar a la misma. Sin elegida
        // no hay entrada, como al agotar
        // la segunda pasada. Mismo
        // veredicto.
        guard let posElegida else {
            return (false, nil)
        }
        var pos = posElegida
        for _ in 0..<1 {
            guard pos + 46 <= cdInicio + cdTam,
                  bytes[pos] == 0x50, bytes[pos + 1] == 0x4B,
                  bytes[pos + 2] == 0x01, bytes[pos + 3] == 0x02,
                  let banderas = u16(pos + 8),
                  let metodo = u16(pos + 10),
                  let crcCentral = u32(pos + 16),
                  let comprimido32 = u32(pos + 20),
                  let sinComprimir32 = u32(pos + 24),
                  let nombreLargo = u16(pos + 28),
                  let extraLargo = u16(pos + 30),
                  let comentarioLargo = u16(pos + 32),
                  let offset32 = u32(pos + 42)
            else { return (false, nil) }
            let nombreInicio = pos + 46
            let extraInicio = nombreInicio + nombreLargo
            let siguiente = extraInicio + extraLargo + comentarioLargo
            guard siguiente <= cdInicio + cdTam else {
                return (false, nil)
            }
            if esNombreDesbloqueo(bytes, nombreInicio,
                                  nombreLargo),
               pos == posElegida {
                var comprimido = UInt64(comprimido32)
                var sinComprimir = UInt64(sinComprimir32)
                var offset = UInt64(offset32)
                if comprimido32 == 0xFFFF_FFFF
                    || sinComprimir32 == 0xFFFF_FFFF
                    || offset32 == 0xFFFF_FFFF {
                    // Extra zip64 (0x0001): sin comprimir,
                    // comprimido y desplazamiento, solo los
                    // que venían saturados, en ese orden.
                    var campo = extraInicio
                    var resuelto = false
                    while campo + 4 <= extraInicio + extraLargo {
                        guard let id = u16(campo),
                              let tam = u16(campo + 2),
                              campo + 4 + tam
                                <= extraInicio + extraLargo
                        else { break }
                        if id == 0x0001 {
                            // Cada valor dentro del campo
                            // extra: u64 solo miraba el
                            // archivo entero y un extra
                            // truncado leía el campo o el
                            // comentario siguiente como
                            // tamaño/desplazamiento.
                            let finCampo = campo + 4 + tam
                            var cursor = campo + 4
                            if sinComprimir32 == 0xFFFF_FFFF {
                                guard cursor + 8 <= finCampo,
                                      let v = u64(cursor)
                                else { return (true, nil) }
                                sinComprimir = v
                                cursor += 8
                            }
                            if comprimido32 == 0xFFFF_FFFF {
                                guard cursor + 8 <= finCampo,
                                      let v = u64(cursor)
                                else { return (true, nil) }
                                comprimido = v
                                cursor += 8
                            }
                            if offset32 == 0xFFFF_FFFF {
                                guard cursor + 8 <= finCampo,
                                      let v = u64(cursor)
                                else { return (true, nil) }
                                offset = v
                            }
                            resuelto = true
                            break
                        }
                        campo += 4 + tam
                    }
                    guard resuelto else { return (true, nil) }
                }
                // Sin comprimir declarado dentro del
                // tope antes de copiar/inflar, y sin
                // cifrar (bit 0): una entrada guardada
                // de MiB se copiaba entera para tirar
                // luego por el tope de 4 KB.
                guard offset <= UInt64(bytes.count),
                      comprimido <= UInt64(bytes.count),
                      sinComprimir <= 4096,
                      metodo != 0 || comprimido <= 4096,
                      banderas & 1 == 0
                else { return (true, nil) }
                let local = Int(offset)
                guard local + 30 <= bytes.count,
                      bytes[local] == 0x50, bytes[local + 1] == 0x4B,
                      bytes[local + 2] == 0x03,
                      bytes[local + 3] == 0x04,
                      let banderasLocal = u16(local + 6),
                      let metodoLocal = u16(local + 8),
                      let nombreLocal = u16(local + 26),
                      let extraLocal = u16(local + 28),
                      banderasLocal & 1 == 0,
                      metodoLocal == metodo
                else { return (true, nil) }
                // La cabecera local tiene que ser la
                // misma entrada que nombra el central:
                // sin contrastar, un central falso
                // apuntaba a los datos de otra entrada
                // y desbloqueaba con un código que el
                // lector en flujo del original nunca
                // veía bajo ese nombre (r36 nombrado).
                let nombreLocalInicio = local + 30
                guard nombreLocalInicio + nombreLocal
                        <= bytes.count,
                      esNombreDesbloqueo(
                          bytes, nombreLocalInicio,
                          nombreLocal)
                else { return (true, nil) }
                let datosInicio = local + 30 + nombreLocal + extraLocal
                let datosFin = datosInicio + Int(comprimido)
                guard datosInicio <= bytes.count,
                      datosFin <= bytes.count
                else { return (true, nil) }
                let crudo = Data(bytes[datosInicio..<datosFin])
                let claro: Data?
                switch metodo {
                case 0: claro = crudo
                case 8: claro = try? Inflar.descomprimir(
                    crudo, maximo: 4096)
                default: claro = nil
                }
                // CRC como ZipInputStream: sin mirarlo, una
                // entrada corrupta con el código legible
                // desbloqueaba aquí y allí no (r55).
                guard let claro, claro.count <= 4096,
                      ZipPnc.crc32(claro) == UInt32(crcCentral)
                else {
                    return (true, nil)
                }
                // Con reemplazo, como el toString(UTF-8)
                // del original: un byte Latin-1 en un
                // comentario rechazaba aquí el archivo
                // entero y allí desbloqueaba (r55).
                return (true, String(decoding: claro,
                                     as: UTF8.self))
            }
            pos = siguiente
        }
        return (false, nil)
    }

    private static func entradaDesbloqueoLocal(
        _ bytes: [UInt8]) -> String? {
        func u16(_ i: Int) -> Int? {
            guard i + 1 < bytes.count else { return nil }
            return Int(bytes[i]) | Int(bytes[i + 1]) << 8
        }
        func u32(_ i: Int) -> Int? {
            guard i + 3 < bytes.count else { return nil }
            return Int(bytes[i]) | Int(bytes[i + 1]) << 8
                | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
        }
        func u64(_ i: Int) -> UInt64? {
            guard i >= 0, i + 7 < bytes.count else { return nil }
            var v: UInt64 = 0
            for k in 0..<8 {
                v |= UInt64(bytes[i + k]) << UInt64(8 * k)
            }
            return v
        }
        // Cabecera que puede seguir a una entrada:
        // local, central o fin del directorio.
        func esCabeceraConocida(_ i: Int) -> Bool {
            i + 4 <= bytes.count && bytes[i] == 0x50
                && bytes[i + 1] == 0x4B
                && ((bytes[i + 2] == 0x03 && bytes[i + 3] == 0x04)
                    || (bytes[i + 2] == 0x01 && bytes[i + 3] == 0x02)
                    || (bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06)
                    || (bytes[i + 2] == 0x06 && bytes[i + 3] == 0x06)
                    || (bytes[i + 2] == 0x06 && bytes[i + 3] == 0x07))
        }
        var i: Int = 0
        // Presupuesto total del escaneo de
        // descriptores (r145-07.1): cada entrada con
        // bit 3 y un tamaño a cero escaneaba hasta el
        // fin del archivo buscando su descriptor, y
        // si no casaba se seguía por el tamaño no
        // nulo y la siguiente volvía a escanear hasta
        // el fin: con entradas mínimas de 32 bytes en
        // un archivo de 16 MiB eran ~4×10¹² vueltas y
        // la importación del tema no volvía. En un
        // zip en flujo legítimo los escaneos suman
        // como mucho el archivo (cada uno acaba en
        // el descriptor de su entrada); el doble más
        // un margen cubre también un descriptor que
        // no casa antes del desbloqueo.
        var presupuestoDescriptor =
            bytes.count * 2 + 65_536
        // Cabeceras locales PK\x03\x04, una tras otra.
        while i + 30 <= bytes.count, bytes[i] == 0x50,
              bytes[i + 1] == 0x4B, bytes[i + 2] == 0x03,
              bytes[i + 3] == 0x04 {
            guard let banderas = u16(i + 6),
                  let metodo = u16(i + 8),
                  let crcLocal = u32(i + 14),
                  let comprimido32 = u32(i + 18),
                  let sinComprimir32 = u32(i + 22),
                  let nombreLargo = u16(i + 26),
                  let extraLargo = u16(i + 28) else { return nil }
            // Tamaños ZIP64 en la cabecera local
            // (r125-07.2), gemelo de la vía central:
            // saturados a 0xFFFFFFFF, el escaneo
            // local rechazaba el archivo entero y el
            // lector en flujo del original lo lee.
            // Extra 0x0001: sin comprimir y
            // comprimido, solo los saturados.
            var comprimido = comprimido32
            var sinComprimir = sinComprimir32
            if comprimido32 == 0xFFFF_FFFF
                || sinComprimir32 == 0xFFFF_FFFF {
                func u64local(_ j: Int) -> UInt64? {
                    guard j >= 0, j + 7 < bytes.count
                    else { return nil }
                    var v: UInt64 = 0
                    for k in 0..<8 {
                        v |= UInt64(bytes[j + k])
                            << UInt64(8 * k)
                    }
                    return v
                }
                let extraInicio = i + 30 + nombreLargo
                var campo = extraInicio
                var resuelto = false
                while campo + 4 <= extraInicio + extraLargo,
                      campo + 4 <= bytes.count {
                    guard let id = u16(campo),
                          let tam = u16(campo + 2),
                          campo + 4 + tam
                              <= extraInicio + extraLargo
                    else { break }
                    if id == 0x0001 {
                        let finCampo = campo + 4 + tam
                        var cursor = campo + 4
                        if sinComprimir32 == 0xFFFF_FFFF {
                            guard cursor + 8 <= finCampo,
                                  let v = u64local(cursor),
                                  v <= UInt64(Int.max)
                            else { return nil }
                            sinComprimir = Int(v)
                            cursor += 8
                        }
                        if comprimido32 == 0xFFFF_FFFF {
                            guard cursor + 8 <= finCampo,
                                  let v = u64local(cursor),
                                  v <= UInt64(Int.max)
                            else { return nil }
                            comprimido = Int(v)
                        }
                        resuelto = true
                        break
                    }
                    campo += 4 + tam
                }
                guard resuelto else { return nil }
            }
            let nombreInicio: Int = i + 30
            let datosInicio: Int = nombreInicio + nombreLargo + extraLargo
            guard datosInicio <= bytes.count,
                  nombreInicio + nombreLargo <= bytes.count
            else { return nil }
            let esDesbloqueo = esNombreDesbloqueo(
                bytes, nombreInicio, nombreLargo)
            // Bit 3 con tamaños a cero (r127-07.8,
            // r127-07.9), el zip en flujo típico: CRC
            // y tamaños van solo en el descriptor tras
            // los datos. Con los ceros de la cabecera
            // el escaneo paraba en la primera entrada
            // y el propio desbloqueo salía vacío, y el
            // lector en flujo del original lo lee. Se
            // busca el descriptor que cuadra: tras él
            // viene una cabecera conocida o el fin del
            // archivo, y su tamaño comprimido es
            // exactamente la distancia a los datos.
            var comprimidoReal = comprimido
            var sinComprimirReal = sinComprimir
            var crcReal = crcLocal
            var crcConocido = banderas & 8 == 0
            var finEntrada: Int?
            if banderas & 8 != 0,
               comprimido == 0 || sinComprimir == 0 {
                var candidato = datosInicio
                while candidato <= bytes.count,
                      finEntrada == nil {
                    guard presupuestoDescriptor > 0
                    else { return nil }
                    presupuestoDescriptor -= 1
                    if candidato == bytes.count
                        || esCabeceraConocida(candidato) {
                        for salto in [12, 16, 20, 24] {
                            let finDatos = candidato - salto
                            guard finDatos >= datosInicio
                            else { continue }
                            var base = finDatos
                            if base + 4 <= bytes.count,
                               bytes[base] == 0x50,
                               bytes[base + 1] == 0x4B,
                               bytes[base + 2] == 0x07,
                               bytes[base + 3] == 0x08 {
                                base += 4
                            }
                            let resto = candidato - base
                            guard resto == 12 || resto == 20,
                                  let crc = u32(base)
                            else { continue }
                            let compLeido: UInt64?
                            let sinLeido: UInt64?
                            if resto == 12 {
                                compLeido = u32(base + 4)
                                    .map(UInt64.init)
                                sinLeido = u32(base + 8)
                                    .map(UInt64.init)
                            } else {
                                compLeido = u64(base + 4)
                                sinLeido = u64(base + 12)
                            }
                            guard let compLeido, let sinLeido,
                                  compLeido
                                      == UInt64(finDatos
                                                  - datosInicio),
                                  sinLeido <= UInt64(Int.max)
                            else { continue }
                            comprimidoReal = Int(compLeido)
                            sinComprimirReal = Int(sinLeido)
                            crcReal = crc
                            crcConocido = true
                            finEntrada = candidato
                            break
                        }
                    }
                    candidato += 1
                }
                // Sin descriptor que cuadre y sin
                // tamaño en la cabecera no hay forma de
                // saber dónde acaban los datos.
                guard finEntrada != nil || comprimido != 0
                else { return nil }
            }
            // Sin sumar (r141-07.2): el zip64 local
            // admite comprimidoReal hasta Int.max y
            // datosInicio + eso desbordaba y cerraba
            // la app al importar un tema artesanal,
            // antes de poder rechazarlo por tamaño.
            guard comprimidoReal
                    <= bytes.count - datosInicio
            else { return nil }
            if esDesbloqueo {
                // Cifrada o con más de 4 KB declarados no
                // vale, como en la vía central: sin esto
                // una guardada de MiB se copiaba entera
                // para tirarla por el tope.
                // Bit 3 con un solo tamaño a cero
                // y sin descriptor que cuadre
                // (r128-07.9), gemelo de
                // r127-07.9: la guarda de arriba
                // dejaba pasar por el tamaño no
                // nulo y tamaño/CRC se saltaban
                // (finEntrada == nil,
                // crcConocido == false), así que
                // un desbloqueo corrupto con el
                // código legible desbloqueaba
                // aquí y en el lector en flujo
                // del original no. Sin descriptor
                // verificado no vale.
                guard banderas & 1 == 0, sinComprimirReal <= 4096,
                      metodo != 0 || comprimidoReal <= 4096,
                      finEntrada != nil
                          || !(banderas & 8 != 0
                               && (comprimido == 0
                                   || sinComprimir == 0))
                else { return nil }
                let crudo = Data(bytes[datosInicio..<(datosInicio + comprimidoReal)])
                let claro: Data?
                switch metodo {
                case 0: claro = crudo
                // Tope al inflar, no después: la entrada vale
                // 4 KB y sin tope inflaba hasta 96 MiB.
                case 8: claro = try? Inflar.descomprimir(
                    crudo, maximo: 4096)
                default: claro = nil
                }
                // CRC de la cabecera local o del
                // descriptor (r127-07.9), como la vía
                // central; sin descriptor ni cabecera
                // con CRC no se puede contrastar y
                // manda el resto de guardas.
                guard let claro, claro.count <= 4096,
                      claro.count == sinComprimirReal
                          || finEntrada == nil,
                      !crcConocido
                          || ZipPnc.crc32(claro)
                              == UInt32(crcReal)
                else { return nil }
                return String(decoding: claro, as: UTF8.self)
            }
            var siguiente = finEntrada
                ?? datosInicio + comprimidoReal
            // Descriptor de datos tras la entrada
            // (r126-07.10): con el bit 3 y tamaños en
            // la cabecera local, el descriptor
            // (firma opcional PK\x07\x08 + CRC y
            // tamaños de 4 u 8 bytes) quedaba entre
            // esta entrada y la siguiente y el escaneo
            // paraba ahí sin ver el desbloqueo; el
            // lector en flujo del original lo salta.
            // Se prueba cada tamaño de descriptor y
            // gana el que deja una cabecera conocida
            // o el fin del archivo.
            if banderas & 8 != 0, finEntrada == nil {
                for salto in [12, 16, 20, 24, 28] {
                    let candidato = siguiente + salto
                    // También registro/localizador
                    // zip64 tras el descriptor
                    // (r128-07.8), como ya conoce
                    // esCabeceraConocida para el
                    // caso en flujo de r127-07.8.
                    if candidato == bytes.count
                        || esCabeceraConocida(candidato) {
                        siguiente = candidato
                        break
                    }
                }
            }
            i = siguiente
        }
        return nil
    }
}

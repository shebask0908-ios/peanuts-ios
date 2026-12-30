import CoreGraphics // r134 (06-5): CGFloat abajo, no via SwiftUI/UIKit
import SwiftUI
import UIKit

/// El tema en las pantallas `Form`/`List`.
///
/// Hasta ahora el tema solo pintaba las pantallas hechas a mano
/// (configuración inicial, biblioteca, página de juego, editor): un
/// `Form` de SwiftUI no hereda el fondo ni las filas, así que media
/// app salía con los colores del sistema — clara con un tema oscuro.
/// Este modificador lo arregla en un solo sitio:
///
/// - fondo de la pantalla = `tema.fondo` (sin el fondo del sistema),
/// - filas = `tema.tarjeta`, como las tarjetas del original,
/// - texto principal = `tema.texto`, acento = `tema.acento`,
/// - esquema claro/oscuro según el fondo del tema, para que lo que
///   SwiftUI pinta por su cuenta (texto secundario, separadores,
///   interruptores apagados, selectores, barra de navegación) case
///   con el tema y no con el modo del sistema.
///
/// Se aplica en la raíz de la app y en cada `Form`/`List` (las hojas
/// no heredan el fondo de quien las presenta).
struct TemaFormulario: ViewModifier {
    @EnvironmentObject var tienda: Tienda

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }

    func body(content: Content) -> some View {
        // Tema una vez (r158-07.5): siete
        // accesos por pantalla Form/List
        // y render pagaban efectivo().
        let tema = self.tema
        // Cadena partida en dos (patrón tanda 31): ocho modificadores
        // genéricos seguidos sobre Content cargan el type-checker
        // sin necesidad; el resultado es el mismo.
        let base = content
            .scrollContentBackground(.hidden)
            .background(tema.fondo)
            .listRowBackground(tema.tarjeta)
            .foregroundStyle(tema.texto)
            .tint(tema.acento)
        // Clásico sigue el modo del sistema (colores
        // dinámicos): forzar el esquema que esOscuro
        // resolviera al nacer lo dejaba clavado en claro
        // u oscuro al cambiar el sistema con la app
        // abierta, contra el original (r57).
        let esquema: ColorScheme? = tema.nombre == "Clásico"
            ? nil : (tema.esOscuro ? .dark : .light)
        return base
            .preferredColorScheme(esquema)
            .toolbarBackground(tema.fondo, for: .navigationBar, .tabBar)
            .toolbarColorScheme(esquema,
                                for: .navigationBar, .tabBar)
    }
}

extension View {
    /// El tema del jugador en esta pantalla Form/List y su barra.
    func temaFormulario() -> some View {
        modifier(TemaFormulario())
    }
}

extension TemaPeanuts {
    /// ¿El fondo del tema es oscuro? Decide el esquema claro/oscuro
    /// que SwiftUI usa para lo que pinta por su cuenta.
    var esOscuro: Bool {
        var rojo: CGFloat = 0, verde: CGFloat = 0, azul: CGFloat = 0
        var alfa: CGFloat = 0
        UIColor(fondo).getRed(&rojo, green: &verde, blue: &azul, alpha: &alfa)
        // Luminancia percibida (Rec. 601), suficiente para claro/oscuro.
        return 0.299 * rojo + 0.587 * verde + 0.114 * azul < 0.5
    }
}

import Foundation

/// Claves y valores por defecto de los ajustes que comparten varias pantallas.
/// (Un solo sitio: si Ajustes y Descargar usaran valores distintos, la descarga ignoraría
/// lo que muestra Ajustes.)
enum Preferencias {
    static let claveMantenerActivo = "mantenerActivo"
    /// Activado de fábrica: lo esperado es que la descarga siga con la pantalla bloqueada o
    /// fuera de la app. Sin esto, iOS congela la app a los ~30 s.
    static let mantenerActivoPorDefecto = true

    static let claveGuardarEnFotos = "guardarEnFotos"
    static let guardarEnFotosPorDefecto = true

    /// Cuántas descargas a la vez (0 = sin límite). Con 1, las demás esperan en cola.
    static let claveDescargasSimultaneas = "descargasSimultaneas"
    static let descargasSimultaneasPorDefecto = 1
    /// Opciones que ofrece Ajustes.
    static let opcionesDescargasSimultaneas = [1, 2, 3, 4, 0]

    static func descargasSimultaneasGuardadas() -> Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: claveDescargasSimultaneas) != nil else { return descargasSimultaneasPorDefecto }
        return max(0, defaults.integer(forKey: claveDescargasSimultaneas))
    }

    /// "1", "2"… o "Sin límite".
    static func textoDescargasSimultaneas(_ valor: Int) -> String {
        valor == 0 ? "Sin límite" : "\(valor)"
    }
}

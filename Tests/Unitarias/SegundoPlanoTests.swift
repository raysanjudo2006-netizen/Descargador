import XCTest
@testable import Descargador

/// Mantener la descarga viva en segundo plano.
@MainActor
final class SegundoPlanoTests: XCTestCase {
    private func registro() -> Registro {
        Registro(archivo: FileManager.default.temporaryDirectory.appendingPathComponent("sp-\(UUID().uuidString).jsonl"))
    }

    /// La causa del fallo "se pausa sola con la pantalla bloqueada": venía desactivado.
    func test_mantenerActivoVieneActivadoDeFabrica() {
        XCTAssertTrue(Preferencias.mantenerActivoPorDefecto)
    }

    func test_mantenerActivoArrancaYDetieneElAudio() {
        let registro = registro()
        let segundoPlano = SegundoPlano(registro: registro)
        segundoPlano.comenzar(titulo: "prueba", mantenerActivo: true)
        XCTAssertTrue(segundoPlano.audioActivo, "El audio silencioso debe estar sonando")
        XCTAssertTrue(registro.entradas.contains { $0.mensaje.contains("audio silencioso en marcha") },
                      registro.entradas.map(\.mensaje).joined(separator: "\n"))
        segundoPlano.terminar()
        XCTAssertFalse(segundoPlano.audioActivo)
    }

    func test_sinMantenerActivoNoHayAudio() {
        let segundoPlano = SegundoPlano(registro: registro())
        segundoPlano.comenzar(titulo: "prueba", mantenerActivo: false)
        XCTAssertFalse(segundoPlano.audioActivo)
        segundoPlano.terminar()
    }
}

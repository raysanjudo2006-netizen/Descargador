import XCTest
@testable import Descargador

/// Motor falso: hace lo que diga cada test, sin Python ni red.
private final class MotorFalso: MotorDescargas {
    typealias Accion = (_ partes: [ParteDescarga], _ alProgreso: (ProgresoParte) -> Void,
                        _ cancelado: () -> Bool) async throws -> ResultadoDescargaPython
    let accion: Accion

    init(_ accion: @escaping Accion) {
        self.accion = accion
    }

    func descargar(url: URL, partes: [ParteDescarga], carpeta: URL, permitirArchivos: Bool,
                   alProgreso: @escaping (ProgresoParte) -> Void,
                   cancelado: @escaping () -> Bool) async throws -> ResultadoDescargaPython {
        try await accion(partes, alProgreso, cancelado)
    }
}

/// Señal que un test abre para dejar terminar las descargas falsas que esperan.
@MainActor
private final class Compuerta {
    private(set) var abierta = false
    func abrir() { abierta = true }
}

/// Descargas: progreso, cancelación, errores, archivo final y cola de descargas a la vez.
@MainActor
final class GestorDescargasTests: XCTestCase {
    private func gestor(_ motor: MotorFalso, limite: @escaping () -> Int = { 1 }) -> GestorDescargas {
        let archivo = FileManager.default.temporaryDirectory.appendingPathComponent("gestor-\(UUID().uuidString).jsonl")
        let temporal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        return GestorDescargas(motor: motor, registro: Registro(archivo: archivo), carpetaTemporal: temporal,
                               pedirPermisos: false, limiteSimultaneas: limite)
    }

    private func opcion(_ calidad: String = "mejor", video: String? = "v", audio: String? = nil,
                        unir: Bool = false, extraerAudio: Bool = false) -> OpcionCalidad {
        OpcionCalidad(calidad: calidad, disponible: true, resolucion: 720, video: video, audio: audio,
                      unir: unir, bytes: 1_000, aproximado: false, protocolo: "https", extraerAudio: extraerAudio)
    }

    private func info(_ titulo: String = "Video de prueba") -> InfoVideo {
        InfoVideo(id: titulo, titulo: titulo, autor: nil, duracion: 1, miniatura: nil,
                  extractor: nil, urlPagina: nil, opciones: [], avisos: [])
    }

    private func enlace(_ n: Int = 1) -> URL {
        URL(string: "https://x.com/u/status/\(n)")!
    }

    /// Añade una descarga sin Fotos ni audio de fondo.
    private func pedir(_ gestor: GestorDescargas, _ n: Int, calidad: String = "mejor") {
        gestor.iniciar(info: info("\(n)"), opcion: opcion(calidad), url: enlace(n),
                       guardarEnFotos: false, mantenerActivo: false)
    }

    /// Motor que espera hasta que se abra la compuerta (o se cancele) y luego falla con
    /// "sin_conexion" (para probar la cola no hace falta generar archivos).
    private func motorQueEspera(_ compuerta: Compuerta) -> MotorFalso {
        MotorFalso { _, _, cancelado in
            while !cancelado() {
                if await compuerta.abierta { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            if cancelado() { throw CancellationError() }
            throw ErrorMotor(codigo: "sin_conexion", mensaje: "prueba", detalle: nil)
        }
    }

    /// Video MP4 con audio, generado en el simulador.
    private func videoConAudio() async throws -> URL {
        let carpeta = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: true)
        let video = carpeta.appendingPathComponent("v.mp4")
        let audio = carpeta.appendingPathComponent("a.m4a")
        let unido = carpeta.appendingPathComponent("unido.mp4")
        try await GeneradorMedios.video(segundos: 1, en: video)
        try GeneradorMedios.audio(segundos: 1, en: audio)
        try await Medios.unir(video: video, audio: audio, destino: unido)
        return unido
    }

    // MARK: - Una descarga

    func test_partesYCarpetaDeUnaOpcion() {
        XCTAssertEqual(GestorDescargas.partes(de: opcion(video: "137", audio: "140", unir: true)),
                       [ParteDescarga(parte: "video", formato: "137"), ParteDescarga(parte: "audio", formato: "140")])
        XCTAssertEqual(GestorDescargas.nombreCarpeta(url: enlace(), calidad: "720"),
                       GestorDescargas.nombreCarpeta(url: enlace(), calidad: "720"))
        XCTAssertNotEqual(GestorDescargas.nombreCarpeta(url: enlace(), calidad: "720"),
                          GestorDescargas.nombreCarpeta(url: enlace(), calidad: "480"))
    }

    /// Un enlace nuevo de UC Drive (otra firma y caducidad) para el mismo archivo usa la misma
    /// carpeta: yt-dlp continúa el `.part` en vez de bajar 2 GB otra vez.
    func test_enlaceFirmadoNuevoContinuaEnLaMismaCarpeta() {
        let base = "https://pds-sg363-sg-1689313224.oss-ap-southeast-1.aliyuncs.com/uWmGdZsN/783087281/6b21146e/6b21146e6025"
        let viejo = URL(string: base + "?Expires=1797374199&Signature=ivbZz1%2BPMT")!
        let nuevo = URL(string: base + "?Expires=1797390000&Signature=OtraFirma%3D")!
        XCTAssertEqual(GestorDescargas.nombreCarpeta(url: viejo, calidad: "mejor"),
                       GestorDescargas.nombreCarpeta(url: nuevo, calidad: "mejor"))
        // Dos videos de YouTube distintos siguen teniendo carpetas distintas.
        XCTAssertNotEqual(GestorDescargas.nombreCarpeta(url: URL(string: "https://youtube.com/watch?v=aaaaaaaaaaa")!, calidad: "720"),
                          GestorDescargas.nombreCarpeta(url: URL(string: "https://youtube.com/watch?v=bbbbbbbbbbb")!, calidad: "720"))
    }

    func test_cancelarTerminaEnCanceladaYSePuedeCerrar() async throws {
        let gestor = gestor(motorQueEspera(Compuerta()))
        pedir(gestor, 1)
        let descarga = try XCTUnwrap(gestor.descargas.first)
        XCTAssertTrue(descarga.enMarcha)
        gestor.cancelar(descarga)
        await gestor.esperarTodas()
        XCTAssertEqual(descarga.fase, .cancelada)
        gestor.cerrar(descarga)
        XCTAssertTrue(gestor.descargas.isEmpty)
    }

    func test_falloMuestraMensajeEnEspanol() async throws {
        let error = ErrorMotor(codigo: "sin_conexion", mensaje: "urlopen error", detalle: nil)
        let gestor = gestor(MotorFalso { _, _, _ in throw error })
        pedir(gestor, 1)
        await gestor.esperarTodas()
        XCTAssertEqual(try XCTUnwrap(gestor.descargas.first).fase, .fallida(error.mensajeUsuario))
    }

    func test_descargaDeVideoCompleta() async throws {
        let descargado = try await videoConAudio()
        let gestor = gestor(MotorFalso { _, alProgreso, _ in
            alProgreso(ProgresoParte(parte: "video", terminado: true, descargado: 1_000, total: 1_000,
                                     estimado: false, velocidad: nil, eta: nil))
            return ResultadoDescargaPython(archivos: ["video": descargado.path], titulo: "Video de prueba", id: "1")
        })
        gestor.iniciar(info: info(), opcion: opcion(), url: enlace(), guardarEnFotos: false, mantenerActivo: false)
        await gestor.esperarTodas()
        guard case .terminada(let final) = try XCTUnwrap(gestor.descargas.first).fase else {
            return XCTFail("Fase inesperada: \(String(describing: gestor.descargas.first?.fase))")
        }
        defer { try? FileManager.default.removeItem(at: final.archivo) }
        XCTAssertFalse(final.esAudio)
        XCTAssertFalse(final.enFotos)
        XCTAssertEqual(final.archivo.pathExtension, "mp4")
        XCTAssertTrue(final.archivo.lastPathComponent.hasPrefix("Video de prueba"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.archivo.path))
    }

    func test_soloAudioExtraidoDelVideo() async throws {
        let descargado = try await videoConAudio()
        let gestor = gestor(MotorFalso { _, _, _ in
            ResultadoDescargaPython(archivos: ["video": descargado.path], titulo: nil, id: nil)
        })
        gestor.iniciar(info: info(), opcion: opcion("audio", extraerAudio: true), url: enlace(),
                       guardarEnFotos: true, mantenerActivo: false)
        await gestor.esperarTodas()
        guard case .terminada(let final) = try XCTUnwrap(gestor.descargas.first).fase else {
            return XCTFail("Fase inesperada: \(String(describing: gestor.descargas.first?.fase))")
        }
        defer { try? FileManager.default.removeItem(at: final.archivo) }
        XCTAssertTrue(final.esAudio)
        XCTAssertFalse(final.enFotos, "El audio nunca va a Fotos")
        XCTAssertEqual(final.archivo.pathExtension, "m4a")
    }

    // MARK: - Varias a la vez y cola

    func test_conLimiteUnoLaSegundaEsperaYArrancaSola() async throws {
        let compuerta = Compuerta()
        let gestor = gestor(motorQueEspera(compuerta))
        pedir(gestor, 1)
        pedir(gestor, 2)
        XCTAssertEqual(gestor.descargas.map(\.titulo), ["1", "2"])
        XCTAssertTrue(gestor.descargas[0].enMarcha)
        XCTAssertEqual(gestor.descargas[1].fase, .enCola, "Con límite 1 la segunda espera")
        XCTAssertTrue(gestor.proximaEsperara)

        compuerta.abrir()
        await gestor.esperarTodas()
        XCTAssertTrue(gestor.descargas.allSatisfy(\.finalizada), "Al terminar la primera, la segunda arrancó sola")
        XCTAssertFalse(gestor.ocupado)
    }

    func test_conLimiteDosVanDosALaVez() async {
        let gestor = gestor(motorQueEspera(Compuerta()), limite: { 2 })
        (1...3).forEach { pedir(gestor, $0) }
        XCTAssertEqual(gestor.enMarcha, 2)
        XCTAssertEqual(gestor.enCola, 1)
        gestor.descargas.forEach { gestor.cancelar($0) }
        await gestor.esperarTodas()
    }

    func test_sinLimiteArrancanTodas() async {
        let gestor = gestor(motorQueEspera(Compuerta()), limite: { 0 })
        (1...5).forEach { pedir(gestor, $0) }
        XCTAssertEqual(gestor.enMarcha, 5)
        XCTAssertEqual(gestor.enCola, 0)
        XCTAssertFalse(gestor.proximaEsperara)
        gestor.descargas.forEach { gestor.cancelar($0) }
        await gestor.esperarTodas()
    }

    func test_subirElLimiteArrancaLasDeLaCola() async {
        var limite = 1
        let gestor = gestor(motorQueEspera(Compuerta()), limite: { limite })
        (1...3).forEach { pedir(gestor, $0) }
        XCTAssertEqual(gestor.enMarcha, 1)
        limite = 3
        gestor.programar()  // lo que hace Ajustes al cambiar el número
        XCTAssertEqual(gestor.enMarcha, 3)
        XCTAssertEqual(gestor.enCola, 0)
        gestor.descargas.forEach { gestor.cancelar($0) }
        await gestor.esperarTodas()
    }

    func test_cancelarUnaEnColaNoAfectaALaQueDescarga() async {
        let gestor = gestor(motorQueEspera(Compuerta()))
        pedir(gestor, 1)
        pedir(gestor, 2)
        gestor.cancelar(gestor.descargas[1])
        XCTAssertEqual(gestor.descargas[1].fase, .cancelada)
        XCTAssertTrue(gestor.descargas[0].enMarcha)
        gestor.cancelar(gestor.descargas[0])
        await gestor.esperarTodas()
        XCTAssertEqual(gestor.descargas.map(\.fase), [.cancelada, .cancelada])
    }

    func test_mismoEnlaceYCalidadNoSeDuplica() async {
        let gestor = gestor(motorQueEspera(Compuerta()))
        pedir(gestor, 1, calidad: "720")
        pedir(gestor, 1, calidad: "720")
        pedir(gestor, 1, calidad: "480")
        XCTAssertEqual(gestor.descargas.map(\.opcion.calidad), ["720", "480"], "Otra calidad del mismo video sí se puede")
        gestor.descargas.forEach { gestor.cancelar($0) }
        await gestor.esperarTodas()
    }

    func test_reintentarYQuitarTerminadas() async throws {
        let gestor = gestor(MotorFalso { _, _, _ in throw ErrorMotor(codigo: "sin_conexion", mensaje: "x", detalle: nil) })
        pedir(gestor, 1)
        await gestor.esperarTodas()
        let fallida = try XCTUnwrap(gestor.descargas.first)
        gestor.reintentar(fallida)
        XCTAssertEqual(gestor.descargas.count, 1, "Reintentar sustituye a la fallida")
        XCTAssertNotEqual(gestor.descargas.first?.id, fallida.id)
        await gestor.esperarTodas()
        gestor.cerrarFinalizadas()
        XCTAssertTrue(gestor.descargas.isEmpty)
    }
}

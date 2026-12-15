import Combine
import CryptoKit
import Foundation
import UIKit

/// Una descarga: lo que se pidió y en qué punto va.
@MainActor
final class Descarga: ObservableObject, Identifiable {
    let id = UUID()
    let info: InfoVideo
    let opcion: OpcionCalidad
    let url: URL
    let guardarEnFotos: Bool
    let mantenerActivo: Bool

    @Published fileprivate(set) var fase: FaseDescarga = .enCola

    fileprivate let cancelacion = BanderaCancelacion()
    fileprivate var acumulador: AcumuladorProgreso
    fileprivate var tarea: Task<Void, Never>?

    var titulo: String { info.titulo }
    var calidad: Calidad? { opcion.tipo }

    /// Se está descargando o procesando ahora mismo (ocupa un turno).
    var enMarcha: Bool {
        switch fase {
        case .preparando, .descargando, .procesando: return true
        default: return false
        }
    }

    /// Terminó (bien, mal o cancelada): se puede cerrar o reintentar.
    var finalizada: Bool {
        switch fase {
        case .terminada, .fallida, .cancelada: return true
        default: return false
        }
    }

    fileprivate init(info: InfoVideo, opcion: OpcionCalidad, url: URL, guardarEnFotos: Bool, mantenerActivo: Bool) {
        self.info = info
        self.opcion = opcion
        self.url = url
        self.guardarEnFotos = guardarEnFotos
        self.mantenerActivo = mantenerActivo
        self.acumulador = AcumuladorProgreso(partes: GestorDescargas.partes(de: opcion).map(\.parte),
                                             estimacionTotal: opcion.bytes)
    }
}

/// Lleva las descargas: varias a la vez (según Ajustes) y el resto en cola, que arranca sola
/// en cuanto queda un turno libre. Cada una: yt-dlp → unir/preparar con AVFoundation →
/// guardar en Archivos y, si está activado, en Fotos.
@MainActor
final class GestorDescargas: ObservableObject {
    // `descargas`: todas las de esta sesión, en el orden en que se pidieron (abajo).

    private let motor: MotorDescargas
    private let registro: Registro
    private let historial: HistorialStore?
    private let segundoPlano: SegundoPlano
    private let carpetaTemporal: URL
    private let permitirArchivos: Bool
    private let pedirPermisos: Bool
    /// Cuántas a la vez (0 = sin límite). Se lee en cada momento: si cambias Ajustes, se aplica ya.
    private let limiteSimultaneas: () -> Int
    /// Reenvía los cambios de cada descarga (fase, progreso) a quien observa el gestor.
    private var suscripciones: [UUID: AnyCancellable] = [:]

    @Published private(set) var descargas: [Descarga] = [] {
        didSet {
            let vivas = Set(descargas.map(\.id))
            for id in suscripciones.keys where !vivas.contains(id) {
                suscripciones[id] = nil
            }
            for descarga in descargas where suscripciones[descarga.id] == nil {
                suscripciones[descarga.id] = descarga.objectWillChange.sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
            }
        }
    }

    init(motor: MotorDescargas = MotorPython.compartido,
         registro: Registro = .compartido,
         historial: HistorialStore? = nil,
         carpetaTemporal: URL = Guardado.carpetaTemporal,
         permitirArchivos: Bool = false,
         pedirPermisos: Bool = true,
         limiteSimultaneas: @escaping () -> Int = Preferencias.descargasSimultaneasGuardadas) {
        self.motor = motor
        self.registro = registro
        self.historial = historial
        self.segundoPlano = SegundoPlano(registro: registro)
        self.carpetaTemporal = carpetaTemporal
        self.permitirArchivos = permitirArchivos
        self.pedirPermisos = pedirPermisos
        self.limiteSimultaneas = limiteSimultaneas
    }

    /// Hay alguna descarga en marcha.
    var ocupado: Bool { descargas.contains { $0.enMarcha } }

    var enMarcha: Int { descargas.filter(\.enMarcha).count }
    var enCola: Int { descargas.filter { $0.fase == .enCola }.count }

    /// Si se pide otra ahora, ¿tendrá que esperar turno?
    var proximaEsperara: Bool {
        let limite = limiteSimultaneas()
        return limite > 0 && enMarcha + enCola >= limite
    }

    // MARK: - Acciones

    /// Añade una descarga. Arranca ya si hay turno libre; si no, queda en cola.
    func iniciar(info: InfoVideo, opcion: OpcionCalidad, url: URL, guardarEnFotos: Bool, mantenerActivo: Bool) {
        guard opcion.disponible else { return }
        // El mismo enlace en la misma calidad ya está pedido: no se duplica.
        if descargas.contains(where: { $0.url == url && $0.opcion.calidad == opcion.calidad && !$0.finalizada }) {
            registro.aviso("Ya está en la lista: \(info.titulo) (\(opcion.tipo?.titulo ?? opcion.calidad))", categoria: "descarga")
            return
        }
        let descarga = Descarga(info: info, opcion: opcion, url: url,
                                guardarEnFotos: guardarEnFotos, mantenerActivo: mantenerActivo)
        guard !Self.partes(de: opcion).isEmpty else {
            descarga.fase = .fallida("Esta calidad no tiene formatos para descargar.")
            descargas.append(descarga)
            return
        }
        descargas.append(descarga)
        if pedirPermisos {
            Task { await Notificaciones.pedirPermiso() }
        }
        registro.info("En la lista: \(info.titulo) · \(opcion.tipo?.titulo ?? opcion.calidad)", categoria: "descarga")
        programar()
    }

    /// Arranca las que estén en cola mientras haya turnos libres. Se llama sola al añadir o
    /// terminar una descarga, y también al cambiar el límite en Ajustes.
    func programar() {
        let limite = limiteSimultaneas()
        while limite == 0 || enMarcha < limite {
            guard let siguiente = descargas.first(where: { $0.fase == .enCola }) else { return }
            arrancar(siguiente)
        }
    }

    func cancelar(_ descarga: Descarga) {
        if descarga.fase == .enCola {
            descarga.fase = .cancelada
            registro.info("Quitada de la cola: \(descarga.titulo)", categoria: "descarga")
            return
        }
        guard descarga.enMarcha else { return }
        descarga.cancelacion.activar()
        // Cancelar el desafío de YouTube afecta a todos: solo si no hay otras en marcha.
        if enMarcha == 1 {
            MotorJavaScript.cancelarEvaluaciones()
        }
        descarga.tarea?.cancel()
        registro.info("Cancelando: \(descarga.titulo)", categoria: "descarga")
    }

    /// Vuelve a pedir una descarga fallida o cancelada (sustituye a la anterior en la lista).
    func reintentar(_ descarga: Descarga) {
        guard descarga.finalizada else { return }
        descargas.removeAll { $0.id == descarga.id }
        iniciar(info: descarga.info, opcion: descarga.opcion, url: descarga.url,
                guardarEnFotos: descarga.guardarEnFotos, mantenerActivo: descarga.mantenerActivo)
    }

    /// Quita de la lista una descarga terminada.
    func cerrar(_ descarga: Descarga) {
        guard descarga.finalizada else { return }
        descargas.removeAll { $0.id == descarga.id }
    }

    /// Quita de la lista todas las terminadas.
    func cerrarFinalizadas() {
        descargas.removeAll { $0.finalizada }
    }

    /// Espera a que no quede nada en marcha ni en cola (para los tests).
    func esperarTodas() async {
        while let pendiente = descargas.first(where: { $0.enMarcha || $0.fase == .enCola }) {
            if let tarea = pendiente.tarea {
                await tarea.value
            } else {
                await Task.yield()
            }
        }
    }

    // MARK: - Proceso

    private func arrancar(_ descarga: Descarga) {
        descarga.fase = .preparando
        let partes = Self.partes(de: descarga.opcion)
        registro.info("Descarga: \(descarga.titulo) · \(descarga.opcion.tipo?.titulo ?? descarga.opcion.calidad) · formatos \(partes.map(\.formato).joined(separator: "+"))",
                      categoria: "descarga")
        segundoPlano.comenzar(titulo: descarga.titulo, mantenerActivo: descarga.mantenerActivo)
        let carpeta = carpetaTemporal.appendingPathComponent(
            Self.nombreCarpeta(url: descarga.url, calidad: descarga.opcion.calidad), isDirectory: true)
        descarga.tarea = Task { [weak self] in
            await self?.ejecutar(descarga, partes: partes, carpeta: carpeta)
            self?.segundoPlano.terminar()
            self?.programar()  // turno libre: arranca la siguiente de la cola
        }
    }

    private func ejecutar(_ descarga: Descarga, partes: [ParteDescarga], carpeta: URL) async {
        let cancelacion = descarga.cancelacion
        do {
            let resultado = try await motor.descargar(
                url: descarga.url, partes: partes, carpeta: carpeta, permitirArchivos: permitirArchivos,
                alProgreso: { progreso in
                    Task { @MainActor in GestorDescargas.recibir(progreso, en: descarga) }
                },
                cancelado: { cancelacion.activa })
            try comprobarCancelacion(descarga)
            let final = try await procesar(resultado, descarga: descarga)
            try? FileManager.default.removeItem(at: carpeta)
            descarga.fase = .terminada(final)
            registro.info("Terminada: \(final.archivo.lastPathComponent)\(final.enFotos ? " (también en Fotos)" : "")",
                          categoria: "descarga")
            await historial?.agregar(final, plataforma: Plataforma.detectar(descarga.url),
                                     calidad: descarga.opcion.tipo, enlace: descarga.url)
            if UIApplication.shared.applicationState != .active {
                Notificaciones.enviar(titulo: "Descarga terminada", cuerpo: final.titulo)
            }
        } catch {
            if cancelacion.activa || error is CancellationError || (error as? ErrorMotor)?.codigo == "cancelado" {
                try? FileManager.default.removeItem(at: carpeta)
                descarga.fase = .cancelada
                registro.info("Descarga cancelada: \(descarga.titulo)", categoria: "descarga")
                return
            }
            let mensaje = (error as? ErrorMotor)?.mensajeUsuario ?? error.localizedDescription
            descarga.fase = .fallida(mensaje)
            registro.error("Descarga fallida (\(descarga.titulo)): \(error)", categoria: "descarga")
            if UIApplication.shared.applicationState != .active {
                Notificaciones.enviar(titulo: "La descarga falló", cuerpo: "\(descarga.titulo): \(mensaje)")
            }
        }
    }

    /// Convierte lo descargado en el archivo final y lo guarda.
    private func procesar(_ resultado: ResultadoDescargaPython, descarga: Descarga) async throws -> ResultadoFinal {
        let opcion = descarga.opcion
        let titulo = descarga.titulo
        let duracion = descarga.info.duracion
        let video = resultado.archivos["video"].map { URL(fileURLWithPath: $0) }
        let audio = resultado.archivos["audio"].map { URL(fileURLWithPath: $0) }
        let temporal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        if opcion.tipo == .audio {
            let salida = temporal.appendingPathExtension("m4a")
            if opcion.extraerAudio, let video {
                try await paso("Extrayendo el audio", descarga) {
                    try await Medios.extraerAudio(de: video, destino: salida, progreso: $0)
                }
            } else if let audio {
                try await paso("Preparando el audio", descarga) { _ in
                    try await Medios.normalizarAudio(audio, destino: salida)
                }
            } else {
                throw ErrorMedios.sinPistaDeAudio
            }
            let final = try Guardado.moverADescargas(salida, titulo: titulo)
            return ResultadoFinal(archivo: final, titulo: titulo, esAudio: true, enFotos: false, avisoFotos: nil)
        }

        let salida = temporal.appendingPathExtension("mp4")
        guard let video else { throw ErrorMedios.sinPistaDeVideo }
        if opcion.unir, let audio {
            try await paso("Uniendo audio y video", descarga) {
                try await Medios.unir(video: video, audio: audio, destino: salida, duracionEsperada: duracion, progreso: $0)
            }
        } else {
            try await paso("Preparando el video", descarga) {
                try await Medios.prepararVideo(video, destino: salida, duracionEsperada: duracion, progreso: $0)
            }
        }
        let final = try Guardado.moverADescargas(salida, titulo: titulo)

        var enFotos = false
        var aviso: String?
        if descarga.guardarEnFotos {
            descarga.fase = .procesando("Guardando en Fotos", 1)
            do {
                try await Guardado.guardarEnFotos(final)
                enFotos = true
            } catch {
                aviso = error.localizedDescription
                registro.aviso("No se guardó en Fotos: \(error.localizedDescription)", categoria: "descarga")
            }
        }
        return ResultadoFinal(archivo: final, titulo: titulo, esAudio: false, enFotos: enFotos, avisoFotos: aviso)
    }

    /// Ejecuta un paso de AVFoundation mostrando su nombre y progreso en esa descarga.
    private func paso(_ nombre: String, _ descarga: Descarga,
                      _ trabajo: (@escaping (Double) -> Void) async throws -> Void) async throws {
        try comprobarCancelacion(descarga)
        descarga.fase = .procesando(nombre, 0)
        registro.info("\(nombre): \(descarga.titulo)", categoria: "descarga")
        try await trabajo { valor in
            Task { @MainActor in
                guard case .procesando(let actual, _) = descarga.fase, actual == nombre else { return }
                descarga.fase = .procesando(nombre, valor)
            }
        }
        try comprobarCancelacion(descarga)
    }

    private static func recibir(_ progreso: ProgresoParte, en descarga: Descarga) {
        switch descarga.fase {
        case .preparando, .descargando:
            descarga.acumulador.actualizar(progreso)
            descarga.fase = .descargando(descarga.acumulador.resumen)
        default:
            break  // llegó tarde: ya se está procesando o se canceló
        }
    }

    private func comprobarCancelacion(_ descarga: Descarga) throws {
        if descarga.cancelacion.activa { throw CancellationError() }
    }

    // MARK: - Utilidades

    /// Partes que hay que pedirle a yt-dlp para una calidad.
    nonisolated static func partes(de opcion: OpcionCalidad) -> [ParteDescarga] {
        var partes: [ParteDescarga] = []
        if let video = opcion.video { partes.append(ParteDescarga(parte: "video", formato: video)) }
        if let audio = opcion.audio { partes.append(ParteDescarga(parte: "audio", formato: audio)) }
        return partes
    }

    /// Carpeta estable por enlace y calidad: si la descarga se corta, al repetirla yt-dlp
    /// continúa los `.part` en vez de empezar de cero.
    ///
    /// En los enlaces firmados que caducan (UC Drive y similares) no cuentan la firma ni la
    /// caducidad: con un enlace nuevo del mismo archivo se continúa la misma descarga.
    nonisolated static func nombreCarpeta(url: URL, calidad: String) -> String {
        let huella = SHA256.hash(data: Data(Enlaces.sinFirma(url).absoluteString.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(huella)-\(calidad)"
    }
}

/// Bandera de cancelación que se lee desde el hilo de Python.
final class BanderaCancelacion {
    private let candado = NSLock()
    private var valor = false

    var activa: Bool {
        candado.lock(); defer { candado.unlock() }
        return valor
    }

    func activar() {
        candado.lock(); valor = true; candado.unlock()
    }

    func reiniciar() {
        candado.lock(); valor = false; candado.unlock()
    }
}

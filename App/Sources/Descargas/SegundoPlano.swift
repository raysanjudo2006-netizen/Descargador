import AVFoundation
import UIKit
import UserNotifications

/// Mantener la descarga viva cuando la app pasa a segundo plano (opción B del diseño).
///
/// - Siempre: `beginBackgroundTask` (iOS da unos 30 s). Si se acaba, se avisa con una
///   notificación local; al volver a la app, yt-dlp reintenta y continúa el `.part`.
/// - Si "Mantener activo" está activado: además se reproduce silencio en bucle (sesión de
///   audio `.playback` + `.mixWithOthers`, no corta tu música), y iOS no suspende la app.
@MainActor
final class SegundoPlano {
    private let registro: Registro
    private var tareaFondo: UIBackgroundTaskIdentifier = .invalid
    private var reproductor: AVAudioPlayer?
    private var observadorInterrupciones: NSObjectProtocol?
    private var observadoresApp: [NSObjectProtocol] = []
    private var tituloActual = ""
    /// Descargas en marcha que piden segundo plano: se apaga todo cuando llega a 0.
    private var activas = 0

    init(registro: Registro = .compartido) {
        self.registro = registro
    }

    /// El audio silencioso está sonando (la app no se congelará).
    var audioActivo: Bool {
        reproductor?.isPlaying ?? false
    }

    /// Una descarga empieza. Con varias a la vez, se cuenta cada una.
    func comenzar(titulo: String, mantenerActivo: Bool) {
        activas += 1
        tituloActual = titulo
        vigilarApp(mantenerActivo: mantenerActivo)
        if tareaFondo == .invalid {
            tareaFondo = UIApplication.shared.beginBackgroundTask(withName: "Descarga") { [weak self] in
                Task { @MainActor in self?.tiempoAgotado() }
            }
        }
        if mantenerActivo {
            iniciarSilencio()
        }
    }

    /// Una descarga acaba. Solo cuando no queda ninguna se suelta el segundo plano.
    func terminar() {
        activas = max(0, activas - 1)
        guard activas == 0 else { return }
        for observador in observadoresApp {
            NotificationCenter.default.removeObserver(observador)
        }
        observadoresApp.removeAll()
        detenerSilencio()
        if tareaFondo != .invalid {
            UIApplication.shared.endBackgroundTask(tareaFondo)
            tareaFondo = .invalid
        }
    }

    /// Deja constancia en el Registro de cuándo la app sale y vuelve durante una descarga:
    /// si algún día se pausa, el Registro dirá por qué.
    private func vigilarApp(mantenerActivo: Bool) {
        guard observadoresApp.isEmpty else { return }
        let centro = NotificationCenter.default
        observadoresApp.append(centro.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.registro.info("App en segundo plano · Mantener activo: \(mantenerActivo ? "sí" : "no") · audio sonando: \(self.audioActivo ? "sí" : "no")",
                                   categoria: "descarga")
            }
        })
        observadoresApp.append(centro.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.registro.info("App de vuelta en primer plano", categoria: "descarga")
            }
        })
    }

    private func tiempoAgotado() {
        if reproductor == nil {
            registro.aviso("iOS suspende la app: la descarga se pausa hasta que vuelvas", categoria: "descarga")
            Notificaciones.enviar(titulo: "Descarga en pausa",
                                  cuerpo: (activas > 1 ? "Abre Descargador para continuar tus \(activas) descargas." : "Abre Descargador para continuar «\(tituloActual)».")
                                      + " Para que no se pause, activa «Mantener activo» en Ajustes.")
        }
        if tareaFondo != .invalid {
            UIApplication.shared.endBackgroundTask(tareaFondo)
            tareaFondo = .invalid
        }
    }

    // MARK: - Audio silencioso

    private func iniciarSilencio() {
        guard reproductor == nil else { return }
        do {
            let sesion = AVAudioSession.sharedInstance()
            try sesion.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try sesion.setActive(true)
            let jugador = try AVAudioPlayer(data: Self.silencioWAV)
            jugador.numberOfLoops = -1
            jugador.volume = 0
            guard jugador.play() else {
                registro.aviso("No se pudo activar «Mantener activo»: el audio silencioso no arrancó", categoria: "descarga")
                return
            }
            reproductor = jugador
            // Una llamada, una alarma u otra app con sonido interrumpen el audio: al terminar,
            // se reactiva la sesión y vuelve a sonar.
            observadorInterrupciones = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] aviso in
                let tipo = (aviso.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                Task { @MainActor in self?.interrupcion(tipo) }
            }
            registro.info("Mantener activo: audio silencioso en marcha", categoria: "descarga")
        } catch {
            registro.aviso("No se pudo activar «Mantener activo»: \(error.localizedDescription)", categoria: "descarga")
        }
    }

    private func interrupcion(_ tipo: AVAudioSession.InterruptionType?) {
        switch tipo {
        case .began:
            registro.aviso("Audio de fondo interrumpido (llamada, alarma u otra app con sonido): la descarga puede pausarse",
                           categoria: "descarga")
        case .ended:
            try? AVAudioSession.sharedInstance().setActive(true)
            let reanudado = reproductor?.play() ?? false
            registro.info("Fin de la interrupción: audio de fondo \(reanudado ? "reanudado" : "NO reanudado")",
                          categoria: "descarga")
        default:
            break
        }
    }

    private func detenerSilencio() {
        guard let jugador = reproductor else { return }
        jugador.stop()
        reproductor = nil
        if let observadorInterrupciones {
            NotificationCenter.default.removeObserver(observadorInterrupciones)
        }
        observadorInterrupciones = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 1 segundo de silencio en WAV (PCM 16 bits, 8 kHz, mono), generado en memoria.
    private static let silencioWAV: Data = {
        let frecuencia: UInt32 = 8_000
        let bytesAudio = frecuencia * 2
        var datos = Data()
        func agregar<T: FixedWidthInteger>(_ valor: T) {
            withUnsafeBytes(of: valor.littleEndian) { datos.append(contentsOf: $0) }
        }
        datos.append(contentsOf: Array("RIFF".utf8)); agregar(UInt32(36 + bytesAudio))
        datos.append(contentsOf: Array("WAVE".utf8))
        datos.append(contentsOf: Array("fmt ".utf8)); agregar(UInt32(16))
        agregar(UInt16(1)); agregar(UInt16(1))                  // PCM, mono
        agregar(frecuencia); agregar(frecuencia * 2)            // frecuencia, bytes por segundo
        agregar(UInt16(2)); agregar(UInt16(16))                 // bytes por muestra, bits
        datos.append(contentsOf: Array("data".utf8)); agregar(bytesAudio)
        datos.append(Data(count: Int(bytesAudio)))
        return datos
    }()
}

/// Notificaciones locales (no requieren cuenta de pago, a diferencia de las push).
enum Notificaciones {
    static func pedirPermiso() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// Envía un aviso inmediato; iOS solo lo muestra si la app no está en primer plano.
    static func enviar(titulo: String, cuerpo: String) {
        let contenido = UNMutableNotificationContent()
        contenido.title = titulo
        contenido.body = cuerpo
        contenido.sound = .default
        let peticion = UNNotificationRequest(identifier: UUID().uuidString, content: contenido, trigger: nil)
        UNUserNotificationCenter.current().add(peticion)
    }
}

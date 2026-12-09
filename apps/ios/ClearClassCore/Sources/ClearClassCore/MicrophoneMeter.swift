import AVFoundation
import Combine

/// Medidor de nível do microfone (0..1).
///
/// Aviso iOS: usar o microfone obriga a sessão `.playAndRecord` e, com
/// headphones Bluetooth, força o perfil HFP (qualidade de reprodução baixa).
/// Por isso este medidor é opt-in e desligado por defeito.
@MainActor
public final class MicrophoneMeter: ObservableObject {
    @Published public private(set) var level: Double = 0
    @Published public private(set) var isRunning = false
    @Published public private(set) var lastError: String?

    private let engine = AVAudioEngine()

    public init() {}

    public func start() {
        guard !isRunning else { return }
        lastError = nil
        do {
            try activateSession()
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let data = buffer.floatChannelData?[0] else { return }
                let count = Int(buffer.frameLength)
                guard count > 0 else { return }
                var sum: Float = 0
                for index in 0..<count { sum += data[index] * data[index] }
                let rms = (sum / Float(count)).squareRoot()
                let value = Double(min(1, rms * 3.2))
                Task { @MainActor in self?.level = value }
            }
            engine.prepare()
            try engine.start()
            isRunning = true
        } catch {
            lastError = "Microfone indisponível. Autoriza o acesso nas definições."
            level = 0
        }
    }

    public func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        level = 0
    }

    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)
        #endif
    }
}

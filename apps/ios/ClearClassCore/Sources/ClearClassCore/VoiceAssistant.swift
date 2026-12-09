import AVFoundation
import Combine

/// Fala frases **finais** em PT-PT e avisa o mixer para fazer ducking.
///
/// Prefere uma voz feminina `pt-PT`, como no plano. O partial nunca chega aqui:
/// quem chama é responsável por passar apenas segmentos finais.
@MainActor
public final class VoiceAssistant: ObservableObject {
    @Published public private(set) var isSpeaking = false
    @Published public private(set) var spokenCount = 0
    @Published public private(set) var lastSpoken = ""
    @Published public private(set) var error: String?
    @Published public private(set) var voiceLabel = ""
    /// Ligar/desligar a fala automática dos segmentos finais.
    @Published public var isEnabled = false

    /// Chamado com `true` ao começar a falar e `false` ao terminar.
    public var onDucking: (@MainActor (Bool) -> Void)?

    public var rate: Float = AVSpeechUtteranceDefaultSpeechRate

    private let synthesizer = AVSpeechSynthesizer()
    private let delegateProxy = SpeechDelegateProxy()
    private var voice: AVSpeechSynthesisVoice?

    public init() {
        synthesizer.delegate = delegateProxy
        delegateProxy.onStart = { [weak self] in
            guard let assistant = self else { return }
            Task { @MainActor in assistant.didStart() }
        }
        delegateProxy.onFinish = { [weak self] in
            guard let assistant = self else { return }
            Task { @MainActor in assistant.didFinish() }
        }
        voice = Self.pickVoice()
        voiceLabel = voice?.name ?? "sem voz PT-PT instalada"
    }

    public func speak(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = voice
        utterance.rate = rate
        lastSpoken = clean
        error = voice == nil ? "Nenhuma voz PT-PT instalada neste dispositivo." : nil
        synthesizer.speak(utterance)
    }

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func didStart() {
        isSpeaking = true
        onDucking?(true)
    }

    private func didFinish() {
        isSpeaking = false
        spokenCount += 1
        onDucking?(false)
    }

    private static func pickVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let portuguese = voices.filter { $0.language == "pt-PT" }
        if let female = portuguese.first(where: { $0.gender == .female }) {
            return female
        }
        return portuguese.first ?? AVSpeechSynthesisVoice(language: "pt-PT")
    }
}

/// Delegate fora do MainActor: os callbacks do sintetizador não são isolados.
final class SpeechDelegateProxy: NSObject, AVSpeechSynthesizerDelegate {
    var onStart: (@Sendable () -> Void)?
    var onFinish: (@Sendable () -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        onStart?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onFinish?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onFinish?()
    }
}

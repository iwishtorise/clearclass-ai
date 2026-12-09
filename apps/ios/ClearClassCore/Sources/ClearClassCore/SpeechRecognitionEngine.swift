import AVFoundation
import Combine
import Speech
#if os(iOS)
import UIKit
#endif

private final class AudioRingBuffer {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var frames = 0
    private let maxFrames = 36_000 // ~750 ms at 48 kHz
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        buffers.append(buffer)
        frames += Int(buffer.frameLength)
        while frames > maxFrames, let first = buffers.first {
            buffers.removeFirst(); frames -= Int(first.frameLength)
        }
    }
    func snapshot() -> [AVAudioPCMBuffer] { lock.lock(); defer { lock.unlock() }; return buffers }
}

/// Reconhecimento de fala PT-PT com o Speech framework da Apple.
///
/// `usesOnDeviceRecognition` só é verdadeiro quando o pedido foi configurado com
/// `requiresOnDeviceRecognition` e o sistema aceitou — é a única prova de que o
/// áudio não sai do dispositivo. A UI usa essa propriedade para (a) mostrar o
/// caminho em uso e (b) bloquear a fala automática quando não é local.
///
/// Usa o microfone: no iPhone isso força a sessão `.playAndRecord` e, com
/// headphones Bluetooth, o perfil HFP.
@MainActor
public final class SpeechRecognitionEngine: ObservableObject {
    public enum PassEvent {
        case begin(UUID)
        case volatile(UUID, String)
        case stable(UUID, String)
        case partial(UUID, String)
        case end(UUID, String)
    }
    public let passEvents = PassthroughSubject<PassEvent, Never>()
    private var activePass: UUID?

    private func endPass(_ text: String = "") {
        guard let id = activePass else { return }
        activePass = nil
        print("\(Date().timeIntervalSince1970) ASR_PASS_END id=\(id)")
        passEvents.send(.end(id, text))
    }
    public struct Segment: Identifiable, Sendable {
        public let id = UUID()
        public let text: String
        public let confidence: Double
        public let startedAt: Date
        public let endedAt: Date
    }

    public enum Status: Sendable, Equatable {
        case idle
        case listening
        case denied
        case unavailable
        case error(String)
    }

    @Published public private(set) var status: Status = .idle
    @Published public private(set) var partialText: String = ""
    @Published public private(set) var segments: [Segment] = []
    @Published public private(set) var usesOnDeviceRecognition = false
    @Published public private(set) var firstPartialMs: Int?
    @Published public private(set) var captureAudioLagMs: Int = 0
    @Published public private(set) var diagnosticCallbackCount = 0
    @Published public private(set) var diagnosticLastError = ""
    public var diagnosticASRMode = false
    public private(set) var captureStartedAt: Date?
    public var benchmarkDistance = "1m"
    public var benchmarkMode = true
    public let benchmarkReference = "Hoje estou a testar o Clear Class a uma distância diferente para avaliar se consegue ouvir e transcrever corretamente toda a frase."

    /// Se este dispositivo tem sequer um modelo PT-PT local instalado.
    public var supportsOnDevice: Bool {
        recognizer?.supportsOnDeviceRecognition ?? false
    }
    public var diagnosticTaskActive: Bool { task != nil }
    public var diagnosticEngineRunning: Bool { engine.isRunning }
    public var diagnosticInputTapInstalled: Bool { inputTapInstalled }
    public var diagnosticRequestActive: Bool { request != nil }
    #if os(iOS)
    public var diagnosticMicrophoneActive: String { usingModernTranscriber ? (modernSession != nil && status == .listening ? "Sim" : "Não") : (engine.isRunning && inputTapInstalled ? "Sim" : "Não") }
    public var diagnosticSampleRate: String { "\(Int(AVAudioSession.sharedInstance().sampleRate)) Hz" }
    public var diagnosticASRLocale: String { recognizer?.locale.identifier ?? "pt-PT" }
    public var diagnosticAudioCategory: String { AVAudioSession.sharedInstance().category.rawValue }
    public var diagnosticAudioMode: String { AVAudioSession.sharedInstance().mode.rawValue }
    public var diagnosticInputRoute: String { AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portName).joined(separator: ", ") }
    public var diagnosticOutputRoute: String { AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName).joined(separator: ", ") }
    #else
    public var diagnosticMicrophoneActive: String { engine.isRunning && inputTapInstalled ? "Sim" : "Não" }
    public var diagnosticSampleRate: String { "indisponível" }
    public var diagnosticASRLocale: String { recognizer?.locale.identifier ?? "pt-PT" }
    public var diagnosticAudioCategory: String { "unsupported" }
    public var diagnosticAudioMode: String { "unsupported" }
    public var diagnosticInputRoute: String { "unsupported" }
    public var diagnosticOutputRoute: String { "unsupported" }
    #endif

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "pt-PT"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var startedAt = Date()
    private var notificationTokens: [NSObjectProtocol] = []
    private var restartPending = false
    private var bufferCount = 0
    private var ignoreRouteChangesUntil = Date.distantPast
    private let ring = AudioRingBuffer()
    private var startRequestedAt = Date()
    private var firstInputLogged = false
    private var firstNonSilentLogged = false
    private var firstPartialLogged = false
    private var rmsSum: Double = 0
    private var rmsMax: Float = 0
    private var rmsSamples = 0
    private var finishing = false
    private var finalReceived = false
    private var latestPartial = ""
    private var bestPartial = ""
    private var bestPartialWords = 0
    private var partialHistory: [(text: String, timestamp: Date, words: Int)] = []
    private var finalText = ""
    private var inputTapInstalled = false
    private var modernSession: AnyObject?
    private var usingModernTranscriber = false

    public init() {
        let center = NotificationCenter.default
        #if os(iOS)
        notificationTokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        notificationTokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        #endif
        #if os(iOS)
        notificationTokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        notificationTokens.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleForeground() }
        })
        #endif
    }

    deinit { notificationTokens.forEach(NotificationCenter.default.removeObserver) }

    public func start() {
        guard status != .listening else {
            print("\(Date().timeIntervalSince1970) START_IGNORED reason=already_listening")
            return
        }
        if status != .idle {
            print("\(Date().timeIntervalSince1970) START_RECOVERING previous_status=\(status)")
            stop()
        }
        print("\(Date().timeIntervalSince1970) START_REQUESTED")
        print("\(Date().timeIntervalSince1970) DISTANCE_TEST distance=\(benchmarkDistance)")
        latestPartial = ""; bestPartial = ""; bestPartialWords = 0; partialHistory.removeAll(); finalText = ""
        startRequestedAt = Date()
        diagnosticLastError = ""
        #if os(iOS)
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            print("\(Date().timeIntervalSince1970) MIC_PERMISSION granted=\(granted)")
            SFSpeechRecognizer.requestAuthorization { authorization in
                print("\(Date().timeIntervalSince1970) SPEECH_PERMISSION status=\(authorization.rawValue)")
                Task { @MainActor in
                    guard let self else { return }
                    guard granted, authorization == .authorized else { self.status = .denied; return }
                    self.begin()
                }
            }
        }
        #else
        SFSpeechRecognizer.requestAuthorization { _ in }
        #endif
    }

    public func stop() {
        endPass()
        if #available(iOS 26.0, macOS 26.0, *), let session = modernSession as? ModernSpeechTranscriberSession {
            session.stop()
            modernSession = nil
            usingModernTranscriber = false
        }
        if rmsSamples > 0 {
            print("\(Date().timeIntervalSince1970) AUDIO_METRICS buffers=\(rmsSamples) rms_mean=\(rmsSum / Double(rmsSamples)) rms_peak=\(rmsMax)")
        }
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0); inputTapInstalled = false
            engine.stop()
        }
        partialText = ""
        firstPartialMs = nil
        captureAudioLagMs = 0
        captureStartedAt = nil
        usesOnDeviceRecognition = false
        status = .idle
    }

    public func finishForBenchmark() async {
        guard benchmarkMode, status == .listening, !finishing else { return }
        finishing = true
        finalReceived = false
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); inputTapInstalled = false; engine.stop() }
        request?.endAudio()
        print("\(Date().timeIntervalSince1970) ASR_END_AUDIO distance=\(benchmarkDistance)")
        let deadline = Date().addingTimeInterval(2.5)
        while !finalReceived && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        if !finalReceived { print("\(Date().timeIntervalSince1970) ASR_FINAL_TIMEOUT distance=\(benchmarkDistance)") }
        let source = finalText.isEmpty ? "partialFallback" : "final"
        let selected = finalText.isEmpty ? bestPartial : finalText
        let metrics = BenchmarkWER.calculate(reference: benchmarkReference, hypothesis: selected)
        print("\(Date().timeIntervalSince1970) BENCHMARK_RESULT source=\(source) text=\(selected)")
        print("\(Date().timeIntervalSince1970) BENCHMARK_WER source=\(source) substitutions=\(metrics.substitutions) deletions=\(metrics.deletions) insertions=\(metrics.insertions) reference_words=\(metrics.referenceWords) wer=\(metrics.wer)")
        stop()
        finishing = false
    }

    private func begin() {
        if #available(iOS 26.0, macOS 26.0, *) {
            beginModernTranscriber()
            return
        }
        beginLegacyRecognizer()
    }

    private func beginLegacyRecognizer() {
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        guard let recognizer, recognizer.isAvailable else {
            print("\(Date().timeIntervalSince1970) ASR_UNAVAILABLE")
            status = .unavailable
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            // O Core standalone nunca cai silenciosamente para reconhecimento
            // remoto: sem modelo local PT-PT instalado, a sessão não começa.
            status = .unavailable
            print("\(Date().timeIntervalSince1970) ASR_UNAVAILABLE on_device=false")
            return
        }
        do {
            try configureSession()
        } catch {
            diagnosticLastError = "ASR_START_SESSION_ERROR: \(error.localizedDescription)"
            print("\(Date().timeIntervalSince1970) ASR_START_ERROR stage=session error=\(error.localizedDescription)")
            status = .error("Não foi possível preparar a sessão de áudio.")
            return
        }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        print("\(Date().timeIntervalSince1970) AUDIO_SESSION_ACTIVE category=\(session.category.rawValue) mode=\(session.mode.rawValue) options=\(session.categoryOptions.rawValue) sample_rate=\(session.sampleRate) channels=\(session.inputNumberOfChannels)")
        if let route = session.currentRoute.inputs.first { print("\(Date().timeIntervalSince1970) INPUT_ROUTE name=\(route.portName) type=\(route.portType.rawValue)") }
        #endif

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        self.request = request
        let preroll = ring.snapshot()
        for buffer in preroll { request.append(buffer) }
        if !preroll.isEmpty { print("\(Date().timeIntervalSince1970) ASR_PREROLL buffers=\(preroll.count)") }

        let input = engine.inputNode
        if #available(iOS 13.0, *) {
            do { try input.setVoiceProcessingEnabled(true) }
            catch { print("\(Date().timeIntervalSince1970) AUDIO_VOICE_PROCESSING_UNAVAILABLE error=\(error.localizedDescription)") }
        }
        let format = input.inputFormat(forBus: 0)
        let audioRing = ring
        print("\(Date().timeIntervalSince1970) INPUT_FORMAT sample_rate=\(format.sampleRate) channels=\(format.channelCount)")
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            audioRing.append(buffer)
            request.append(buffer)
            let rms: Float
            if let data = buffer.floatChannelData, buffer.frameLength > 0 {
                var sum: Float = 0
                for i in 0..<Int(buffer.frameLength) { sum += data[0][i] * data[0][i] }
                rms = sqrt(sum / Float(buffer.frameLength))
            } else { rms = 0 }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bufferCount += 1
                self.rmsSum += Double(rms)
                self.rmsMax = max(self.rmsMax, rms)
                self.rmsSamples += 1
                if !self.firstInputLogged {
                    self.firstInputLogged = true
                    print("\(Date().timeIntervalSince1970) FIRST_INPUT_BUFFER ms=\(Int(Date().timeIntervalSince(self.startRequestedAt) * 1000))")
                }
                if rms > 0.002 && !self.firstNonSilentLogged {
                    self.firstNonSilentLogged = true
                    print("\(Date().timeIntervalSince1970) FIRST_NON_SILENT_BUFFER rms=\(rms) ms=\(Int(Date().timeIntervalSince(self.startRequestedAt) * 1000))")
                }
                if self.bufferCount == 1 || self.bufferCount % 20 == 0 { print("\(Date().timeIntervalSince1970) INPUT_BUFFER count=\(self.bufferCount) rms=\(rms) frames=\(buffer.frameLength)") }
            }
        }
        inputTapInstalled = true
        print("\(Date().timeIntervalSince1970) INPUT_TAP_INSTALLED")

        engine.prepare()
        do {
            try engine.start()
        } catch {
            status = .error("Microfone indisponível.")
            return
        }
        print("\(Date().timeIntervalSince1970) AUDIO_ENGINE_STARTED running=\(engine.isRunning)")

        startedAt = Date()
        captureStartedAt = startedAt
        firstPartialMs = nil
        bufferCount = 0
        firstInputLogged = false
        firstNonSilentLogged = false
        firstPartialLogged = false
        diagnosticCallbackCount = 0
        rmsSum = 0
        rmsMax = 0
        rmsSamples = 0
        // Publicado só depois de a captura arrancar: nunca anunciar privacidade sem sessão viva.
        usesOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        status = .listening
        print("\(Date().timeIntervalSince1970) ASR_TASK_STARTING available=\(recognizer.isAvailable) on_device=\(recognizer.supportsOnDeviceRecognition)")

        endPass()
        let id = UUID()
        activePass = id
        print("\(Date().timeIntervalSince1970) ASR_PASS_BEGIN id=\(id)")
        passEvents.send(.begin(id))
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.activePass == id else { return }
                self.diagnosticCallbackCount += 1
                if let result {
                    let text = result.bestTranscription.formattedString
                    if !text.isEmpty {
                        self.latestPartial = text
                        let words = text.split(whereSeparator: { $0.isWhitespace }).count
                        self.partialHistory.append((text, Date(), words))
                        if words > self.bestPartialWords || (words == self.bestPartialWords && text != self.bestPartial) {
                            self.bestPartial = text; self.bestPartialWords = words
                        }
                    }
                    let segmentTrace = result.bestTranscription.segments.map { segment in
                        "\(segment.substring)@\(String(format: "%.3f", segment.timestamp))s/\(String(format: "%.3f", segment.duration))s/c\(String(format: "%.2f", segment.confidence))"
                    }.joined(separator: "|")
                    print("\(Date().timeIntervalSince1970) ASR_SEGMENTS final=\(result.isFinal) trace=\(segmentTrace)")
                    let confidence = Double(result.bestTranscription.segments.last?.confidence ?? 0)
                    if !text.isEmpty && self.firstPartialMs == nil, let capture = self.captureStartedAt {
                        self.firstPartialMs = Int(Date().timeIntervalSince(capture) * 1000)
                        if !self.firstPartialLogged { self.firstPartialLogged = true; print("\(Date().timeIntervalSince1970) FIRST_ASR_PARTIAL ms=\(self.firstPartialMs ?? -1)") }
                    }
                    if let capture = self.captureStartedAt {
                        let audioTimestampMs = Int((result.bestTranscription.segments.last?.timestamp ?? 0) * 1000)
                        self.captureAudioLagMs = max(0, Int(Date().timeIntervalSince(capture) * 1000) - audioTimestampMs)
                    }
                    if result.isFinal {
                        self.endPass(text)
                        self.finalReceived = true
                        self.finalText = text
                        print("\(Date().timeIntervalSince1970) ASR_FINAL text=\(text)")
                        if !text.isEmpty {
                            self.segments.append(
                                Segment(
                                    text: text,
                                    confidence: confidence,
                                    startedAt: self.startedAt,
                                    endedAt: Date()
                                )
                            )
                        }
                        // An empty final callback must not erase the last valid partial.
                        // The UI/commit layer still needs it to reconcile and flush the suffix.
                        if text.isEmpty {
                            print("\(Date().timeIntervalSince1970) ASR_FINAL_EMPTY preserved_latest_partial=\(self.latestPartial.debugDescription)")
                        } else {
                            self.partialText = ""
                        }
                    } else {
                        self.passEvents.send(.partial(id, text))
                        self.partialText = text
                        if !text.isEmpty { print("\(Date().timeIntervalSince1970) ASR_PARTIAL text=\(text)") }
                    }
                }
                if let error {
                    print("\(Date().timeIntervalSince1970) ASR_ERROR \(error.localizedDescription)")
                    if !self.finishing { self.restartRecognition() }
                } else if result?.isFinal == true && !self.finishing && !self.benchmarkMode {
                    self.restartRecognition()
                }
            }
        }
        print("\(Date().timeIntervalSince1970) ASR_TASK_STARTED")
        ignoreRouteChangesUntil = Date().addingTimeInterval(1.5)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func beginModernTranscriber() {
        do {
            try configureSession()
        } catch {
            diagnosticLastError = "ASR_START_SESSION_ERROR: \(error.localizedDescription)"
            print("\(Date().timeIntervalSince1970) ASR_START_ERROR stage=session error=\(error.localizedDescription)")
            status = .error("Não foi possível preparar a sessão de áudio.")
            return
        }

        latestPartial = ""
        bestPartial = ""
        bestPartialWords = 0
        partialHistory.removeAll()
        finalText = ""
        startRequestedAt = Date()
        captureStartedAt = startRequestedAt
        firstPartialMs = nil
        diagnosticCallbackCount = 0
        usingModernTranscriber = true

        let session = ModernSpeechTranscriberSession(
            stabilityMilliseconds: 150,
            onReady: { [weak self] in
                guard let self, self.modernSession != nil else { return }
                self.status = .listening
                self.usesOnDeviceRecognition = true
                self.startedAt = Date()
                print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_READY stability_ms=400")
            },
            onVolatile: { [weak self] text in
                guard let self, self.modernSession != nil, !text.isEmpty else { return }
                let id = self.ensureModernPass()
                self.diagnosticCallbackCount += 1
                self.latestPartial = text
                self.partialText = text
                if self.firstPartialMs == nil, let capture = self.captureStartedAt {
                    self.firstPartialMs = Int(Date().timeIntervalSince(capture) * 1000)
                }
                self.passEvents.send(.volatile(id, text))
            },
            onStable: { [weak self] text in
                guard let self, self.modernSession != nil, !text.isEmpty else { return }
                let id = self.ensureModernPass()
                self.passEvents.send(.stable(id, text))
                print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_STABLE text=\(text.debugDescription)")
            },
            onFinal: { [weak self] text in
                guard let self, self.modernSession != nil else { return }
                guard self.activePass != nil || !text.isEmpty else { return }
                _ = self.ensureModernPass()
                self.finalText = text
                self.endPass(text)
                self.partialText = ""
                if !text.isEmpty {
                    self.segments.append(Segment(text: text, confidence: 1, startedAt: self.startedAt, endedAt: Date()))
                }
                print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_FINAL text=\(text.debugDescription)")
            },
            onEnded: { [weak self] in
                guard let self, self.usingModernTranscriber, self.status == .listening, !self.restartPending else { return }
                print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_ENDED restarting=true")
                self.restartRecognition()
            },
            onError: { [weak self] message in
                guard let self else { return }
                self.diagnosticLastError = "ASR_START_ERROR: \(message)"
                print("\(Date().timeIntervalSince1970) ASR_START_ERROR stage=transcriber error=\(message)")
                self.status = .error(message)
                self.usesOnDeviceRecognition = false
                self.usingModernTranscriber = false
                self.modernSession = nil
            }
        )
        modernSession = session
        session.start()
    }

    private func ensureModernPass() -> UUID {
        if let activePass { return activePass }
        let id = UUID()
        activePass = id
        print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_PASS_BEGIN id=\(id)")
        passEvents.send(.begin(id))
        return id
    }

    private func restartRecognition() {
        guard status == .listening, !restartPending else { return }
        restartPending = true
        endPass()
        print("\(Date().timeIntervalSince1970) ASR_SESSION_RESTART")
        let wasModern = usingModernTranscriber
        if usingModernTranscriber {
            if #available(iOS 26.0, macOS 26.0, *) {
                (modernSession as? ModernSpeechTranscriberSession)?.stop()
            }
            modernSession = nil
            usingModernTranscriber = false
        }
        task?.cancel(); task = nil; request?.endAudio(); request = nil
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        let delay: TimeInterval = wasModern ? 0 : 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.restartPending = false
            if self.status == .listening { self.begin() }
        }
    }

    #if os(iOS)
    private func handleInterruption(_ note: Notification) {
        guard status == .listening else { return }
        let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) ?? .began
        print("\(Date().timeIntervalSince1970) AUDIO_INTERRUPTION type=\(type.rawValue)")
        if type == .began { restartPending = true; if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() } }
        else { restartPending = false; restartRecognition() }
    }

    private func handleRouteChange(_ note: Notification) {
        guard status == .listening else { return }
        let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        print("\(Date().timeIntervalSince1970) AUDIO_ROUTE_CHANGE reason=\(reason)")
        if Date() < ignoreRouteChangesUntil || restartPending {
            print("\(Date().timeIntervalSince1970) AUDIO_ROUTE_CHANGE ignored=stabilizing")
            return
        }
        restartRecognition()
    }
    #endif

    #if os(iOS)
    private func handleBackground() {
        guard status == .listening else { return }
        print("\(Date().timeIntervalSince1970) ASR_BACKGROUND")
        restartPending = true
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
    }

    private func handleForeground() {
        guard status == .listening else { return }
        print("\(Date().timeIntervalSince1970) ASR_FOREGROUND")
        restartPending = false
        restartRecognition()
    }
    #endif

    private func configureSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // Full-duplex: reuse the Noise session when it is already active.
        let required: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers]
        let alreadyConfigured = session.category == .playAndRecord
            && session.mode == .voiceChat
            && required.isSubset(of: session.categoryOptions)
        if !alreadyConfigured {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: required)
        }
        try session.setActive(true)
        if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            do {
                try session.setPreferredInput(builtInMic)
                print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED name=\(builtInMic.portName) type=\(builtInMic.portType.rawValue)")
            } catch {
                print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED_FALLBACK reason=\(error.localizedDescription) route=\(session.currentRoute.inputs.map(\.portName).joined(separator: ","))")
            }
        } else {
            print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED_FALLBACK reason=built_in_mic_unavailable route=\(session.currentRoute.inputs.map(\.portName).joined(separator: ","))")
        }
        let options = session.categoryOptions
        let input = session.currentRoute.inputs.map { "\($0.portName):\($0.portType.rawValue)" }.joined(separator: ",")
        let output = session.currentRoute.outputs.map { "\($0.portName):\($0.portType.rawValue)" }.joined(separator: ",")
        print("\(Date().timeIntervalSince1970) AUDIO_SESSION_EFFECTIVE category=\(session.category) mode=\(session.mode) options=\(options.rawValue) mix=\(options.contains(.mixWithOthers)) duck=\(options.contains(.duckOthers)) defaultSpeaker=\(options.contains(.defaultToSpeaker)) input=\(input) output=\(output) sample_rate=\(session.sampleRate) input_channels=\(session.inputNumberOfChannels) output_channels=\(session.outputNumberOfChannels)")
        print("\(Date().timeIntervalSince1970) AUDIO_VOICE_PROCESSING enabled=\(engine.inputNode.isVoiceProcessingEnabled)")
        #endif
    }
}

@available(iOS 26.0, macOS 26.0, *)
@MainActor
private final class ModernSpeechTranscriberSession {
    private let stabilityMilliseconds: UInt64
    private let onReady: () -> Void
    private let onVolatile: (String) -> Void
    private let onStable: (String) -> Void
    private let onFinal: (String) -> Void
    private let onEnded: () -> Void
    private let onError: (String) -> Void

    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var analysisTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var stabilityClock: Task<Void, Never>?
    private var tracker = VolatileStabilityTracker()
    private var tapInstalled = false
    private var stopped = false

    init(
        stabilityMilliseconds: UInt64,
        onReady: @escaping () -> Void,
        onVolatile: @escaping (String) -> Void,
        onStable: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void,
        onEnded: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.stabilityMilliseconds = stabilityMilliseconds
        self.onReady = onReady
        self.onVolatile = onVolatile
        self.onStable = onStable
        self.onFinal = onFinal
        self.onEnded = onEnded
        self.onError = onError
    }

    func start() {
        guard analysisTask == nil else { return }
        stopped = false
        analysisTask = Task { [weak self] in await self?.run() }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        stabilityClock?.cancel()
        stabilityClock = nil
        tracker.reset()
        engine?.stop()
        if tapInstalled {
            engine?.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        continuation?.finish()
        continuation = nil
        Task { [weak self] in
            guard let self else { return }
            try? await self.analyzer?.finalizeAndFinishThroughEndOfInput()
            self.resultsTask?.cancel()
            self.analysisTask?.cancel()
            self.resultsTask = nil
            self.analysisTask = nil
            self.analyzer = nil
            self.transcriber = nil
            self.engine = nil
        }
    }

    private func run() async {
        do {
            let locale = Locale(identifier: "pt-PT")
            guard await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil,
                  SpeechTranscriber.isAvailable else {
                throw ModernTranscriberError.unsupportedLocale
            }

            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            self.transcriber = transcriber
            let assetStatus = await AssetInventory.status(forModules: [transcriber])
            if assetStatus != .installed {
                guard assetStatus != .unsupported else { throw ModernTranscriberError.unsupportedLocale }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
                guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                    throw ModernTranscriberError.modelNotInstalled
                }
            }

            let (stream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
            continuation = inputContinuation
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            let engine = AVAudioEngine()
            self.engine = engine
            let input = engine.inputNode
            #if os(iOS)
            // Keep input and output active together and let the system's
            // voice-processing path remove the speaker reference from the mic.
            let audioSession = AVAudioSession.sharedInstance()
            try configureSharedAudioSession(audioSession)
            if !input.isVoiceProcessingEnabled {
                try input.setVoiceProcessingEnabled(true)
            }
            #endif
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0,
                  inputFormat.channelCount > 0,
                  let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
                  let bridge = ModernAnalyzerAudioBridge(input: inputFormat, output: analyzerFormat, continuation: inputContinuation)
            else { throw ModernTranscriberError.invalidInputFormat }

            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            print("\(Date().timeIntervalSince1970) ASR_CONFIGURATION locale=\(locale.identifier) preset=progressiveTranscription assets=installed input_rate=\(inputFormat.sampleRate) analyzer_rate=\(analyzerFormat.sampleRate) input_channels=\(inputFormat.channelCount) voice_processing=\(input.isVoiceProcessingEnabled)")
            resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        let text = String(result.text.characters)
                        await MainActor.run {
                            self?.receive(text: text, isFinal: result.isFinal)
                        }
                    }
                    await MainActor.run {
                        guard let self, !self.stopped else { return }
                        print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_RESULTS_ENDED")
                        self.onEnded()
                    }
                } catch is CancellationError {
                } catch {
                    await MainActor.run { self?.fail(error) }
                }
            }

            guard !stopped else { return }
            input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat, block: bridge.receive)
            tapInstalled = true
            engine.prepare()
            try engine.start()
            print("\(Date().timeIntervalSince1970) SPEECH_TRANSCRIBER_INPUT_READY sample_rate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount) tap=true engine=\(engine.isRunning)")
            startStabilityClock()
            onReady()
            // Start consuming only after the tap and engine are live. Waiting
            // here before installing the tap leaves the analyzer with an empty
            // stream and prevents Start from reaching the active state.
            try await analyzer.start(inputSequence: stream)
            guard !stopped else { return }
        } catch is CancellationError {
        } catch {
            fail(error)
        }
    }

    private func receive(text: String, isFinal: Bool) {
        guard !stopped else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            tracker.reset()
            onFinal(clean)
            return
        }
        guard !clean.isEmpty else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
        tracker.observe(clean, at: now)
        onVolatile(clean)
    }

    private func startStabilityClock() {
        stabilityClock?.cancel()
        stabilityClock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, !self.stopped else { return }
                let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
                if let stable = self.tracker.stableText(at: now, thresholdMilliseconds: self.stabilityMilliseconds) {
                    self.onStable(stable)
                }
            }
        }
    }

    #if os(iOS)
    private func configureSharedAudioSession(_ session: AVAudioSession) throws {
        let required: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers]
        let alreadyConfigured = session.category == .playAndRecord
            && session.mode == .voiceChat
            && required.isSubset(of: session.categoryOptions)
        if !alreadyConfigured {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: required)
        }
        // Keep the shared session active. Deactivation would interrupt a
        // NoiseGenerator player that is already rendering to the route.
        try session.setActive(true)
        if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            do {
                try session.setPreferredInput(builtInMic)
                print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED name=\(builtInMic.portName) type=\(builtInMic.portType.rawValue)")
            } catch {
                print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED_FALLBACK reason=\(error.localizedDescription) route=\(session.currentRoute.inputs.map(\.portName).joined(separator: ","))")
            }
        } else {
            print("\(Date().timeIntervalSince1970) ASR_INPUT_PREFERRED_FALLBACK reason=built_in_mic_unavailable route=\(session.currentRoute.inputs.map(\.portName).joined(separator: ","))")
        }
    }
    #endif

    private func fail(_ error: Error) {
        guard !stopped else { return }
        stop()
        onError("SpeechTranscriber indisponível: \(error.localizedDescription)")
    }

    private enum ModernTranscriberError: Error {
        case unsupportedLocale
        case modelNotInstalled
        case invalidInputFormat
    }
}

@available(iOS 26.0, macOS 26.0, *)
private final class ModernAnalyzerAudioBridge: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let lock = NSLock()
    private var frames: Int64 = 0
    private var loggedFirstSignal = false

    init?(input: AVAudioFormat, output: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
        self.continuation = continuation
    }

    func receive(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard buffer.frameLength > 0, buffer.format == converter.inputFormat else { return }
        if !loggedFirstSignal, let samples = buffer.floatChannelData?[0] {
            let count = Int(buffer.frameLength)
            let energy = (0..<count).reduce(Float(0)) { $0 + samples[$1] * samples[$1] }
            if sqrt(energy / Float(count)) > 0.002 {
                loggedFirstSignal = true
                print("\(Date().timeIntervalSince1970) LATENCY_MIC_FIRST_SIGNAL sampleFrame=\(frames) rms=\(sqrt(energy / Float(count)))")
            }
        }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * converter.outputFormat.sampleRate / buffer.format.sampleRate)) + 256
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            guard !supplied else {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, converted.frameLength > 0 else {
            print("\(Date().timeIntervalSince1970) ASR_CONVERSION_NO_AUDIO status=\(status.rawValue) error=\(String(describing: error))")
            return
        }
        let start = CMTime(value: frames, timescale: CMTimeScale(converter.outputFormat.sampleRate))
        frames += Int64(converted.frameLength)
        continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: start))
    }
}

import AVFoundation
import Combine
import Foundation

/// Captação contínua do iPhone e envio por Wi-Fi para o Mac.
///
/// - `AVAudioEngine` capta os microfones integrados com o modo `.measurement`
///   (sem AGC, sem cancelamento de eco, sem supressão de ruído): o Whisper
///   recebe a voz o mais fiel possível.
/// - Converte para PCM 16 bits mono à taxa escolhida (16 kHz por omissão) e
///   envia pacotes de 40 ms com número de sequência e timestamp.
/// - Reconecta sozinho com backoff; a captura continua entre tentativas.
/// - Mede RTT com ping/pong (não depende de relógios iguais) e mostra o estado
///   do buffer e das perdas reportado pelo Mac.
///
/// O áudio só vai para o endereço privado indicado pelo utilizador. Não há
/// serviços Apple, Google ou terceiros: o Mac faz todo o reconhecimento.
@MainActor
public final class PhoneMicLink: ObservableObject {
    public enum State: Equatable {
        case idle
        case connecting
        case streaming
        case reconnecting
        case failed(String)

        public var label: String {
            switch self {
            case .idle: return "Desligado"
            case .connecting: return "A ligar…"
            case .streaming: return "A transmitir"
            case .reconnecting: return "A reconectar…"
            case .failed(let message): return message
            }
        }

        public var isLive: Bool {
            if case .streaming = self { return true }
            return false
        }
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var isCapturing = false
    @Published public private(set) var level: Double = 0
    @Published public private(set) var peakDbfs: Double = -120
    @Published public private(set) var sampleRate: Double = 16000
    @Published public private(set) var rttMs: Double = 0
    @Published public private(set) var serverBufferMs: Double = 0
    @Published public private(set) var serverLossPercent: Double = 0
    @Published public private(set) var packetsSent: Int = 0
    @Published public private(set) var droppedPackets: Int = 0
    @Published public private(set) var bytesSent: Int = 0
    @Published public private(set) var reconnectCount: Int = 0
    @Published public private(set) var lastError: String?

    private let engine = AVAudioEngine()
    private let capture = CapturePipeline()
    private let packets = Packetizer()
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    private var reportTimer: Timer?
    private var reconnectTask: Task<Void, Never>?

    private var host = ""
    private var port = 8791
    private var token = ""
    private var targetRate: Double = 16000
    private var sessionId = UUID().uuidString
    private var userStopped = true
    private var handshakeDone = false
    private var pendingSends = 0
    private var pingSentAt: TimeInterval = 0
    private var pingCounter = 0

    public init() {}

    /// Há uma sessão aceite pelo Mac e a receber áudio.
    public var isStreaming: Bool { state.isLive }

    // MARK: - API

    public func connect(host: String, port: Int, token: String, sampleRate: Double = 16000) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0, port < 65536, !trimmedToken.isEmpty else {
            lastError = "Indica o IP do Mac, a porta e o token."
            return
        }

        stop()
        self.host = trimmedHost
        self.port = port
        self.token = trimmedToken
        self.targetRate = sampleRate
        self.sampleRate = sampleRate
        userStopped = false
        lastError = nil
        reconnectCount = 0

        Task { [weak self] in
            guard let self else { return }
            guard await self.ensureMicrophonePermission() else {
                self.state = .failed("Microfone recusado. Autoriza em Definições → ClearClass.")
                self.userStopped = true
                return
            }
            do {
                try self.startCapture()
            } catch {
                self.state = .failed("Não foi possível abrir o microfone: \(error.localizedDescription)")
                self.userStopped = true
                return
            }
            self.openSocket()
        }
    }

    public func stop() {
        userStopped = true
        handshakeDone = false
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTimer?.invalidate()
        pingTimer = nil
        reportTimer?.invalidate()
        reportTimer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        stopCapture()
        state = .idle
        level = 0
    }

    /// Botão imediato: corta captação e ligação sem esperar pelo servidor.
    public func panic() {
        stop()
        packetsSent = 0
        droppedPackets = 0
        bytesSent = 0
        rttMs = 0
        serverBufferMs = 0
        serverLossPercent = 0
        peakDbfs = -120
    }

    // MARK: - Captação

    private func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private func startCapture() throws {
        guard !isCapturing else { return }

        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        // `.measurement` desliga AGC/denoise do sistema; `.mixWithOthers` não
        // interrompe outros áudios. Sem Bluetooth: HFP degradaria a qualidade.
        try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers])
        try audioSession.setPreferredSampleRate(48000)
        try audioSession.setActive(true)
        #endif

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "ClearClass", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Nenhum microfone disponível neste iPhone.",
            ])
        }

        try capture.configure(from: inputFormat, toRate: targetRate)

        // A conversão corre no thread de áudio; só o resultado (Sendable) salta
        // para o MainActor. Nada de tocar em estado do ator dentro do tap.
        let pipeline = capture
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let chunk = pipeline.process(buffer) else { return }
            Task { @MainActor [weak self] in
                self?.ingest(chunk)
            }
        }

        engine.prepare()
        try engine.start()
        isCapturing = true
        state = .connecting
    }

    private func stopCapture() {
        guard isCapturing else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isCapturing = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// Recebe 40 ms de PCM já convertido (MainActor): mede, empacota e envia.
    private func ingest(_ chunk: CaptureChunk) {
        level = min(1, max(0, chunk.rms * 3.2))
        peakDbfs = max(-120, 20 * log10(max(chunk.peak, 1e-7)))
        guard handshakeDone, socket != nil else { return }

        let frames = Int(targetRate / 25) // 40 ms
        packets.append(chunk.samples, frames: frames) { [weak self] packetSamples in
            guard let self else { return }
            self.sendAudio(packetSamples)
        }
    }

    private func sendAudio(_ samples: [Int16]) {
        guard let socket, handshakeDone else { return }
        if pendingSends >= 8 {
            // A rede não acompanha: perder um pacote é melhor do que somar atraso.
            droppedPackets += 1
            return
        }

        let seq = packets.nextSequence()
        let ts = packets.timestampMs()
        let data = Self.encodePacket(seq: seq, captureTsMs: ts, samples: samples)
        pendingSends += 1
        socket.send(.data(data)) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingSends = max(0, self.pendingSends - 1)
                if let error {
                    self.handleTransportError(error)
                } else {
                    self.packetsSent += 1
                    self.bytesSent += data.count
                }
            }
        }
    }

    // MARK: - Ligação

    private func openSocket() {
        guard !userStopped else { return }
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        guard let url = URL(string: "ws://\(host):\(port)/phone?token=\(encodedToken)") else {
            state = .failed("Endereço inválido.")
            userStopped = true
            return
        }

        sessionId = UUID().uuidString
        handshakeDone = false
        pendingSends = 0
        packets.resetSequence()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.waitsForConnectivity = false
        let newSession = URLSession(configuration: configuration)
        let task = newSession.webSocketTask(with: url)

        session = newSession
        socket = task
        state = .connecting
        task.resume()
        sendHello()
        receiveLoop(task)
        startTimers()
    }

    private func sendHello() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let hello: [String: Any] = [
            "type": "hello",
            "version": 2,
            "role": "iphone",
            "sessionId": sessionId,
            "token": token,
            "appVersion": version,
            "device": ProcessInfo.processInfo.hostName,
            "audio": [
                "sampleRate": targetRate,
                "channels": 1,
                "encoding": "pcm16",
            ],
        ]
        guard
            let data = try? JSONSerialization.data(withJSONObject: hello),
            let text = String(data: data, encoding: .utf8)
        else { return }
        socket?.send(.string(text)) { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in self?.handleTransportError(error) }
            }
        }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.socket === task else { return }
                switch result {
                case .failure(let error):
                    self.handleTransportError(error)
                case .success(let message):
                    if case .string(let text) = message {
                        self.handleControl(text)
                    }
                    if self.socket === task {
                        self.receiveLoop(task)
                    }
                }
            }
        }
    }

    private func handleControl(_ text: String) {
        guard
            let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = object["type"] as? String
        else { return }

        switch type {
        case "hello.ok":
            handshakeDone = true
            state = .streaming
            lastError = nil
            if let rate = object["sampleRate"] as? Double {
                sampleRate = rate
            }
        case "hello.error":
            let message = object["message"] as? String ?? "O Mac recusou a ligação."
            lastError = message
            userStopped = true
            stop()
            state = .failed(message)
        case "link.stats":
            if let buffer = object["bufferMs"] as? Double { serverBufferMs = buffer }
            if let loss = object["lossPercent"] as? Double { serverLossPercent = loss }
        case "pong":
            let now = ProcessInfo.processInfo.systemUptime
            if pingSentAt > 0 {
                rttMs = max(0, (now - pingSentAt) * 1000)
            }
        case "error":
            lastError = object["message"] as? String
        default:
            break
        }
    }

    private func handleTransportError(_ error: Error) {
        guard !userStopped else { return }
        if case .failed = state { return }
        lastError = error.localizedDescription
        state = .reconnecting
        handshakeDone = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !userStopped else { return }
        reconnectTask?.cancel()
        reconnectCount += 1
        let delay = min(5.0, 0.8 * Double(reconnectCount))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self, !self.userStopped else { return }
            self.openSocket()
        }
    }

    private func startTimers() {
        pingTimer?.invalidate()
        reportTimer?.invalidate()

        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isLive else { return }
                self.pingCounter += 1
                self.pingSentAt = ProcessInfo.processInfo.systemUptime
                let payload: [String: Any] = [
                    "type": "ping",
                    "id": self.pingCounter,
                    "sentAtMs": Int(self.pingSentAt * 1000),
                ]
                if let data = try? JSONSerialization.data(withJSONObject: payload),
                   let text = String(data: data, encoding: .utf8) {
                    self.socket?.send(.string(text)) { _ in }
                }
            }
        }

        reportTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isLive else { return }
                let payload: [String: Any] = [
                    "type": "link.report",
                    "rttMs": self.rttMs,
                    "packetsSent": self.packetsSent,
                    "droppedPackets": self.droppedPackets,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: payload),
                   let text = String(data: data, encoding: .utf8) {
                    self.socket?.send(.string(text)) { _ in }
                }
            }
        }
    }

    // MARK: - Formato binário (igual a shared/protocols/local-link.ts)

    /// Cabeçalho de 12 bytes little-endian: seq u32, ts u32, frames u16, flags u16.
    static func encodePacket(seq: UInt32, captureTsMs: UInt32, samples: [Int16]) -> Data {
        var data = Data(capacity: 12 + samples.count * 2)
        appendLittleEndian(seq, to: &data)
        appendLittleEndian(captureTsMs, to: &data)
        appendLittleEndian(UInt16(samples.count), to: &data)
        appendLittleEndian(UInt16(0), to: &data)
        for sample in samples {
            appendLittleEndian(UInt16(bitPattern: sample), to: &data)
        }
        return data
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

// MARK: - Conversão (fora do ator: corre no thread de áudio)

/// Resultado de um bloco captado, já em 16 bits mono.
struct CaptureChunk: Sendable {
    let samples: [Int16]
    let rms: Double
    let peak: Double
}

/// Converte o formato do microfone para Float32 mono e depois Int16.
/// Usado apenas pelo tap do `AVAudioEngine` (um thread de cada vez).
final class CapturePipeline: @unchecked Sendable {
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var ratio: Double = 1

    func configure(from input: AVAudioFormat, toRate rate: Double) throws {
        guard let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
            throw NSError(domain: "ClearClass", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Formato de captação inválido.",
            ])
        }
        guard let converter = AVAudioConverter(from: input, to: out) else {
            throw NSError(domain: "ClearClass", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Não foi possível converter o áudio do microfone.",
            ])
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        self.converter = converter
        self.outputFormat = out
        self.ratio = rate / input.sampleRate
    }

    func process(_ input: AVAudioPCMBuffer) -> CaptureChunk? {
        guard let converter, let outputFormat else { return nil }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }

        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let channel = output.floatChannelData?[0] else {
            return nil
        }

        let count = Int(output.frameLength)
        var samples = [Int16](repeating: 0, count: count)
        var sum = 0.0
        var peak = 0.0
        for index in 0..<count {
            let value = Double(channel[index])
            sum += value * value
            peak = max(peak, abs(value))
            let clamped = max(-1.0, min(1.0, value))
            samples[index] = Int16(clamped * 32767.0)
        }
        return CaptureChunk(samples: samples, rms: (sum / Double(max(1, count))).squareRoot(), peak: peak)
    }
}

/// Acumula amostras e entrega pacotes de 40 ms, com sequência e relógio.
@MainActor
final class Packetizer {
    private var pending: [Int16] = []
    private var seq: UInt32 = 0
    private let startedAt = ProcessInfo.processInfo.systemUptime

    func resetSequence() {
        seq = 0
        pending.removeAll(keepingCapacity: true)
    }

    func nextSequence() -> UInt32 {
        defer { seq &+= 1 }
        return seq
    }

    func timestampMs() -> UInt32 {
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        return UInt32(truncatingIfNeeded: Int(elapsed))
    }

    func append(_ samples: [Int16], frames: Int, emit: ([Int16]) -> Void) {
        pending.append(contentsOf: samples)
        while pending.count >= frames {
            let packet = Array(pending.prefix(frames))
            pending.removeFirst(frames)
            emit(packet)
        }
    }
}

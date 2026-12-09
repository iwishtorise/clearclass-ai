import AppKit
import AVFoundation
import Combine
import SwiftUI

@main
struct ClearClassMacApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var session = ClassSession()

    var body: some Scene {
        WindowGroup {
            MainView(session: session)
                .frame(minWidth: 680, minHeight: 560)
                .onAppear { lifecycle.session = session; session.launch() }
                .onDisappear { session.shutdown() }
        }
    }
}

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    weak var session: ClassSession?

    func applicationWillTerminate(_ notification: Notification) {
        session?.shutdown()
    }
}

@MainActor
final class ClassSession: ObservableObject {
    @Published var status = "A preparar o motor local…"
    @Published var phoneStatus = "À espera do iPhone"
    @Published var host = "—"
    @Published var port = 8891
    @Published var token = "—"
    @Published var partial = ""
    @Published var finals: [String] = []
    @Published var diagnostics: [String] = []
    @Published var source = "phone"
    @Published var isListening = false
    @Published var noiseOn = false
    @Published var noiseVolume = 0.18
    @Published var speechCount = 0
    @Published var signal = "—"

    private var bridge: Process?
    private var socket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var pendingSpeech: [String] = []
    private var speaking = false
    private var player: AVAudioPlayer?
    private let noise = NoiseOutput()
    private var launched = false
    private var connectionAttempts = 0

    func launch() {
        guard !launched else { return }
        launched = true
        let runtime = Bundle.main.resourceURL!.appendingPathComponent("runtime")
        let bun = runtime.appendingPathComponent("bun")
        let script = runtime.appendingPathComponent("engines/local-asr/bridge.ts")
        let model = runtime.appendingPathComponent("models/whisper-pt-pt/ggml-small-q5_1.bin")
        let vad = runtime.appendingPathComponent("models/whisper-pt-pt/ggml-silero-v5.1.2.bin")
        guard FileManager.default.isExecutableFile(atPath: bun.path),
              FileManager.default.fileExists(atPath: script.path),
              FileManager.default.fileExists(atPath: model.path) else {
            status = "Faltam ficheiros do motor local na app."
            return
        }
        let process = Process()
        process.executableURL = bun
        process.arguments = [script.path]
        process.currentDirectoryURL = runtime
        var environment = ProcessInfo.processInfo.environment
        environment["CLEARCLASS_ASR_PORT"] = "8890"
        environment["CLEARCLASS_PHONE_PORT"] = "8891"
        environment["CLEARCLASS_WHISPER_MODEL"] = model.path
        environment["CLEARCLASS_VAD_MODEL"] = vad.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in self?.log(line.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        do {
            try process.run()
            bridge = process
            status = "A ligar ao Whisper local…"
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                connect()
            }
        } catch {
            status = "Não foi possível iniciar o motor local."
            log("Falha ao iniciar Bun: \(error.localizedDescription)")
        }
    }

    func shutdown() {
        socket?.cancel(with: .goingAway, reason: nil)
        urlSession?.invalidateAndCancel()
        if bridge?.isRunning == true { bridge?.terminate() }
        player?.stop()
        noise.stop()
        launched = false
    }

    private func connect() {
        urlSession?.invalidateAndCancel()
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:8890")!)
        urlSession = session
        socket = task
        task.resume()
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.socket === task else { return }
                switch result {
                case .success(.string(let text)):
                    self.handle(text)
                    self.receive(task)
                case .success:
                    self.receive(task)
                case .failure(let error):
                    self.status = "A ligar ao motor local…"
                    self.log("WebSocket: \(error.localizedDescription)")
                    self.connectionAttempts += 1
                    if self.connectionAttempts <= 12 && self.launched {
                        try? await Task.sleep(for: .milliseconds(700))
                        self.connect()
                    } else {
                        self.status = "Não foi possível ligar ao motor local"
                    }
                }
            }
        }
    }

    private func send(_ command: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: command),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in self?.log("Envio: \(error.localizedDescription)") }
            }
        }
    }

    func start() {
        partial = ""
        finals = []
        speechCount = 0
        send(["cmd": "start", "source": source, "profile": "gain"])
        isListening = true
        status = "A iniciar a transcrição…"
        log("Início: fonte=\(source)")
    }

    func stop() {
        send(["cmd": "stop"])
        isListening = false
        status = "Parado"
        log("Transcrição parada")
    }

    func setNoise(_ enabled: Bool) {
        noiseOn = enabled
        enabled ? noise.start(volume: Float(noiseVolume)) : noise.stop()
    }

    func setNoiseVolume(_ value: Double) {
        noiseVolume = value
        noise.setVolume(Float(value))
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = event["event"] as? String else { return }
        switch kind {
        case "bridge":
            connectionAttempts = 0
            status = "Motor local pronto"
            send(["cmd": "phone.serve"])
        case "phone.server":
            if let value = event["host"] as? String { host = value }
            if let value = event["port"] as? Int { port = value }
            if let value = event["token"] as? String { token = value }
            log("Servidor do iPhone: \(host):\(port)")
        case "phone.status":
            let connected = event["connected"] as? Bool ?? false
            phoneStatus = connected ? "iPhone ligado" : "À espera do iPhone"
            log(phoneStatus)
        case "ready":
            status = "Whisper pronto para ouvir"
            log("VAD e Whisper prontos")
        case "status":
            if event["listening"] as? Bool == true { status = "A ouvir a aula" }
            if event["listening"] as? Bool == false {
                isListening = false
                status = "Transcrição parada"
            }
        case "signal":
            if let rms = event["rmsDbfs"] as? Double {
                signal = String(format: "%.0f dBFS", rms)
            }
        case "partial":
            partial = event["text"] as? String ?? ""
        case "final":
            let phrase = (event["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { return }
            partial = ""
            finals.insert(phrase, at: 0)
            if finals.count > 80 { finals.removeLast() }
            log("Whisper final: \(phrase)")
            pendingSpeech.append(phrase)
            if !speaking { Task { await speakNext() } }
        case "link":
            if let packets = event["packetsReceived"] as? Int {
                phoneStatus = "iPhone ligado · \(packets) pacotes"
            }
        case "error":
            let message = event["message"] as? String ?? "Erro desconhecido"
            status = message
            log("ERRO: \(message)")
        default:
            break
        }
    }

    private func speakNext() async {
        guard !speaking, !pendingSpeech.isEmpty else { return }
        speaking = true
        while !pendingSpeech.isEmpty {
            let phrase = pendingSpeech.removeFirst()
            noise.duck(true)
            do {
                let url = URL(string: "http://127.0.0.1:8890/tts/speak")!
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "text": phrase, "voiceId": "pt-PT-joana", "rate": 0.92
                ])
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw NSError(domain: "ClearClass", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "A síntese local não devolveu áudio."
                    ])
                }
                let speech = try AVAudioPlayer(data: data)
                speech.volume = 1
                speech.prepareToPlay()
                player = speech
                guard speech.play() else { throw NSError(domain: "ClearClass", code: 2) }
                log("Voz Joana: reprodução iniciada")
                while speech.isPlaying {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                speechCount += 1
                log("Voz Joana: reprodução terminada")
            } catch {
                log("ERRO TTS: \(error.localizedDescription)")
            }
            noise.duck(false)
        }
        speaking = false
    }

    private func log(_ message: String) {
        diagnostics.insert(message, at: 0)
        if diagnostics.count > 80 { diagnostics.removeLast() }
    }
}

final class NoiseOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var ready = false
    private var loop: AVAudioPCMBuffer?
    private var normalVolume: Float = 0.18

    func start(volume: Float) {
        normalVolume = volume
        if !ready {
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            buffer.frameLength = 44100
            for i in 0..<44100 {
                buffer.floatChannelData![0][i] = Float.random(in: -1...1) * 0.35
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            loop = buffer
            ready = true
        }
        player.volume = normalVolume
        do {
            if !engine.isRunning { try engine.start() }
            if !player.isPlaying {
                if let loop { player.scheduleBuffer(loop, at: nil, options: .loops) }
                player.play()
            }
        } catch { }
    }

    func setVolume(_ value: Float) {
        normalVolume = value
        if player.isPlaying { player.volume = value }
    }

    func duck(_ on: Bool) {
        if player.isPlaying { player.volume = on ? normalVolume * 0.08 : normalVolume }
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}

struct MainView: View {
    @ObservedObject var session: ClassSession

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading) {
                    Text("ClearClass").font(.largeTitle.bold())
                    Text("Transcrição e voz local em português de Portugal")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(session.status).font(.callout).foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 16) {
                GroupBox("Microfone") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Fonte", selection: $session.source) {
                            Text("iPhone por Wi-Fi").tag("phone")
                            Text("Mac").tag("mic")
                        }
                        .disabled(session.isListening)
                        Text(session.phoneStatus)
                        Text("Nível: \(session.signal)").font(.caption.monospacedDigit())
                        HStack {
                            Button(session.isListening ? "Parar" : "Começar a aula") {
                                session.isListening ? session.stop() : session.start()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox("Ligação do iPhone") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("IP do Mac: \(session.host)")
                        Text("Porta: \(session.port)")
                        Text("Código de ligação:")
                        Text(session.token)
                            .font(.system(.body, design: .monospaced).bold())
                            .textSelection(.enabled)
                        Text("Introduz estes dados na app do iPhone.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            GroupBox("Áudio nos auscultadores") {
                HStack {
                    Toggle("Ruído branco", isOn: Binding(
                        get: { session.noiseOn },
                        set: { session.setNoise($0) }
                    ))
                    Slider(value: Binding(
                        get: { session.noiseVolume },
                        set: { session.setNoiseVolume($0) }
                    ), in: 0...0.25)
                    Text("A voz Joana baixa o ruído enquanto fala.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox("Aula") {
                VStack(alignment: .leading) {
                    if !session.partial.isEmpty {
                        Text(session.partial).italic().foregroundStyle(.secondary)
                    }
                    if session.finals.isEmpty {
                        Text("As frases finais aparecem aqui e são ditas em voz alta.")
                            .foregroundStyle(.secondary)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(session.finals.enumerated()), id: \.offset) { _, phrase in
                                Text(phrase).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    Text("Frases faladas: \(session.speechCount)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            DisclosureGroup("Diagnóstico") {
                ScrollView {
                    ForEach(Array(session.diagnostics.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(height: 110)
            }
        }
        .padding(24)
    }
}

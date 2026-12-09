import SwiftUI
import AVFoundation
import Speech

@available(iOS 26.0, *)
@MainActor
final class SpeechAnalyzerSpike: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var listening = false
    @Published private(set) var support = "Ainda não verificado"
    @Published private(set) var report = "Sem resultados."

    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var analysisTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var startedAt: UInt64 = 0
    private var lines: [String] = []
    private var sessionWasActivated = false
    private var stopping = false
    private var tapInstalled = false
    private struct VolatileMeasurement {
        let at: UInt64
        let text: String
    }
    private struct SegmentMeasurement {
        let volatileAt: UInt64?
        let finalAt: UInt64
        let volatileText: String
        let finalText: String
        let volatiles: [VolatileMeasurement]
        var latency: Int? {
            guard let volatileAt, finalAt >= volatileAt else { return nil }
            return Int(finalAt - volatileAt)
        }
    }
    private var lastVolatileAt: UInt64?
    private var lastVolatileText = ""
    private var currentVolatiles: [VolatileMeasurement] = []
    private var segments: [SegmentMeasurement] = []

    init() {
        report = UserDefaults.standard.string(forKey: "speechSpikeReport") ?? "Sem resultados."
    }

    func start() {
        guard !running && !stopping else { return }
        running = true; lines = []; segments = []; currentVolatiles = []; lastVolatileAt = nil; lastVolatileText = ""; startedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        report = "A preparar SpeechAnalyzer…"
        analysisTask = Task { [weak self] in await self?.run() }
    }

    func stop() {
        guard listening && !stopping else { return }
        listening = false
        stopping = true
        engine?.stop()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        continuation?.finish(); continuation = nil
        report = report + "\n\nA finalizar…"
        Task { @MainActor [weak self] in await self?.finishAnalysis() }
    }

    func copyReport() {
        #if canImport(UIKit)
        UIPasteboard.general.string = report
        #endif
    }

    private func run() async {
        do {
            let locale = Locale(identifier: "pt-PT")
            let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil
            support = supported ? "pt-PT suportado" : "pt-PT não suportado"
            guard supported, SpeechTranscriber.isAvailable else { throw SpikeError.unsupportedLocale }
            let session = AVAudioSession.sharedInstance()
            if session.recordPermission == .undetermined {
                let granted = await withCheckedContinuation { continuation in
                    session.requestRecordPermission { continuation.resume(returning: $0) }
                }
                guard granted else { throw SpikeError.microphoneDenied }
            }
            guard session.recordPermission == .granted else { throw SpikeError.microphoneDenied }
            let speechPermission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            append("SPEECH_PERMISSION \(speechPermission.rawValue)")
            guard speechPermission == .authorized else { throw SpikeError.speechDenied }

            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            self.transcriber = transcriber
            let assetStatus = await AssetInventory.status(forModules: [transcriber])
            append("MODEL_STATUS \(assetStatus)")
            if assetStatus != .installed {
                guard assetStatus != .unsupported else { throw SpikeError.unsupportedLocale }
                append("A aguardar instalação do modelo pt-PT…")
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
                let installed = await AssetInventory.status(forModules: [transcriber])
                append("MODEL_STATUS \(installed)")
                guard installed == .installed else { throw SpikeError.modelNotInstalled }
            }
            let (stream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.continuation = inputContinuation
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
            sessionWasActivated = true
            let engine = AVAudioEngine(); self.engine = engine
            let input = engine.inputNode; let format = input.outputFormat(forBus: 0)
            append("INPUT_FORMAT rate=\(format.sampleRate) channels=\(format.channelCount) common=\(format.commonFormat.rawValue) interleaved=\(format.isInterleaved)")
            guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else { throw SpikeError.invalidInputFormat }
            guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
                  analyzerFormat.sampleRate > 0, analyzerFormat.channelCount > 0,
                  let bridge = SpikeAudioBridge(input: format, output: analyzerFormat, continuation: inputContinuation)
            else { throw SpikeError.invalidInputFormat }
            append("ANALYZER_FORMAT \(analyzerFormat)")
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            append("ANALYZER_PREPARED")
            resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
                        let latency = now - (self?.startedAt ?? now)
                        let text = String(result.text.characters)
                        await MainActor.run { self?.recordResult(text: text, isFinal: result.isFinal, now: now, latency: latency) }
                    }
                } catch { await MainActor.run { self?.append("RESULT_ERROR \(error)") } }
            }
            try await analyzer.start(inputSequence: stream)
            append("ANALYZER_STARTED")
            guard !stopping else { return }
            input.installTap(onBus: 0, bufferSize: 2048, format: format, block: bridge.receive)
            tapInstalled = true
            append("INPUT_TAP_INSTALLED")
            try engine.start()
            listening = true
            append("A ouvir")
            append("AUDIO_ENGINE_STARTED")
        } catch is CancellationError {
        } catch {
            append("ERROR \(error)")
            engine?.stop()
            if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
            continuation?.finish()
            await analyzer?.cancelAndFinishNow()
            engine = nil; analyzer = nil; transcriber = nil; continuation = nil
            if sessionWasActivated { try? AVAudioSession.sharedInstance().setActive(false); sessionWasActivated = false }
            running = false; stopping = false; listening = false
        }
    }

    private func finishAnalysis() async {
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() }
        catch { append("FINALIZE_ERROR \(error)") }
        try? await Task.sleep(for: .milliseconds(350))
        analysisTask?.cancel(); resultsTask?.cancel(); analysisTask = nil; resultsTask = nil
        analyzer = nil; transcriber = nil; engine = nil
        if sessionWasActivated { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation); sessionWasActivated = false }
        running = false
        stopping = false
        if lines.isEmpty { report = "SpeechAnalyzer/SpeechTranscriber\n\(support)\n\nSem resultados." }
    }

    private func append(_ line: String) {
        lines.append(line); refreshReport()
        UserDefaults.standard.set(report, forKey: "speechSpikeReport")
        print("SPEECH_SPIKE \(line)")
    }
    private func recordResult(text: String, isFinal: Bool, now: UInt64, latency: UInt64) {
        append("RESULT volatile=\(!isFinal) isFinal=\(isFinal) latency=\(latency)ms text=\(text)")
        if isFinal {
            segments.append(SegmentMeasurement(volatileAt: lastVolatileAt, finalAt: now, volatileText: lastVolatileText, finalText: text, volatiles: currentVolatiles))
            lastVolatileAt = nil; lastVolatileText = ""
            currentVolatiles = []
            refreshReport()
            UserDefaults.standard.set(report, forKey: "speechSpikeReport")
        } else {
            lastVolatileAt = now; lastVolatileText = text
            currentVolatiles.append(VolatileMeasurement(at: now, text: text))
        }
    }
    private func refreshReport() {
        var output = ["SpeechAnalyzer/SpeechTranscriber", support, "", "SEGMENTS"]
        for (index, segment) in segments.enumerated() {
            let volatileAt = segment.volatileAt.map(String.init) ?? "unavailable"
            let latency = segment.latency.map(String.init) ?? "unavailable"
            output.append("#\(index + 1) lastVolatile=\(volatileAt) final=\(segment.finalAt) latency=\(latency)ms volatile=\(segment.volatileText) finalText=\(segment.finalText)")
        }
        let values = segments.compactMap(\.latency).sorted()
        if values.isEmpty { output.append("metrics: unavailable sampleCount=0") }
        else {
            let percentile: (Double) -> Int = { p in values[min(values.count - 1, max(0, Int(ceil(Double(values.count) * p)) - 1))] }
            output.append("mean=\(values.reduce(0, +) / values.count)ms p50=\(percentile(0.50))ms p95=\(percentile(0.95))ms max=\(values.last!)ms sampleCount=\(values.count)")
        }
        output.append(contentsOf: ["", "VOLATILE STABILITY"])
        for (index, segment) in segments.enumerated() {
            output.append("segment #\(index + 1) volatileCount=\(segment.volatiles.count)")
            for threshold in [150, 250, 400, 600, 800] {
                let result = stability(for: segment, threshold: threshold)
                output.append("threshold=\(threshold)ms sent=\(result.sent.joined(separator: " ")) retained=\(result.retained)% revised=\(result.revised.joined(separator: " ")) estimatedSend=\(result.estimatedSend)ms")
            }
        }
        output.append(contentsOf: ["", "EVENTS"] + lines)
        report = output.joined(separator: "\n")
    }
    private func stability(for segment: SegmentMeasurement, threshold: Int) -> (sent: [String], retained: Int, revised: [String], estimatedSend: Int) {
        let finalTokens = tokenize(segment.finalText)
        var sentPositions = Set<Int>()
        var sent: [String] = []
        var revised: [String] = []
        var earliestSend: UInt64?
        for (index, volatile) in segment.volatiles.enumerated() {
            let tokens = tokenize(volatile.text)
            var endAt = segment.finalAt
            if index + 1 < segment.volatiles.count {
                for later in segment.volatiles[(index + 1)...] {
                    let laterTokens = tokenize(later.text)
                    let changed = tokens.indices.contains { position in
                        position >= laterTokens.count || laterTokens[position] != tokens[position]
                    }
                    if changed {
                        endAt = later.at
                        break
                    }
                }
            }
            guard endAt >= volatile.at, endAt - volatile.at >= UInt64(threshold) else { continue }
            for position in tokens.indices where !sentPositions.contains(position) {
                sentPositions.insert(position)
                earliestSend = min(earliestSend ?? volatile.at, volatile.at)
                let token = tokens[position]
                sent.append(token)
                if position >= finalTokens.count || finalTokens[position] != token { revised.append(token) }
            }
        }
        let retained = sent.isEmpty ? 0 : Int((Double(sent.count - revised.count) / Double(sent.count) * 100.0).rounded())
        let estimated = earliestSend.map { Int($0 >= segment.volatiles.first?.at ?? $0 ? $0 - (segment.volatiles.first?.at ?? $0) : 0) + threshold } ?? threshold
        return (sent, retained, revised, estimated)
    }
    private func tokenize(_ text: String) -> [String] {
        text.split { $0 == " " || $0 == "\n" || $0 == "\t" }.map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() }.filter { !$0.isEmpty }
    }
    private enum SpikeError: Error { case unsupportedLocale, microphoneDenied, speechDenied, invalidInputFormat, modelNotInstalled }
}

/// Owns conversion on the audio callback thread, without touching SwiftUI state.
@available(iOS 26.0, *)
private final class SpikeAudioBridge: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let lock = NSLock()
    private var frames: Int64 = 0

    init?(input: AVAudioFormat, output: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
        self.continuation = continuation
    }

    func receive(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard buffer.frameLength > 0, buffer.format == converter.inputFormat else { return }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * converter.outputFormat.sampleRate / buffer.format.sampleRate)) + 256
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            guard !supplied else { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, converted.frameLength > 0 else {
            print("SPEECH_SPIKE BUFFER_CONVERSION_FAILED \(String(describing: error))")
            return
        }
        if frames == 0 { print("SPEECH_SPIKE FIRST_CONVERTED_BUFFER \(converted.format)") }
        let start = CMTime(value: frames, timescale: CMTimeScale(converter.outputFormat.sampleRate))
        frames += Int64(converted.frameLength)
        continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: start))
    }
}

@available(iOS 26.0, *)
struct SpeechAnalyzerSpikePanel: View {
    @StateObject private var spike = SpeechAnalyzerSpike()
    var body: some View {
        Section("Spike SpeechAnalyzer — isolado") {
            Text(spike.support).font(.caption)
            Button(spike.running ? "Spike em execução…" : "Executar SpeechAnalyzer") { spike.start() }.disabled(spike.running)
            Button("Parar spike") { spike.stop() }.disabled(!spike.listening)
            if spike.report != "Sem resultados." { Text(spike.report).font(.system(.caption, design: .monospaced)).textSelection(.enabled); Button("Copiar resultados do spike") { spike.copyReport() } }
            Text("Não usa SFSpeechRecognizer, Joana, aggregator ou NoiseGenerator.").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

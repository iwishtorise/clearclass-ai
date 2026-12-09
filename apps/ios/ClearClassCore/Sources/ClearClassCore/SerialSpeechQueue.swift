import AVFoundation
import Combine

private func speechMonotonicMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

public struct DiagnosticUtteranceResult: Identifiable {
    public let id: UUID
    public let number: Int
    public let enqueue: UInt64?
    public let dequeue: UInt64?
    public let speakBegin: UInt64?
    public let speakReturn: UInt64?
    public let started: UInt64?
    public let firstRange: UInt64?
    public let finished: UInt64?
    public let cancelled: Bool
    public var enqueueToDequeue: Int? { delta(enqueue, dequeue) }
    public var dequeueToSpeak: Int? { delta(dequeue, speakBegin) }
    public var speakToStart: Int? { delta(speakReturn ?? speakBegin, started) }
    public var startToFirstRange: Int? { delta(started, firstRange) }
    public var enqueueToFirstRange: Int? { delta(enqueue, firstRange) }
    public var missingTimestamps: [String] {
        var result: [String] = []
        if enqueue == nil { result.append("enqueue") }
        if dequeue == nil { result.append("dequeue") }
        if speakBegin == nil { result.append("speakBegin") }
        if speakReturn == nil { result.append("speakReturn") }
        if started == nil && !cancelled { result.append("TTS_STARTED") }
        if firstRange == nil && !cancelled { result.append("firstRange") }
        if finished == nil { result.append(cancelled ? "TTS_CANCELLED" : "TTS_COMPLETED") }
        return result
    }
    private func delta(_ a: UInt64?, _ b: UInt64?) -> Int? {
        guard let a, let b else { return nil }
        return Int(b >= a ? b - a : 0)
    }
}

@MainActor
public final class SerialSpeechQueue: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    public weak var diagnosticsRecorder: PipelineDiagnosticsRecorder?
    public weak var noiseGenerator: NoiseGenerator?
    public enum State { case pending, speaking, completed, cancelled }
    private struct Item {
        let id: UUID
        var text: String
        var firstVolatileAt: Date?
        let queued = Date()
        var state: State = .pending
        var enqueueMono: UInt64 = speechMonotonicMs()
        var dequeueMono: UInt64?
        var speakBeginMono: UInt64?
        var speakReturnMono: UInt64?
        var didStartMono: UInt64?
        var firstRangeMono: UInt64?
    }
    private let synthesizer = AVSpeechSynthesizer()
    private var cachedVoice: AVSpeechSynthesisVoice?
    private var pending: [Item] = []
    private var knownIDs = Set<UUID>()
    public let maxDepth = 64
    @Published public private(set) var queueDepth = 0
    @Published public private(set) var lastQueueDelayMs = 0
    private var active: Item?
    @Published public private(set) var message = "Voz PT-PT pronta"
    @Published public private(set) var diagnosticBenchmarkRunning = false
    @Published public private(set) var diagnosticBenchmarkComplete = false
    @Published public private(set) var diagnosticResults: [DiagnosticUtteranceResult] = []
    @Published public private(set) var diagnosticASRContext = ""
    private var diagnosticIDs = Set<UUID>()
    private var diagnosticRemaining = 0
    private var diagnosticTask: Task<Void, Never>?
    private var diagnosticNextNumber = 0
    private var diagnosticNumbers: [UUID: Int] = [:]
    public override init() { super.init(); synthesizer.delegate = self }
    public var pendingItemCount: Int { pending.count }
    public var activeText: String { active?.text ?? "" }
    public var synthesizerIsSpeaking: Bool { synthesizer.isSpeaking }
    public var synthesizerIsPaused: Bool { synthesizer.isPaused }
    public var hasActiveUtterance: Bool { active != nil }
    public func enqueue(_ text: String, id: UUID = UUID(), firstVolatileAt: Date? = nil) {
        guard !text.isEmpty else { return }
        guard knownIDs.insert(id).inserted else {
            print("\(Date().timeIntervalSince1970) DUPLICATE_SUPPRESSED id=\(id)")
            return
        }
        // Only pending speech can be extended. Preserve its oldest timestamp
        // and every word, and never merge across sentence boundaries.
        if firstVolatileAt != nil, let last = pending.last,
           last.firstVolatileAt != nil,
           !last.text.hasSuffix("."), !last.text.hasSuffix("!"), !last.text.hasSuffix("?"),
           last.text.split(whereSeparator: { $0.isWhitespace }).count + text.split(whereSeparator: { $0.isWhitespace }).count <= 7 {
            pending[pending.count - 1].text += " " + text
            pending[pending.count - 1].firstVolatileAt = min(last.firstVolatileAt!, firstVolatileAt!)
            print("\(Date().timeIntervalSince1970) TTS_PENDING_EXTENDED id=\(last.id) source=\(id) text=\(pending[pending.count - 1].text.debugDescription)")
            return
        }
        let item = Item(id: id, text: text, firstVolatileAt: firstVolatileAt)
        pending.append(item)
        diagnosticsRecorder?.recordQueue(.enqueue, chunkID: item.id, snapshot: diagnosticSnapshot())
        if let number = diagnosticNumbers[item.id] { updateDiagnostic(item, number: number, enqueue: item.enqueueMono) }
        queueDepth = pending.count + (active == nil ? 0 : 1)
        print("\(Date().timeIntervalSince1970) QUEUE_ENQUEUE id=\(item.id) mono_ms=\(item.enqueueMono) activeChunkID=\(active?.id.uuidString ?? "none") pendingChunkIDs=\(pending.map { $0.id.uuidString }.joined(separator: ",")) queueDepth=\(queueDepth)")
        print("\(Date().timeIntervalSince1970) TTS_ENQUEUED id=\(item.id) depth=\(queueDepth)")
        advance()
    }
    private func advance() {
        guard active == nil, !pending.isEmpty else { return }
        if cachedVoice == nil { cachedVoice = Self.pickJoanaVoice() }
        guard let voice = cachedVoice else {
            message = "Voz PT-PT indisponível; segmentos aguardam reprodução"
            return
        }
        active = pending.removeFirst()
        active!.dequeueMono = speechMonotonicMs()
        diagnosticsRecorder?.recordQueue(.dequeue, chunkID: active!.id, snapshot: diagnosticSnapshot())
        if let number = diagnosticNumbers[active!.id] { updateDiagnostic(active!, number: number, dequeue: active!.dequeueMono) }
        let utterance = AVSpeechUtterance(string: active!.text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        active!.speakBeginMono = speechMonotonicMs()
        diagnosticsRecorder?.recordQueue(.speakCallBegin, chunkID: active!.id, snapshot: diagnosticSnapshot())
        if let number = diagnosticNumbers[active!.id] { updateDiagnostic(active!, number: number, speakBegin: active!.speakBeginMono) }
        printAudioSnapshot(id: active!.id, phase: "SPEAK_CALL_BEGIN", voice: voice, utterance: utterance)
        synthesizer.speak(utterance)
        active!.speakReturnMono = speechMonotonicMs()
        diagnosticsRecorder?.recordQueue(.speakCallReturn, chunkID: active!.id, snapshot: diagnosticSnapshot())
        if let number = diagnosticNumbers[active!.id] { updateDiagnostic(active!, number: number, speakReturn: active!.speakReturnMono) }
        print("\(Date().timeIntervalSince1970) SPEAK_CALL_RETURN id=\(active!.id) mono_ms=\(active!.speakReturnMono!) dequeue_to_speak_ms=\(active!.speakBeginMono! - active!.dequeueMono!)")
    }
    public func cancel() {
        diagnosticTask?.cancel(); diagnosticTask = nil; diagnosticBenchmarkRunning = false; diagnosticIDs.removeAll(); diagnosticNumbers.removeAll()
        for item in pending { print("\(Date().timeIntervalSince1970) TTS_CANCELLED id=\(item.id) reason=user") }
        pending.removeAll()
        // The active utterance has already been delivered to AVSpeechSynthesizer
        // and must finish intact. Only pending, not-yet-started items are
        // cancelled here.
    }
    public func startDiagnosticBenchmark() {
        guard !diagnosticBenchmarkRunning, active == nil, pending.isEmpty else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do { try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers]); try session.setActive(true) }
        catch { print("\(Date().timeIntervalSince1970) TTS_BENCHMARK_AUDIO_ERROR error=\(error.localizedDescription)"); return }
        #endif
        diagnosticBenchmarkRunning = true; diagnosticBenchmarkComplete = false; diagnosticASRContext = ""; diagnosticResults.removeAll(); diagnosticNextNumber = 0; diagnosticNumbers.removeAll(); diagnosticRemaining = 10
        diagnosticTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500)); guard !Task.isCancelled else { return }; self.enqueueDiagnosticUtterance()
        }
        print("\(Date().timeIntervalSince1970) TTS_BENCHMARK_BEGIN count=10")
    }
    public func clearDiagnosticResults() {
        guard !diagnosticBenchmarkRunning else { return }
        diagnosticResults.removeAll(); diagnosticBenchmarkComplete = false; diagnosticNumbers.removeAll(); diagnosticNextNumber = 0
    }
    public func setDiagnosticASRContext(_ context: String) { diagnosticASRContext = context }
    private func enqueueDiagnosticUtterance() { guard diagnosticBenchmarkRunning, diagnosticRemaining > 0 else { return }; let id = UUID(); diagnosticNextNumber += 1; diagnosticNumbers[id] = diagnosticNextNumber; diagnosticIDs.insert(id); diagnosticRemaining -= 1; enqueue("Este é um teste de latência da voz Joana.", id: id) }
    private func finishDiagnosticIfNeeded(_ id: UUID) {
        guard diagnosticIDs.contains(id) else { return }; diagnosticIDs.remove(id)
        if diagnosticRemaining > 0 { diagnosticTask = Task { @MainActor in try? await Task.sleep(for: .milliseconds(500)); guard !Task.isCancelled else { return }; self.enqueueDiagnosticUtterance() } }
        else { diagnosticBenchmarkRunning = false; diagnosticBenchmarkComplete = true; print("\(Date().timeIntervalSince1970) TTS_BENCHMARK_END") }
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard var item = self.active else { return }
            item.state = .speaking; item.didStartMono = speechMonotonicMs(); self.active = item
            if let first = item.firstVolatileAt {
                print("\(Date().timeIntervalSince1970) TTS_TEXT_AGE id=\(item.id) oldest_volatile=\(first.timeIntervalSince1970) age_ms=\(Int(Date().timeIntervalSince(first) * 1000)) words=\(item.text.split(whereSeparator: { $0.isWhitespace }).count) pending=\(self.pending.count)")
            }
            self.noiseGenerator?.setDucked(true)
            self.diagnosticsRecorder?.recordQueue(.started, chunkID: item.id, snapshot: self.diagnosticSnapshot())
            if let number = self.diagnosticNumbers[item.id] { self.updateDiagnostic(item, number: number, started: item.didStartMono) }
            self.lastQueueDelayMs = Int(Date().timeIntervalSince(item.queued) * 1000)
            self.message = "A reproduzir • espera \(self.lastQueueDelayMs) ms • fila \(self.queueDepth)"
            print("\(Date().timeIntervalSince1970) TTS_STARTED id=\(item.id) mono_ms=\(item.didStartMono!) queue_delay_ms=\(self.lastQueueDelayMs) speak_to_start_ms=\(item.didStartMono! - (item.speakReturnMono ?? item.speakBeginMono!)) isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
        }
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard var item = self.active else { return }
            let now = speechMonotonicMs()
            let first = item.firstRangeMono == nil
            if first { item.firstRangeMono = now; self.active = item; if let number = self.diagnosticNumbers[item.id] { self.updateDiagnostic(item, number: number, firstRange: now) } }
            if first { self.diagnosticsRecorder?.recordQueue(.firstWillSpeakRange, chunkID: item.id, snapshot: self.diagnosticSnapshot(), now: now) }
            print("\(Date().timeIntervalSince1970) TTS_WILL_SPEAK_RANGE id=\(item.id) mono_ms=\(now) location=\(characterRange.location) length=\(characterRange.length) first=\(first) start_to_range_ms=\(item.didStartMono.map { now - $0 } ?? 0) isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
        }
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(cancelled: false) }
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(cancelled: true) }
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        print("\(Date().timeIntervalSince1970) TTS_PAUSED isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
    }
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        print("\(Date().timeIntervalSince1970) TTS_CONTINUED isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
    }
    public func diagnosticState(_ label: String) {
        print("\(Date().timeIntervalSince1970) TTS_STATE label=\(label) isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
    }
    private func printAudioSnapshot(id: UUID, phase: String, voice: AVSpeechSynthesisVoice, utterance: AVSpeechUtterance) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let routeIn = session.currentRoute.inputs.map(\.portName).joined(separator: ",")
        let routeOut = session.currentRoute.outputs.map(\.portName).joined(separator: ",")
        print("\(Date().timeIntervalSince1970) \(phase) id=\(id) mono_ms=\(speechMonotonicMs()) category=\(session.category.rawValue) mode=\(session.mode.rawValue) options=\(session.categoryOptions.rawValue) sample_rate=\(session.sampleRate) io_buffer=\(session.ioBufferDuration) input=\(routeIn) output=\(routeOut) volume=\(session.outputVolume) secondary_silence=\(session.secondaryAudioShouldBeSilencedHint) voice_id=\(voice.identifier) voice_lang=\(voice.language) rate=\(utterance.rate) pitch=\(utterance.pitchMultiplier) volume=\(utterance.volume) isSpeaking=\(synthesizer.isSpeaking) isPaused=\(synthesizer.isPaused)")
        #else
        print("\(Date().timeIntervalSince1970) \(phase) id=\(id) mono_ms=\(speechMonotonicMs()) voice_id=\(voice.identifier) voice_lang=\(voice.language) rate=\(utterance.rate) pitch=\(utterance.pitchMultiplier) volume=\(utterance.volume)")
        #endif
    }
    private func finish(cancelled: Bool) {
        guard var item = active else { return }
        item.state = cancelled ? .cancelled : .completed
        print("\(Date().timeIntervalSince1970) \(cancelled ? "TTS_CANCELLED" : "TTS_COMPLETED") id=\(item.id)")
        diagnosticsRecorder?.recordQueue(cancelled ? .cancelled : .completed, chunkID: item.id, snapshot: diagnosticSnapshot())
        if let number = diagnosticNumbers[item.id] { updateDiagnostic(item, number: number, finished: speechMonotonicMs(), cancelled: cancelled) }
        let finishedID = item.id
        active = nil
        queueDepth = pending.count
        if pending.isEmpty { noiseGenerator?.setDucked(false) }
        finishDiagnosticIfNeeded(finishedID)
        advance()
    }

    private func updateDiagnostic(_ item: Item, number: Int, enqueue: UInt64? = nil, dequeue: UInt64? = nil, speakBegin: UInt64? = nil, speakReturn: UInt64? = nil, started: UInt64? = nil, firstRange: UInt64? = nil, finished: UInt64? = nil, cancelled: Bool? = nil) {
        let old = diagnosticResults.first(where: { $0.id == item.id })
        let result = DiagnosticUtteranceResult(id: item.id, number: number,
            enqueue: enqueue ?? old?.enqueue ?? item.enqueueMono,
            dequeue: dequeue ?? old?.dequeue ?? item.dequeueMono,
            speakBegin: speakBegin ?? old?.speakBegin ?? item.speakBeginMono,
            speakReturn: speakReturn ?? old?.speakReturn ?? item.speakReturnMono,
            started: started ?? old?.started ?? item.didStartMono,
            firstRange: firstRange ?? old?.firstRange ?? item.firstRangeMono,
            finished: finished ?? old?.finished,
            cancelled: cancelled ?? old?.cancelled ?? false)
        diagnosticResults.removeAll { $0.id == item.id }
        diagnosticResults.append(result)
        diagnosticResults.sort { $0.number < $1.number }
    }

    private func diagnosticSnapshot() -> PipelineDiagnosticsRecorder.QueueSnapshot {
        PipelineDiagnosticsRecorder.QueueSnapshot(activeChunkID: active?.id, pendingChunkIDs: pending.map(\.id), queueDepth: queueDepth, isSpeaking: synthesizer.isSpeaking, isPaused: synthesizer.isPaused)
    }

    private static func pickJoanaVoice() -> AVSpeechSynthesisVoice? {
        let portuguese = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "pt-PT" }
        return portuguese.first { $0.name.localizedCaseInsensitiveContains("Joana") }
            ?? portuguese.first { $0.gender == .female }
            ?? portuguese.first
            ?? AVSpeechSynthesisVoice(language: "pt-PT")
    }
}

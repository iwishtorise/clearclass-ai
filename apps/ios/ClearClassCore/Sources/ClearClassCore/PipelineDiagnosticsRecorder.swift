import Foundation

private func pipelineMonotonicNow() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

/// Passive event store for a single real ASR → TTS session.
/// It contains no pipeline decisions and is safe to leave disabled.
public final class PipelineDiagnosticsRecorder {
    public struct QueueSnapshot: Sendable, Equatable {
        public let activeChunkID: UUID?
        public let pendingChunkIDs: [UUID]
        public let queueDepth: Int
        public let isSpeaking: Bool
        public let isPaused: Bool
        public init(activeChunkID: UUID?, pendingChunkIDs: [UUID], queueDepth: Int, isSpeaking: Bool, isPaused: Bool) { self.activeChunkID = activeChunkID; self.pendingChunkIDs = pendingChunkIDs; self.queueDepth = queueDepth; self.isSpeaking = isSpeaking; self.isPaused = isPaused }
    }
    public struct Origin: Sendable, Equatable {
        public let passID: UUID?
        public let utteranceID: UUID?
        public let asrSequence: Int?
        public let committedAt: UInt64?
        public let firstRecognitionAt: UInt64?
        public let tokenRange: Range<Int>?
        public let text: String
        public init(passID: UUID?, utteranceID: UUID? = nil, asrSequence: Int?, committedAt: UInt64?, firstRecognitionAt: UInt64?, tokenRange: Range<Int>?, text: String) { self.passID = passID; self.utteranceID = utteranceID; self.asrSequence = asrSequence; self.committedAt = committedAt; self.firstRecognitionAt = firstRecognitionAt; self.tokenRange = tokenRange; self.text = text }
    }
    public struct Event: Identifiable, Sendable {
        public let id = UUID()
        public let timestamp: UInt64
        public let kind: Kind
        public let sessionID: UUID
        public let passID: UUID?
        public let utteranceID: UUID?
        public let chunkID: UUID?
        public let sequence: Int?
        public let text: String?
        public let stablePrefix: String?
        public let committedText: String?
        public let uncommittedSuffix: String?
        public let bufferBefore: String?
        public let bufferAfter: String?
        public let flushReason: String?
        public let queueSnapshot: QueueSnapshot?
        public let origins: [Origin]
        public let firstPendingAt: UInt64?
        public let maxTailDeadline: UInt64?
        public let deliveredFrontier: String?
        public let rejectedText: String?
        public let rejectionReason: String?
        public let committedSuffix: String?

        public enum Kind: String, Sendable {
            case sessionStarted, sessionEnded, asrUpdate
            case aggregatorReceived, chunkCreated
            case enqueue, dequeue, speakCallBegin, speakCallReturn
            case started, firstWillSpeakRange, completed, cancelled
        }
    }

    public private(set) var sessionID = UUID()
    public private(set) var startedAt: UInt64?
    public private(set) var endedAt: UInt64?
    public private(set) var events: [Event] = []
    public private(set) var isRecording = false
    private var asrSequence = 0
    private var knownChunks = Set<UUID>()

    public init() {}

    public func begin(now: UInt64 = PipelineDiagnosticsRecorder.now()) {
        sessionID = UUID(); startedAt = now; endedAt = nil; isRecording = true; events.removeAll(); asrSequence = 0; knownChunks.removeAll()
        append(.sessionStarted, timestamp: now)
    }

    public func end(now: UInt64 = PipelineDiagnosticsRecorder.now()) {
        endedAt = now; isRecording = false
        append(.sessionEnded, timestamp: now)
    }

    @discardableResult
    public func recordASR(passID: UUID, utteranceID: UUID? = nil, recognizedText: String, stablePrefix: String, committedText: String, uncommittedSuffix: String, deliveredFrontier: String? = nil, rejectedText: String? = nil, rejectionReason: String? = nil, now: UInt64 = PipelineDiagnosticsRecorder.now()) -> Int {
        asrSequence += 1
        append(.asrUpdate, timestamp: now, passID: passID, utteranceID: utteranceID, sequence: asrSequence, text: recognizedText, stablePrefix: stablePrefix, committedText: committedText, uncommittedSuffix: uncommittedSuffix, deliveredFrontier: deliveredFrontier, rejectedText: rejectedText, rejectionReason: rejectionReason)
        return asrSequence
    }

    public func updateASRAggregator(sequence: Int, committedSuffix: String, before: String, after: String) {
        guard let index = events.lastIndex(where: { $0.kind == .asrUpdate && $0.sequence == sequence }) else { return }
        let old = events[index]
        events[index] = Event(timestamp: old.timestamp, kind: old.kind, sessionID: old.sessionID, passID: old.passID, utteranceID: old.utteranceID, chunkID: old.chunkID, sequence: old.sequence, text: old.text, stablePrefix: old.stablePrefix, committedText: old.committedText, uncommittedSuffix: old.uncommittedSuffix, bufferBefore: before, bufferAfter: after, flushReason: old.flushReason, queueSnapshot: old.queueSnapshot, origins: old.origins, firstPendingAt: old.firstPendingAt, maxTailDeadline: old.maxTailDeadline, deliveredFrontier: old.deliveredFrontier, rejectedText: old.rejectedText, rejectionReason: old.rejectionReason, committedSuffix: committedSuffix)
    }

    public func recordAggregator(passID: UUID?, text: String, before: String, after: String, origins: [Origin] = [], firstPendingAt: UInt64? = nil, maxTailDeadline: UInt64? = nil, flushReason: String? = nil, now: UInt64 = PipelineDiagnosticsRecorder.now()) {
        append(.aggregatorReceived, timestamp: now, passID: passID, text: text, bufferBefore: before, bufferAfter: after, flushReason: flushReason, origins: origins, firstPendingAt: firstPendingAt, maxTailDeadline: maxTailDeadline)
    }

    public func recordChunk(_ chunkID: UUID, text: String, reason: String, passID: UUID? = nil, origins: [Origin] = [], now: UInt64 = PipelineDiagnosticsRecorder.now()) {
        knownChunks.insert(chunkID)
        append(.chunkCreated, timestamp: now, passID: passID, chunkID: chunkID, text: text, flushReason: reason, origins: origins)
    }

    public func recordQueue(_ kind: Event.Kind, chunkID: UUID, snapshot: QueueSnapshot? = nil, now: UInt64 = PipelineDiagnosticsRecorder.now()) {
        guard knownChunks.contains(chunkID) else { return }
        append(kind, timestamp: now, chunkID: chunkID, queueSnapshot: snapshot)
    }

    public func reset() {
        sessionID = UUID(); startedAt = nil; endedAt = nil; isRecording = false; events.removeAll(); asrSequence = 0; knownChunks.removeAll()
    }

    public var reportText: String { buildReport() }

    private func buildReport() -> String {
        let chunks = events.filter { $0.kind == .chunkCreated }
        let asr = events.filter { $0.kind == .asrUpdate }
        let started = events.filter { $0.kind == .started }
        let completed = events.filter { $0.kind == .completed }
        let cancelled = events.filter { $0.kind == .cancelled }
        let duration = startedAt.flatMap { (endedAt ?? Self.now()) >= $0 ? (endedAt ?? Self.now()) - $0 : 0 } ?? 0
        let chunkWords = chunks.compactMap { $0.text?.split(whereSeparator: { $0.isWhitespace }).count }.reduce(0, +)
        let startedWords = started.compactMap { event in chunks.first(where: { $0.chunkID == event.chunkID })?.text?.split(whereSeparator: { $0.isWhitespace }).count }.reduce(0, +)
        let completedWords = completed.compactMap { event in chunks.first(where: { $0.chunkID == event.chunkID })?.text?.split(whereSeparator: { $0.isWhitespace }).count }.reduce(0, +)
        let passCount = Set(asr.compactMap { $0.passID }).count
        let rows = chunks.map { analyzeChunk($0) }
        let asrToChunk = rows.compactMap { $0.asrToChunk }; let chunkToStart = rows.compactMap { $0.chunkToStart }; let asrToStart = rows.compactMap { $0.asrToStart }; let queueWait = rows.compactMap { $0.queueWait }; let synthStart = rows.compactMap { $0.synthStart }
        var lines = ["BENCHMARK REAL ASR → JOANA", "SESSION", "sessionID: \(sessionID)", "duration: \(duration) ms", "ASR passes: \(passCount)", "ASR updates: \(asr.count)", "chunks created: \(chunks.count)", "TTS started: \(started.count)", "TTS completed: \(completed.count)", "TTS cancelled: \(cancelled.count)", "", "COVERAGE", "recognizedEligibleWords: unavailable (conservative origin reconstruction)", "committedWords: unavailable (snapshots)", "aggregatorWords: unavailable", "chunkWords: \(chunkWords)", "ttsStartedWords: \(startedWords)", "ttsCompletedWords: \(completedWords)", "missingWords: unavailable", "duplicateWords: unavailable", "coverage: unavailable", "", "LATENCY", metricLine("ASR→chunk", asrToChunk), metricLine("chunk→TTS", chunkToStart), metricLine("ASR→TTS", asrToStart), metricLine("queue wait", queueWait), metricLine("synth start", synthStart), "", "QUEUE", "maxQueueDepth: \(events.compactMap { $0.queueSnapshot?.queueDepth }.max().map(String.init) ?? "unavailable")", "", "SLOW EVENTS"]
        for row in rows where row.slow { lines.append(row.slowDescription) }
        lines.append(contentsOf: ["", "ASR/TTS GAPS >2.5s", gapReport(asr: asr), "", "CHUNKS"])
        for row in rows { lines.append(row.description) }
        lines.append(contentsOf: ["", "ASR TRACE"])
        for event in asr {
            let pass = event.passID?.uuidString ?? "unknown"; let utterance = event.utteranceID?.uuidString ?? "unknown"; let sequence = event.sequence.map(String.init) ?? "unknown"; let recognized = event.text ?? ""; let frontier = event.deliveredFrontier ?? ""; let rejected = event.rejectedText ?? ""; let reason = event.rejectionReason ?? ""; let committed = event.committedSuffix ?? ""; let before = event.bufferBefore ?? ""; let after = event.bufferAfter ?? ""
            lines.append("pass=\(pass) | utterance=\(utterance) | seq=\(sequence) | recognized=\(recognized) | deliveredFrontier=\(frontier) | rejected=\(rejected) reason=\(reason) | committedSuffix=\(committed) | aggregatorBefore=\(before) | aggregatorAfter=\(after)")
        }
        return lines.joined(separator: "\n")
    }

    private struct ChunkAnalysis { let asrToChunk: Int?; let chunkToStart: Int?; let asrToStart: Int?; let queueWait: Int?; let synthStart: Int?; let slow: Bool; let slowDescription: String; let description: String }
    private func analyzeChunk(_ chunk: Event) -> ChunkAnalysis {
        let related = events.filter { $0.chunkID == chunk.chunkID }; let started = related.first { $0.kind == .started }; let range = related.first { $0.kind == .firstWillSpeakRange }; let enqueue = related.first { $0.kind == .enqueue }; let dequeue = related.first { $0.kind == .dequeue }; let speak = related.first { $0.kind == .speakCallBegin }
        let firstASR = chunk.origins.compactMap { $0.firstRecognitionAt }.min(); let delta: (UInt64?, UInt64?) -> Int? = { a, b in guard let a, let b, b >= a else { return nil }; return Int(b - a) }
        let a = delta(firstASR, chunk.timestamp); let c = delta(chunk.timestamp, started?.timestamp); let at = delta(firstASR, started?.timestamp); let q = delta(enqueue?.timestamp, dequeue?.timestamp); let s = delta(speak?.timestamp, started?.timestamp); let r = delta(started?.timestamp, range?.timestamp); let slow = (at ?? 0) > 1500 || (q ?? 0) > 500 || (s ?? 0) > 250
        let id = chunk.chunkID?.uuidString ?? "unknown"; let text = chunk.text ?? ""; let desc = "\(id) | pass=\(chunk.passID?.uuidString ?? "unknown") | text=\(text) | reason=\(chunk.flushReason ?? "unknown") | origins=\(chunk.origins.count) | asr→chunk=\(a.map(String.init) ?? "unavailable") | chunk→start=\(c.map(String.init) ?? "unavailable") | enqueue→dequeue=\(q.map(String.init) ?? "unavailable") | speak→start=\(s.map(String.init) ?? "unavailable") | start→range=\(r.map(String.init) ?? "unavailable") | completed=\(related.contains { $0.kind == .completed }) | cancelled=\(related.contains { $0.kind == .cancelled })"
        return ChunkAnalysis(asrToChunk: a, chunkToStart: c, asrToStart: at, queueWait: q, synthStart: s, slow: slow, slowDescription: "SLOW_EVENT chunk=\(id) text=\(text) asr→start=\(at.map(String.init) ?? "unavailable") queueWait=\(q.map(String.init) ?? "unavailable") synthStart=\(s.map(String.init) ?? "unavailable")", description: desc)
    }
    private func metricLine(_ name: String, _ values: [Int]) -> String { guard !values.isEmpty else { return "\(name): unavailable sampleCount=0" }; let sorted = values.sorted(); let p50 = sorted[min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * 0.5)) - 1))]; let p95 = sorted[min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1))]; return "\(name): mean=\(values.reduce(0, +) / values.count)ms p50=\(p50)ms p95=\(p95)ms max=\(sorted.last!)ms sampleCount=\(values.count)" }
    private func gapReport(asr: [Event]) -> String { let times = asr.map(\.timestamp); guard times.count > 1 else { return "none" }; let gaps = zip(times, times.dropFirst()).filter { $1 - $0 > 2500 }.map { "gap start=\($0) end=\($1) duration=\($1 - $0)ms" }; return gaps.isEmpty ? "none" : gaps.joined(separator: "\n") }

    public static func now() -> UInt64 { pipelineMonotonicNow() }

    private func append(_ kind: Event.Kind, timestamp: UInt64, passID: UUID? = nil, utteranceID: UUID? = nil, chunkID: UUID? = nil, sequence: Int? = nil, text: String? = nil, stablePrefix: String? = nil, committedText: String? = nil, uncommittedSuffix: String? = nil, bufferBefore: String? = nil, bufferAfter: String? = nil, flushReason: String? = nil, queueSnapshot: QueueSnapshot? = nil, origins: [Origin] = [], firstPendingAt: UInt64? = nil, maxTailDeadline: UInt64? = nil, deliveredFrontier: String? = nil, rejectedText: String? = nil, rejectionReason: String? = nil, committedSuffix: String? = nil) {
        events.append(Event(timestamp: timestamp, kind: kind, sessionID: sessionID, passID: passID, utteranceID: utteranceID, chunkID: chunkID, sequence: sequence, text: text, stablePrefix: stablePrefix, committedText: committedText, uncommittedSuffix: uncommittedSuffix, bufferBefore: bufferBefore, bufferAfter: bufferAfter, flushReason: flushReason, queueSnapshot: queueSnapshot, origins: origins, firstPendingAt: firstPendingAt, maxTailDeadline: maxTailDeadline, deliveredFrontier: deliveredFrontier, rejectedText: rejectedText, rejectionReason: rejectionReason, committedSuffix: committedSuffix))
    }
}

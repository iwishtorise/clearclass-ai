import XCTest
@testable import ClearClassCore

final class PipelineDiagnosticsRecorderTests: XCTestCase {
    func testSessionAndTimestampsAreMonotonic() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 10)
        let pass = UUID(); let chunk = UUID()
        _ = recorder.recordASR(passID: pass, recognizedText: "Hoje", stablePrefix: "", committedText: "", uncommittedSuffix: "Hoje", now: 20)
        recorder.recordChunk(chunk, text: "Hoje", reason: "max_tail_age", passID: pass, now: 30)
        recorder.recordQueue(.enqueue, chunkID: chunk, now: 40); recorder.end(now: 50)
        XCTAssertEqual(Set(recorder.events.map(\.sessionID)).count, 1)
        XCTAssertEqual(recorder.events.map(\.timestamp), [10, 20, 30, 40, 50])
        XCTAssertEqual(recorder.events.map(\.timestamp), recorder.events.map(\.timestamp).sorted())
    }

    func testPassIDsRemainStableAndNewPassDiffers() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        let first = UUID(); let second = UUID()
        _ = recorder.recordASR(passID: first, recognizedText: "um", stablePrefix: "", committedText: "", uncommittedSuffix: "um", now: 2)
        _ = recorder.recordASR(passID: first, recognizedText: "um dois", stablePrefix: "um", committedText: "um", uncommittedSuffix: "dois", now: 3)
        _ = recorder.recordASR(passID: second, recognizedText: "novo", stablePrefix: "", committedText: "", uncommittedSuffix: "novo", now: 4)
        let passes = recorder.events.compactMap(\.passID)
        XCTAssertEqual(passes[0], passes[1]); XCTAssertNotEqual(passes[1], passes[2])
    }

    func testChunkIDsAreUniqueAndCallbacksStayWithChunk() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        let a = UUID(); let b = UUID(); let pass = UUID()
        recorder.recordChunk(a, text: "um dois", reason: "size", passID: pass, now: 2)
        recorder.recordChunk(b, text: "tres quatro", reason: "pause", passID: pass, now: 3)
        recorder.recordQueue(.enqueue, chunkID: a, now: 4); recorder.recordQueue(.started, chunkID: a, now: 5)
        recorder.recordQueue(.enqueue, chunkID: b, now: 6); recorder.recordQueue(.completed, chunkID: b, now: 7)
        let callbacks = recorder.events.filter { [.enqueue, .started, .completed].contains($0.kind) }
        XCTAssertEqual(callbacks[0].chunkID, a); XCTAssertEqual(callbacks[1].chunkID, a)
        XCTAssertEqual(callbacks[2].chunkID, b); XCTAssertEqual(callbacks[3].chunkID, b)
        XCTAssertEqual(Set([a, b]).count, 2)
    }

    func testRecorderDoesNotChangePayloads() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        let pass = UUID(); let original = "Hoje estou a testar"
        _ = recorder.recordASR(passID: pass, recognizedText: original, stablePrefix: "Hoje", committedText: "Hoje", uncommittedSuffix: "estou a testar", now: 2)
        XCTAssertEqual(recorder.events.last?.text, original)
        XCTAssertEqual(recorder.events.last?.committedText, "Hoje")
        XCTAssertEqual(recorder.events.last?.uncommittedSuffix, "estou a testar")
    }

    func testProvenanceAndQueueSnapshotsAreRetained() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        let pass = UUID(); let chunk = UUID()
        let origin = PipelineDiagnosticsRecorder.Origin(passID: pass, asrSequence: 2, committedAt: 20, firstRecognitionAt: 10, tokenRange: 0..<2, text: "um dois")
        recorder.recordChunk(chunk, text: "um dois", reason: "max_tail_age", passID: pass, origins: [origin], now: 30)
        let snapshot = PipelineDiagnosticsRecorder.QueueSnapshot(activeChunkID: chunk, pendingChunkIDs: [UUID()], queueDepth: 2, isSpeaking: true, isPaused: false)
        recorder.recordQueue(.speakCallBegin, chunkID: chunk, snapshot: snapshot, now: 40)
        XCTAssertEqual(recorder.events.first(where: { $0.kind == .chunkCreated })?.origins.first?.firstRecognitionAt, 10)
        XCTAssertEqual(recorder.events.last?.queueSnapshot, snapshot)
    }

    func testUnknownChunkCallbacksAreNotAssociated() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        recorder.recordQueue(.started, chunkID: UUID(), now: 2)
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(recorder.events.last?.kind, .sessionStarted)
    }

    func testMultipleUpdatesAndCommitOriginsReachOneChunk() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let p = UUID(); let c = UUID()
        _ = r.recordASR(passID: p, recognizedText: "um", stablePrefix: "", committedText: "", uncommittedSuffix: "um", now: 2)
        let a = PipelineDiagnosticsRecorder.Origin(passID: p, asrSequence: 1, committedAt: 3, firstRecognitionAt: 2, tokenRange: nil, text: "um")
        let b = PipelineDiagnosticsRecorder.Origin(passID: p, asrSequence: 2, committedAt: 5, firstRecognitionAt: 4, tokenRange: nil, text: "dois")
        r.recordAggregator(passID: p, text: "um", before: "", after: "um", origins: [a], now: 3)
        r.recordAggregator(passID: p, text: "dois", before: "um", after: "um dois", origins: [a, b], now: 5)
        r.recordChunk(c, text: "um dois", reason: "size", passID: p, origins: [a, b], now: 6)
        XCTAssertEqual(r.events.first(where: { $0.kind == .chunkCreated })?.origins.count, 2)
        XCTAssertEqual(r.events.first(where: { $0.kind == .chunkCreated })?.origins.map(\.firstRecognitionAt), [2, 4])
    }

    func testOneCommitCanContributeToTwoChunksAndIdenticalTextsStayDistinct() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let p = UUID(); let o = PipelineDiagnosticsRecorder.Origin(passID: p, asrSequence: 1, committedAt: 2, firstRecognitionAt: 2, tokenRange: 0..<2, text: "sim")
        let a = UUID(); let b = UUID(); r.recordChunk(a, text: "sim", reason: "max_tail_age", passID: p, origins: [o], now: 3); r.recordChunk(b, text: "sim", reason: "stop", passID: p, origins: [o], now: 4)
        XCTAssertNotEqual(a, b); XCTAssertEqual(r.events.filter { $0.kind == .chunkCreated }.count, 2)
    }

    func testPassTransitionAndAmbiguousOriginPreservedAsNil() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let a = UUID(); let b = UUID()
        _ = r.recordASR(passID: a, recognizedText: "a", stablePrefix: "", committedText: "", uncommittedSuffix: "a", now: 2)
        _ = r.recordASR(passID: b, recognizedText: "b", stablePrefix: "", committedText: "", uncommittedSuffix: "b", now: 3)
        let c = UUID(); let o = PipelineDiagnosticsRecorder.Origin(passID: nil, asrSequence: nil, committedAt: nil, firstRecognitionAt: nil, tokenRange: nil, text: "ambíguo")
        r.recordChunk(c, text: "ambíguo", reason: "stop", origins: [o], now: 4)
        XCTAssertNotEqual(a, b); XCTAssertNil(r.events.last?.origins.first?.firstRecognitionAt)
    }

    func testAggregatorSnapshotsAndFlushOrigins() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let p = UUID(); let c = UUID(); let o = PipelineDiagnosticsRecorder.Origin(passID: p, asrSequence: 4, committedAt: 10, firstRecognitionAt: 8, tokenRange: nil, text: "final")
        r.recordAggregator(passID: p, text: "final", before: "pendente", after: "final", origins: [o], firstPendingAt: 8, maxTailDeadline: 1908, flushReason: "max_tail_age", now: 10)
        r.recordChunk(c, text: "final", reason: "max_tail_age", passID: p, origins: [o], now: 11)
        XCTAssertEqual(r.events.first(where: { $0.kind == .aggregatorReceived })?.bufferBefore, "pendente")
        XCTAssertEqual(r.events.first(where: { $0.kind == .aggregatorReceived })?.maxTailDeadline, 1908)
        XCTAssertEqual(r.events.first(where: { $0.kind == .chunkCreated })?.origins.first?.text, "final")
    }

    func testQueueSnapshotActivePendingAndTerminalEventsKeepChunkID() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let c = UUID(); let pending = UUID(); r.recordChunk(c, text: "x", reason: "final", now: 2)
        let s = PipelineDiagnosticsRecorder.QueueSnapshot(activeChunkID: c, pendingChunkIDs: [pending], queueDepth: 2, isSpeaking: true, isPaused: false)
        r.recordQueue(.enqueue, chunkID: c, snapshot: s, now: 3); r.recordQueue(.dequeue, chunkID: c, snapshot: s, now: 4); r.recordQueue(.cancelled, chunkID: c, snapshot: s, now: 5)
        XCTAssertEqual(r.events.filter { $0.chunkID == c }.count, 4); XCTAssertEqual(r.events.first(where: { $0.kind == .enqueue })?.queueSnapshot?.pendingChunkIDs, [pending])
    }

    func testAllRecordedTimesUseMonotonicBase() {
        let r = PipelineDiagnosticsRecorder(); r.begin(); let p = UUID(); let c = UUID(); _ = r.recordASR(passID: p, recognizedText: "x", stablePrefix: "", committedText: "", uncommittedSuffix: "x"); r.recordChunk(c, text: "x", reason: "stop"); r.recordQueue(.started, chunkID: c); r.end()
        let times = r.events.map(\.timestamp); XCTAssertEqual(times, times.sorted()); XCTAssertEqual(Set(r.events.map(\.sessionID)).count, 1)
    }

    func testIntegrationASRPassCommitAggregatorChunkPreservesOrigin() {
        let recorder = PipelineDiagnosticsRecorder(); recorder.begin(now: 1)
        let pass = UUID(); let chunk = UUID()
        let sequence = recorder.recordASR(passID: pass, recognizedText: "Hoje estou", stablePrefix: "Hoje", committedText: "Hoje", uncommittedSuffix: "estou", now: 10)
        let origin = PipelineDiagnosticsRecorder.Origin(passID: pass, asrSequence: sequence, committedAt: 12, firstRecognitionAt: 10, tokenRange: 0..<1, text: "Hoje")
        recorder.recordAggregator(passID: pass, text: "Hoje", before: "", after: "Hoje", origins: [origin], now: 12)
        recorder.recordChunk(chunk, text: "Hoje", reason: "max_tail_age", passID: pass, origins: [origin], now: 20)
        let result = recorder.events.first { $0.kind == .chunkCreated }
        XCTAssertEqual(result?.passID, pass); XCTAssertEqual(result?.origins.first?.asrSequence, sequence); XCTAssertEqual(result?.origins.first?.firstRecognitionAt, 10)
    }

    func testASRTraceRetainsFrontierRejectionCommitAndAggregatorState() {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let p = UUID()
        let seq = r.recordASR(passID: p, recognizedText: "Céu e o", stablePrefix: "Céu", committedText: "Céu", uncommittedSuffix: "e o", deliveredFrontier: "Céu", rejectedText: "Céu e o antigo", rejectionReason: "overlap", now: 2)
        r.updateASRAggregator(sequence: seq, committedSuffix: "e o", before: "", after: "e o")
        let event = r.events.first { $0.kind == .asrUpdate }
        XCTAssertEqual(event?.deliveredFrontier, "Céu"); XCTAssertEqual(event?.rejectedText, "Céu e o antigo"); XCTAssertEqual(event?.committedSuffix, "e o"); XCTAssertEqual(event?.bufferAfter, "e o")
        XCTAssertTrue(r.reportText.contains("ASR TRACE"))
    }
}

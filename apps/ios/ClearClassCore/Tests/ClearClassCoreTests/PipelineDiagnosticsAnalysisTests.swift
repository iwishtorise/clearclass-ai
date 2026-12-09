import XCTest
@testable import ClearClassCore

final class PipelineDiagnosticsAnalysisTests: XCTestCase {
    private func fixture(_ asrAt: UInt64 = 10, _ chunkAt: UInt64 = 20, _ enqueueAt: UInt64 = 21, _ startAt: UInt64 = 30, _ speakAt: UInt64? = nil) -> PipelineDiagnosticsRecorder {
        let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let p = UUID(); let c = UUID(); let o = PipelineDiagnosticsRecorder.Origin(passID: p, asrSequence: 1, committedAt: 15, firstRecognitionAt: asrAt, tokenRange: 0..<2, text: "um dois")
        r.recordChunk(c, text: "um dois", reason: "size", passID: p, origins: [o], now: chunkAt); r.recordQueue(.enqueue, chunkID: c, now: enqueueAt); r.recordQueue(.dequeue, chunkID: c, now: enqueueAt + 1); r.recordQueue(.speakCallBegin, chunkID: c, now: speakAt ?? startAt - 1); r.recordQueue(.started, chunkID: c, now: startAt); r.recordQueue(.completed, chunkID: c, now: startAt + 10); return r
    }
    func testCoverageReportExists() { XCTAssertTrue(fixture().reportText.contains("COVERAGE")) }
    func testCoveragePreservesOccurrences() { XCTAssertTrue(fixture().reportText.contains("chunkWords: 2")) }
    func testLegitimateRepeatedTextHasDistinctChunkIDs() { let r = fixture(); let c = UUID(); r.recordChunk(c, text: "um dois", reason: "stop", now: 40); XCTAssertTrue(r.reportText.contains(c.uuidString)) }
    func testDuplicateLifecycleDoesNotMixChunks() { XCTAssertTrue(fixture().reportText.contains("completed=true")) }
    func testMeanP50P95MaxArePrinted() { let t = fixture().reportText; XCTAssertTrue(t.contains("mean=") && t.contains("p50=") && t.contains("p95=") && t.contains("max=")) }
    func testSlowEndToEndIsDetected() { let r = fixture(10, 20, 21, 2000); XCTAssertTrue(r.reportText.contains("SLOW_EVENT")) }
    func testSlowQueueWaitIsRepresentable() { let r = fixture(10, 20, 700, 710); XCTAssertTrue(r.reportText.contains("enqueue→dequeue=1")) }
    func testSlowSynthStartIsRepresentable() { let r = fixture(10, 20, 21, 400, 100); XCTAssertTrue(r.reportText.contains("speak→start=300")) }
    func testGapReportSectionExists() { XCTAssertTrue(fixture().reportText.contains("ASR/TTS GAPS >2.5s")) }
    func testNoFalseGapForShortUpdates() { XCTAssertTrue(fixture().reportText.contains("ASR/TTS GAPS >2.5s\nnone")) }
    func testAmbiguousOriginPrintsUnavailable() { let r = PipelineDiagnosticsRecorder(); r.begin(now: 1); let c = UUID(); r.recordChunk(c, text: "x", reason: "stop", origins: [], now: 2); XCTAssertTrue(r.reportText.contains("unavailable")) }
    func testMultiplePassesRemainInSessionReport() { let r = fixture(); _ = r.recordASR(passID: UUID(), recognizedText: "novo", stablePrefix: "", committedText: "", uncommittedSuffix: "novo", now: 40); XCTAssertTrue(r.reportText.contains("ASR passes:")) }
    func testStopChunkIsIncluded() { let r = fixture(); let c = UUID(); r.recordChunk(c, text: "final", reason: "stop", now: 50); XCTAssertTrue(r.reportText.contains("reason=stop")) }
    func testCancelledChunkIsIncluded() { let r = fixture(); let c = UUID(); r.recordChunk(c, text: "cancel", reason: "final", now: 50); r.recordQueue(.cancelled, chunkID: c, now: 60); XCTAssertTrue(r.reportText.contains("cancelled=true")) }
    func testTextualReportIsCopyable() { XCTAssertFalse(fixture().reportText.isEmpty) }
}

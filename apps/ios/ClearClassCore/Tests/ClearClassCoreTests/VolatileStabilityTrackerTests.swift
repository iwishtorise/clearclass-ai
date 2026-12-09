import XCTest
@testable import ClearClassCore

final class VolatileStabilityTrackerTests: XCTestCase {
    func testEmitsOnlyAfterFourHundredMilliseconds() {
        var tracker = VolatileStabilityTracker()
        tracker.observe("Hoje vamos", at: 1_000)
        tracker.observe("Hoje vamos", at: 1_100)
        XCTAssertNil(tracker.stableText(at: 1_399, thresholdMilliseconds: 400))
        XCTAssertEqual(tracker.stableText(at: 1_400, thresholdMilliseconds: 400), "Hoje vamos")
        XCTAssertNil(tracker.stableText(at: 2_000, thresholdMilliseconds: 400))
    }

    func testGrowingVolatileKeepsStablePrefixAge() {
        var tracker = VolatileStabilityTracker()
        tracker.observe("Hoje", at: 1_000)
        tracker.observe("Hoje vamos", at: 1_200)
        XCTAssertEqual(tracker.stableText(at: 1_400, thresholdMilliseconds: 400), "Hoje")
        XCTAssertNil(tracker.stableText(at: 1_599, thresholdMilliseconds: 400))
        XCTAssertEqual(tracker.stableText(at: 1_600, thresholdMilliseconds: 400), "Hoje vamos")
    }

    func testRevisionCannotMoveEmittedFrontierBackwards() {
        var tracker = VolatileStabilityTracker()
        tracker.observe("Hoje vamos estudar", at: 1_000)
        tracker.observe("Hoje vamos estudar", at: 1_100)
        XCTAssertEqual(tracker.stableText(at: 1_400, thresholdMilliseconds: 400), "Hoje vamos estudar")
        tracker.observe("Hoje queremos estudar matemática", at: 1_500)
        XCTAssertNil(tracker.stableText(at: 1_900, thresholdMilliseconds: 400))
    }

    func testStableCursorNeverRepeatsSpokenWordsAfterRevision() {
        var cursor = IncrementalTranscript()
        XCTAssertEqual(cursor.updateStable("Hoje vamos estudar"), "Hoje vamos estudar")
        XCTAssertEqual(cursor.updateStable("Hoje queremos estudar matemática"), "")
        XCTAssertEqual(cursor.updateStable("Hoje vamos estudar matemática"), "matemática")
        XCTAssertEqual(cursor.flush(), "")
    }

    func testThirtySecondsContinuousVolatileProducesChunksBeforeFinal() {
        var tracker = VolatileStabilityTracker()
        var cursor = IncrementalTranscript()
        var spoken: [String] = []
        var deliveryTimes: [UInt64] = []
        let words = (0..<120).map { "palavra\($0)" }

        // One growing volatile update every 250 ms for 30 seconds. There is
        // deliberately no isFinal event and no silence flush in this test.
        for now in stride(from: UInt64(0), through: UInt64(30_000), by: 50) {
            if now % 250 == 0 {
                let count = min(words.count, Int(now / 250) + 1)
                tracker.observe(words.prefix(count).joined(separator: " "), at: now)
            }
            if let stable = tracker.stableText(at: now, thresholdMilliseconds: 400) {
                let fresh = cursor.updateStable(stable)
                if !fresh.isEmpty {
                    spoken.append(contentsOf: fresh.split(separator: " ").map(String.init))
                    deliveryTimes.append(now)
                }
            }
        }

        XCTAssertGreaterThan(deliveryTimes.count, 20)
        XCTAssertLessThanOrEqual(deliveryTimes.first ?? .max, 450)
        XCTAssertLessThan(deliveryTimes.last ?? .max, 30_000)
        XCTAssertEqual(spoken, Array(words.prefix(spoken.count)))
        XCTAssertEqual(spoken.count, Set(spoken).count)
    }

    func testContinuousPhraseFormsMultipleChunksBeforeFinal() {
        var tracker = VolatileStabilityTracker()
        var cursor = IncrementalTranscript()
        var aggregator = SpeechChunkAggregator(minimumWords: 3, maximumWords: 6, pauseGrace: 0.25, maxTailAge: 0.7)
        var chunks: [SpeechChunk] = []
        let words = "esta é uma frase longa para testar envio durante fala contínua sem esperar pelo final".split(separator: " ").map(String.init)

        for now in stride(from: UInt64(0), through: UInt64(5_000), by: 50) {
            if now % 250 == 0 {
                let count = min(words.count, Int(now / 250) + 1)
                tracker.observe(words.prefix(count).joined(separator: " "), at: now)
            }
            if let stable = tracker.stableText(at: now, thresholdMilliseconds: 400) {
                let fresh = cursor.updateStable(stable)
                chunks.append(contentsOf: aggregator.append(fresh, now: Date(timeIntervalSince1970: Double(now) / 1000)))
            }
            chunks.append(contentsOf: aggregator.flushIfDue(now: Date(timeIntervalSince1970: Double(now) / 1000)))
        }

        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.wordCount >= 3 })
        XCTAssertTrue(chunks.allSatisfy { $0.wordCount <= 6 })
        XCTAssertEqual(chunks.flatMap { $0.text.split(separator: " ").map(String.init) }, Array(words.prefix(chunks.reduce(0) { $0 + $1.wordCount })))
    }

    func testRewrittenVolatileHypothesisDoesNotCreateAlternativeTTSText() {
        var tracker = VolatileStabilityTracker()
        var cursor = IncrementalTranscript()
        var delivered: [String] = []
        let updates: [(UInt64, String)] = [
            (0, "eu gosto de maçãs"),
            (250, "eu gosto de bananas"),
            (500, "eu gosto de bananas maduras"),
            (750, "eu gosto de bananas maduras")
        ]
        for (time, text) in updates {
            tracker.observe(text, at: time)
            if let stable = tracker.stableText(at: time + 400, thresholdMilliseconds: 400) {
                let fresh = cursor.updateStable(stable)
                if !fresh.isEmpty { delivered.append(fresh) }
            }
        }
        XCTAssertEqual(delivered.joined(separator: " "), "eu gosto de bananas maduras")
        XCTAssertFalse(delivered.joined(separator: " ").contains("maçãs"))
    }
}

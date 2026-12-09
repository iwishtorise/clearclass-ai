import XCTest
@testable import ClearClassCore

final class IncrementalTranscriptTests: XCTestCase {
    func testCumulativeAndFinalTail() {
        var cursor = IncrementalTranscript()
        var output: [String] = []
        for text in ["Hoje", "Hoje vamos", "Hoje vamos estudar", "Hoje vamos estudar matemática", "Hoje vamos estudar matemática e programação"] {
            output.append(cursor.update(text))
        }
        output.append(cursor.flush())
        XCTAssertEqual(output.filter { !$0.isEmpty }.joined(separator: " "), "Hoje vamos estudar matemática e programação")
        XCTAssertEqual(cursor.flush(), "")
    }
    func testPendingRevision() {
        var cursor = IncrementalTranscript()
        XCTAssertEqual(cursor.update("Hoje vamos cantar"), "")
        XCTAssertEqual(cursor.update("Hoje vamos estudar"), "")
        XCTAssertEqual(cursor.flush(), "Hoje vamos estudar")
    }
    func testCumulativeRevisionsDeliverCompleteFinalSuffixExactlyOnce() {
        var cursor = IncrementalTranscript()
        var output: [String] = []
        let partials = [
            "Hoje",
            "Hoje estou",
            "Hoje estou a testar",
            "Hoje estou a testar o Clear",
            "Hoje estou a testar o Clear Class",
            "Hoje estou a testar o Clear Class porque quero saber se funciona"
        ]
        for partial in partials {
            let fresh = cursor.update(partial)
            if !fresh.isEmpty { output.append(fresh) }
        }
        let tail = cursor.flush()
        if !tail.isEmpty { output.append(tail) }
        XCTAssertEqual(output.joined(separator: " "), partials.last!)
        XCTAssertEqual(cursor.flush(), "")
    }

    func testIntermediateRevisionDoesNotLoseConfirmedSuffix() {
        var cursor = IncrementalTranscript()
        XCTAssertEqual(cursor.update("Hoje estou a testar"), "")
        XCTAssertEqual(cursor.update("Hoje estou a testar o Clear"), "")
        XCTAssertEqual(cursor.update("Hoje estou para estudar o Clear"), "Hoje estou")
        XCTAssertEqual(cursor.flush(), "para estudar o Clear")
    }
    func testStopWithNothingPendingIsIdempotent() {
        var cursor = IncrementalTranscript()
        _ = cursor.update("Hoje está")
        _ = cursor.update("Hoje está estável")
        XCTAssertEqual(cursor.flush(), "Hoje está estável")
        XCTAssertEqual(cursor.flush(), "")
    }

    func testStopWithOnePendingWordEmitsOnlyTheSuffix() {
        var cursor = IncrementalTranscript()
        _ = cursor.update("Hoje está")
        _ = cursor.update("Hoje está")
        XCTAssertEqual(cursor.update("Hoje está estável"), "Hoje está")
        XCTAssertEqual(cursor.flush(), "estável")
        XCTAssertEqual(cursor.flush(), "")
    }

    func testStopAfterRevisionDoesNotRepeatPreviousToken() {
        var cursor = IncrementalTranscript()
        _ = cursor.update("Hoje está pronto")
        _ = cursor.update("Hoje está quase")
        XCTAssertEqual(cursor.flush(), "Hoje está quase")
        XCTAssertEqual(cursor.flush(), "")
    }
    func testLegitimateRepetitionAndRestart() {
        var cursor = IncrementalTranscript()
        XCTAssertEqual(cursor.update("sim sim sim", final: true), "sim sim sim")
        cursor.reset()
        XCTAssertEqual(cursor.update("sim sim sim", final: true), "sim sim sim")
    }

    func testRevisionRegressionDoesNotReenterDeliveredTokens() {
        var state = RecognitionPassState(); let id = UUID(); _ = state.begin(id)
        let updates = ["O que é que eu", "gostava de tu me ajudasse", "eu gostava que tu me", "ajudasse"]
        var emitted: [String] = []
        for update in updates { let value = state.update(update, id: id); if !value.isEmpty { emitted.append(value) } }
        emitted.append(state.end(id, final: ""))
        let delivered = emitted.filter { !$0.isEmpty }.joined(separator: " ")
        let tokens = delivered.split(separator: " ").map(String.init)
        XCTAssertEqual(tokens.count, Set(tokens).count)
        XCTAssertLessThanOrEqual(tokens.filter { $0 == "eu" }.count, 1)
        XCTAssertLessThanOrEqual(tokens.filter { $0 == "me" }.count, 1)
    }
    func testLongContinuousInput() {
        var cursor = IncrementalTranscript()
        let words = (0..<1000).map { "palavra\($0)" }
        var output: [String] = []
        for count in 1...words.count {
            let fresh = cursor.update(words.prefix(count).joined(separator: " "))
            if !fresh.isEmpty { output.append(fresh) }
        }
        output.append(cursor.flush())
        XCTAssertEqual(output.joined(separator: " "), words.joined(separator: " "))
    }

    func testNaturalChunksPreserveTwentyWords() {
        var aggregator = SpeechChunkAggregator()
        var chunks: [SpeechChunk] = []
        for word in (0..<20).map({ "palavra\($0)" }) { chunks += aggregator.append(word) }
        XCTAssertNil(aggregator.flush(reason: "final"))
        XCTAssertEqual(chunks.map(\.wordCount), [10, 10])
        XCTAssertEqual(chunks.flatMap { $0.text.split(separator: " ").map(String.init) }, (0..<20).map { "palavra\($0)" })
    }

    func testPauseAndPunctuationFlush() {
        var aggregator = SpeechChunkAggregator()
        let t = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(aggregator.append("Hoje vamos estudar", now: t).isEmpty)
        XCTAssertEqual(aggregator.flushIfDue(now: t.addingTimeInterval(0.5)).count, 0)
        XCTAssertTrue(aggregator.flushIfDue(now: t.addingTimeInterval(1.2)).isEmpty)
        XCTAssertEqual(aggregator.flushIfDue(now: t.addingTimeInterval(1.9)).first?.reason, "max_tail_age")
        XCTAssertEqual(aggregator.append("Isto é muito importante.", now: t).first?.reason, "punctuation")
    }

    func testFastContinuousInputDoesNotDuplicate() {
        var aggregator = SpeechChunkAggregator()
        var chunks: [SpeechChunk] = []
        for count in 1...1000 { chunks += aggregator.append((0..<count).map { "w\($0)" }.suffix(1).joined()) }
        if let final = aggregator.flush(reason: "final") { chunks.append(final) }
        let words = chunks.flatMap { $0.text.split(separator: " ").map(String.init) }
        XCTAssertEqual(words, (0..<1000).map { "w\($0)" })
        XCTAssertLessThan(chunks.count, words.count)
    }

    func testSpacedCommitsAggregateUntilSentenceEnd() {
        var aggregator = SpeechChunkAggregator()
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(aggregator.append("eu", now: start).isEmpty)
        XCTAssertTrue(aggregator.flushIfDue(now: start.addingTimeInterval(0.7)).isEmpty)
        XCTAssertTrue(aggregator.append("quero", now: start.addingTimeInterval(0.8)).isEmpty)
        XCTAssertEqual(aggregator.append("testar a Joana.", now: start.addingTimeInterval(1.0)).first?.text, "eu quero testar a Joana.")
    }

    func testSingleWordTailEventuallyFlushesExactlyOnce() {
        var aggregator = SpeechChunkAggregator()
        let start = Date(timeIntervalSince1970: 100)
        _ = aggregator.append("Joana", now: start)
        XCTAssertTrue(aggregator.flushIfDue(now: start.addingTimeInterval(1.89)).isEmpty)
        XCTAssertEqual(aggregator.flushIfDue(now: start.addingTimeInterval(1.91)).map(\.text), ["Joana"])
        XCTAssertTrue(aggregator.flushIfDue(now: start.addingTimeInterval(3)).isEmpty)
    }

    func testDeadlineIsAnchoredToFirstPendingWord() {
        var aggregator = SpeechChunkAggregator()
        let start = Date(timeIntervalSince1970: 100)
        _ = aggregator.append("feito", now: start)
        _ = aggregator.append("agora", now: start.addingTimeInterval(1.0))
        XCTAssertEqual(aggregator.pendingAgeStart, start)
        XCTAssertTrue(aggregator.flushIfDue(now: start.addingTimeInterval(1.89)).isEmpty)
        XCTAssertEqual(aggregator.flushIfDue(now: start.addingTimeInterval(1.9)).first?.reason, "max_tail_age")
    }

    func testBoundariesAndTerminalFlush() {
        var aggregator = SpeechChunkAggregator()
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(aggregator.append("Sim. Quando? Agora!", now: start).map(\.text), ["Sim.", "Quando?", "Agora!"])
        XCTAssertTrue(aggregator.append("Hoje vou testar a aplicação", now: start).isEmpty)
        XCTAssertEqual(aggregator.flushIfDue(now: start.addingTimeInterval(0.45)).first?.reason, "pause")
        for reason in ["stop", "final"] {
            XCTAssertTrue(aggregator.append("Joana", now: start).isEmpty)
            XCTAssertEqual(aggregator.flush(reason: reason, now: start)?.text, "Joana")
            XCTAssertNil(aggregator.flush(reason: reason, now: start))
        }
        XCTAssertEqual(aggregator.append(Array(repeating: "palavra", count: 23).joined(separator: " ")).map(\.wordCount), [10, 10])
        XCTAssertEqual(aggregator.pendingWordCount, 3)
    }

    func testSixtySecondsOfCumulativeSpeech() {
        let expected = (0..<240).map { $0 == 30 || $0 == 31 ? "sim" : "palavra\($0)" }
        var cursor = IncrementalTranscript()
        var aggregator = SpeechChunkAggregator()
        var output: [SpeechChunk] = []
        var latency: [Double] = []
        let start = Date(timeIntervalSince1970: 100)
        func record(_ chunks: [SpeechChunk], at time: Date) {
            output += chunks
            latency += chunks.map { time.timeIntervalSince($0.createdAt) }
        }
        for index in expected.indices {
            let now = start.addingTimeInterval(Double(index) * 0.25)
            if let oldest = aggregator.pendingAgeStart, oldest.addingTimeInterval(1.9) <= now {
                let deadline = oldest.addingTimeInterval(1.9)
                record(aggregator.flushIfDue(now: deadline), at: deadline)
            }
            var partial = Array(expected.prefix(index + 1))
            if index == 40 { partial[index] = "provisória" }
            record(aggregator.append(cursor.update(partial.joined(separator: " ")), now: now), at: now)
        }
        let end = start.addingTimeInterval(60)
        record(aggregator.append(cursor.flush(), now: end), at: end)
        if let remainder = aggregator.flush(reason: "stop", now: end) { record([remainder], at: end) }
        let actual = output.flatMap { $0.text.split(separator: " ").map(String.init) }
        XCTAssertEqual(actual, expected)
        XCTAssertTrue(output.dropLast().allSatisfy { (5...10).contains($0.wordCount) })
        XCTAssertLessThanOrEqual(latency.max() ?? .infinity, 1.900001)
        let singles = output.filter { $0.wordCount == 1 }.count
        let duplicates = Dictionary(grouping: actual, by: { $0 }).reduce(0) { total, pair in
            total + max(0, pair.value.count - expected.filter { $0 == pair.key }.count)
        }
        let coverage = 100 * Double(zip(actual, expected).filter { $0.0 == $0.1 }.count) / Double(expected.count)
        print("totalWords=\(actual.count) totalChunks=\(output.count) averageWordsPerChunk=\(Double(actual.count) / Double(output.count)) singleWordChunks=\(singles) singleWordChunkPercentage=\(100 * Double(singles) / Double(output.count)) averageLatency=\(latency.reduce(0, +) / Double(latency.count)) maxLatency=\(latency.max() ?? 0) coverage=\(coverage)% duplicates=\(duplicates)")
    }
}

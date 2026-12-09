import XCTest
@testable import ClearClassCore

final class RecognitionPassTests: XCTestCase {
    func testShortWindowUsesLatestHypothesisBeforeDelivery() {
        var pass = RecognitionPassState()
        let id = UUID()
        _ = pass.begin(id)
        pass.observeVolatile("Hoje vamos tes", id: id)
        pass.observeVolatile("Hoje vamos testar", id: id)
        XCTAssertEqual(pass.deliverVolatile("Hoje vamos testar", id: id), "Hoje vamos")
        XCTAssertEqual(pass.flushProvisionalTail(), "testar")
        XCTAssertEqual(pass.end(id, final: "Hoje vamos testar"), "")
    }

    func testSixtySecondsOfBatchedDeliveryPreservesEveryWordAndAge() {
        var pass = RecognitionPassState()
        var aggregator = SpeechChunkAggregator(minimumWords: 3, maximumWords: 7, pauseGrace: 0.25, maxTailAge: 0.35)
        let id = UUID()
        _ = pass.begin(id)
        var words: [String] = []
        var chunks: [SpeechChunk] = []
        for second in 0..<60 {
            let first = Date(timeIntervalSince1970: Double(second))
            words += (0..<3).map { "palavra\(second * 3 + $0)" }
            let text = words.joined(separator: " ")
            pass.observeVolatile(text, id: id)
            let delta = pass.deliverVolatile(text, id: id)
            chunks += aggregator.append(delta, now: first)
            if let chunk = aggregator.flush(reason: "volatile_window", now: first.addingTimeInterval(0.3)) {
                XCTAssertEqual(chunk.createdAt, first)
                chunks.append(chunk)
            }
        }
        let tail = pass.flushProvisionalTail()
        chunks += aggregator.append(tail, now: Date(timeIntervalSince1970: 60.3))
        if let chunk = aggregator.flush(reason: "tail", now: Date(timeIntervalSince1970: 60.3)) { chunks.append(chunk) }
        XCTAssertTrue(chunks.allSatisfy { $0.wordCount <= 7 })
        XCTAssertEqual(chunks.flatMap { $0.text.split(separator: " ").map(String.init) }, words)
        XCTAssertEqual(pass.end(id, final: ""), "")
    }

    func testProvisionalTailTemBecomesTematicas() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)

        XCTAssertEqual(state.deliverVolatile("estas tem", id: id), "estas")
        XCTAssertEqual(state.deliverVolatile("estas temá", id: id), "")
        XCTAssertEqual(state.deliverVolatile("estas temáticas são", id: id), "temáticas")
        XCTAssertEqual(state.flushProvisionalTail(), "são")
        XCTAssertEqual(state.flushProvisionalTail(), "")
    }

    func testBailarinaTambemTemQuatroSilabasTailReleasedAfterSilence() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)

        XCTAssertEqual(state.deliverVolatile("bailarina também tem", id: id), "bailarina também")
        XCTAssertEqual(state.deliverVolatile("bailarina também tem 4", id: id), "tem")
        XCTAssertEqual(state.deliverVolatile("bailarina também tem 4 sílabas", id: id), "4")
        XCTAssertEqual(state.flushProvisionalTail(), "sílabas")
        XCTAssertEqual(state.end(id, final: "bailarina também tem 4 sílabas"), "")
    }
    func testImmediateDeliverySurvivesRevisionsAndSilence() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)
        XCTAssertEqual(state.deliverVolatile("Hoje", id: id), "")
        XCTAssertEqual(state.deliverVolatile("Hoje vamos", id: id), "Hoje")
        XCTAssertEqual(state.deliverVolatile("hoje vamos testar", id: id), "vamos")
        XCTAssertEqual(state.deliverVolatile("hoje vamos testar", id: id), "")
        XCTAssertEqual(state.commitSafeVolatile(), "")
        XCTAssertEqual(state.deliverVolatile("hoje vamos testar testar", id: id), "testar")
        XCTAssertEqual(state.flushProvisionalTail(), "testar")
        XCTAssertEqual(state.end(id, final: "hoje vamos testar testar agora"), "agora")
    }

    func testImmediateDeliveryFor120SecondsWithoutStableEvents() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)
        var hypothesis: [String] = []
        var delivered: [String] = []
        for index in 0..<480 {
            hypothesis.append("palavra\(index)")
            delivered.append(contentsOf: state.deliverVolatile(hypothesis.joined(separator: " "), id: id).split(separator: " ").map(String.init))
        }
        delivered.append(contentsOf: state.flushProvisionalTail().split(separator: " ").map(String.init))
        XCTAssertEqual(delivered, hypothesis)
        XCTAssertEqual(state.end(id, final: ""), "")
    }
    func replay(_ passages: [[String]], seconds: Double = 60) {
        var state = RecognitionPassState()
        var aggregator = SpeechChunkAggregator()
        var output: [SpeechChunk] = []
        let expected = passages.flatMap { $0 }
        var index = 0
        for words in passages {
            let id = UUID()
            output += aggregator.append(state.begin(id))
            for count in 1...words.count {
                let time = Date(timeIntervalSince1970: Double(index) * seconds / Double(expected.count))
                let text = words.prefix(count).joined(separator: " ")
                output += aggregator.append(state.update(text, id: id), now: time)
                index += 1
            }
            output += aggregator.append(state.end(id, final: ""))
            if let chunk = aggregator.flush() { output.append(chunk) }
        }
        let delivered = output.flatMap { $0.text.split(separator: " ").map(String.init) }
        XCTAssertEqual(delivered, expected)
        print("recognizedEligibleWords=\(expected.count) ttsDeliveredWords=\(delivered.count) passTransitions=\(passages.count - 1)")
    }
    func words(_ n: Int) -> [String] { (0..<n).map { "palavra\($0)" } }
    func testExactRegression() {
        var state = RecognitionPassState()
        let a = UUID(), b = UUID()
        _ = state.begin(a)
        let text = words(31).joined(separator: " ")
        _ = state.update(text, id: a)
        XCTAssertEqual(state.settle(), text)
        XCTAssertEqual(state.cursor.committedTokenCount, 31)
        XCTAssertEqual(state.begin(b), "")
        var out = ["Responda", "Responda o código", "Responda o código apenas", "Responda o código apenas feito"].map { state.update($0, id: b) }
        out.append(state.end(b, final: ""))
        XCTAssertEqual(out.filter { !$0.isEmpty }.joined(separator: " "), "Responda o código apenas feito")
    }
    func testShorter() { replay([words(50), words(3)]) }
    func testLonger() { replay([words(5), words(20)]) }
    func testFourPasses() { replay([30,4,18,2].map(words)) }
    func testMinute() { replay([31,5,50,3,20,18,2,31].map(words)) }
    func testLiveTicksDrainContinuousVolatileSpeechBeforeStop() {
        var state = RecognitionPassState()
        var tracker = VolatileStabilityTracker()
        var aggregator = SpeechChunkAggregator()
        var delivered: [String] = []
        let id = UUID()
        let expected = words(121)
        _ = state.begin(id)

        for time in stride(from: UInt64(0), through: 30_000, by: 50) {
            if time.isMultiple(of: 250) {
                let text = expected.prefix(Int(time / 250) + 1).joined(separator: " ")
                tracker.observe(text, at: time)
                state.observeVolatile(text, id: id)
            }
            if let prefix = tracker.stableText(at: time, thresholdMilliseconds: 150) {
                state.observeStablePrefix(prefix, id: id)
            }
            if time > 0, time.isMultiple(of: 400) {
                var chunks = aggregator.append(state.commitSafeVolatile())
                if let chunk = aggregator.flush(reason: "live_400ms") { chunks.append(chunk) }
                delivered += chunks.flatMap { $0.text.split(separator: " ").map(String.init) }
                XCTAssertEqual(state.generation, id)
                XCTAssertEqual(state.commitSafeVolatile(), "")
            }
        }

        XCTAssertEqual(delivered, Array(expected.dropLast()))
        XCTAssertEqual(state.end(id, final: ""), expected.last)
        XCTAssertEqual(state.end(id, final: ""), "")
    }

    func testLiveTickRetainsRewrittenVolatileTail() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)
        state.observeVolatile("hoje vamos estudar", id: id)
        state.observeStablePrefix("hoje vamos estudar", id: id)
        state.observeVolatile("hoje vamos ler", id: id)
        XCTAssertEqual(state.commitSafeVolatile(), "hoje vamos")
        XCTAssertEqual(state.end(id, final: ""), "ler")
    }

    func testLegacyLiveTickRequiresAnotherRecognitionObservation() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)
        XCTAssertEqual(state.update("hoje vamos estudar", id: id), "")
        XCTAssertEqual(state.commitSafeVolatile(), "")
        XCTAssertEqual(state.commitSafeVolatile(), "")
        XCTAssertEqual(state.update("hoje vamos ler", id: id), "")
        XCTAssertEqual(state.commitSafeVolatile(), "hoje vamos")
        XCTAssertEqual(state.end(id, final: ""), "ler")
    }

    func testRevision() {
        var state = RecognitionPassState()
        let id = UUID()
        _ = state.begin(id)
        _ = state.update("eu quero testar esta aplicação", id: id)
        _ = state.update("eu quero testar esta app", id: id)
        XCTAssertEqual(state.end(id, final: ""), "eu quero testar esta app")
    }
    func testRestartIgnoresLateCallbacks() {
        var state = RecognitionPassState()
        let a = UUID(), b = UUID()
        _ = state.begin(a)
        _ = state.begin(b)
        XCTAssertEqual(state.update("antigo", id: a), "")
        XCTAssertEqual(state.end(a, final: "antigo"), "")
        XCTAssertEqual(state.generation, b)
    }
    func testPendingBoundary() {
        var state = RecognitionPassState()
        let a = UUID(), b = UUID()
        _ = state.begin(a)
        _ = state.update("última palavra", id: a)
        XCTAssertEqual(state.begin(b), "última palavra")
        XCTAssertEqual(state.begin(b), "")
    }

    func testNewUtteranceClosesPendingBeforeStartingNext() {
        var state = RecognitionPassState()
        let pass = UUID()
        _ = state.begin(pass)
        _ = state.update("obrigado pelas", id: pass)
        let previousTail = state.beginUtterance(pass)
        XCTAssertEqual(previousTail, "obrigado pelas")
        XCTAssertEqual(state.update("Senhora obrigada", id: pass), "")
        XCTAssertEqual(state.end(pass, final: "Senhora obrigada pela vossa ajuda"), "Senhora obrigada pela vossa ajuda")
    }

    func testRevisionDoesNotReemitDeliveredWords() {
        var state = RecognitionPassState()
        let pass = UUID()
        _ = state.begin(pass)
        _ = state.update("É", id: pass)
        _ = state.update("É quantos", id: pass)
        _ = state.update("É quantos sons que nós ouvimos", id: pass)
        _ = state.settle()
        let revised = state.update("É menino quantos são que nós ouvimos", id: pass)
        let delivered = ("É quantos sons que nós ouvimos " + revised)
            .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        XCTAssertEqual(delivered, ["É", "quantos", "sons", "que", "nós", "ouvimos", "menino", "são"])
    }

    func testLongContinuousLiveFlushKeepsAdvancingUntilStop() {
        var state = RecognitionPassState()
        var aggregator = SpeechChunkAggregator(minimumWords: 3, maximumWords: 6, pauseGrace: 0.35, maxTailAge: 0.45)
        let id = UUID()
        let words = (0..<240).map { "palavra\($0)" }
        var delivered: [String] = []
        _ = state.begin(id)

        for tick in stride(from: 0, through: 120_000, by: 400) {
            let count = min(words.count, tick / 500 + 1)
            let hypothesis = words.prefix(count).joined(separator: " ")
            state.observeVolatile(hypothesis, id: id)
            if count > 2 {
                state.observeStablePrefix(words.prefix(count - 2).joined(separator: " "), id: id)
            }
            let suffix = state.commitSafeVolatile()
            delivered.append(contentsOf: aggregator.append(suffix).flatMap { $0.text.split(separator: " ").map(String.init) })
            if let chunk = aggregator.flush(reason: "live_400ms") {
                delivered.append(contentsOf: chunk.text.split(separator: " ").map(String.init))
            }
        }

        XCTAssertGreaterThan(delivered.count, 200)
        XCTAssertEqual(delivered, Array(words.prefix(delivered.count)))
        let finalTail = state.end(id, final: "")
        XCTAssertLessThanOrEqual(finalTail.split(whereSeparator: { $0.isWhitespace }).count, 2)
        XCTAssertEqual(state.generation, nil)
    }

    func testInterpreterDeliveryStartsQuicklyWithTwoToFourWordChunks() {
        var state = RecognitionPassState()
        var tracker = VolatileStabilityTracker()
        var aggregator = SpeechChunkAggregator(minimumWords: 2, maximumWords: 4, pauseGrace: 0.20, maxTailAge: 0.35)
        let id = UUID()
        let words = (0..<120).map { "palavra\($0)" }
        var chunks: [SpeechChunk] = []
        var firstDelivery: Int?
        _ = state.begin(id)

        for now in stride(from: UInt64(0), through: 60_000, by: 25) {
            if now.isMultiple(of: 100) {
                let hypothesis = words.prefix(min(words.count, Int(now / 100) + 1)).joined(separator: " ")
                tracker.observe(hypothesis, at: now)
                state.observeVolatile(hypothesis, id: id)
            }
            if let stable = tracker.stableText(at: now, thresholdMilliseconds: 150) {
                state.observeStablePrefix(stable, id: id)
            }
            if now.isMultiple(of: 175) {
                let suffix = state.commitSafeVolatile()
                chunks.append(contentsOf: aggregator.append(suffix, now: Date(timeIntervalSince1970: Double(now) / 1000)))
                if aggregator.pendingWordCount >= 2, let chunk = aggregator.flush(reason: "live_175ms", now: Date(timeIntervalSince1970: Double(now) / 1000)) {
                    chunks.append(chunk)
                }
                if firstDelivery == nil, !chunks.isEmpty { firstDelivery = Int(now) }
            }
        }

        XCTAssertLessThanOrEqual(firstDelivery ?? Int.max, 800)
        XCTAssertGreaterThan(chunks.count, 20)
        XCTAssertTrue(chunks.allSatisfy { $0.wordCount >= 2 && $0.wordCount <= 4 })
        XCTAssertEqual(chunks.flatMap { $0.text.split(separator: " ").map(String.init) }, Array(words.prefix(chunks.reduce(0) { $0 + $1.wordCount })))
    }
}

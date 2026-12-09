import XCTest
@testable import ClearClassCore

final class ASRUtteranceDetectorTests: XCTestCase {
    func testRealSequenceCreatesNewUtterancesWithinOnePass() {
        var detector = ASRUtteranceDetector()
        let first = detector.observe("Também se tu quiseres buscar")
        let second = detector.observe("Se tu quiseres")
        let third = detector.observe("Imagens de")
        let fourth = detector.observe("Que cada uma")
        let fifth = detector.observe("Vamos tentar perceber")

        assertNew(first, reason: "first_utterance")
        assertNew(second, reason: "disconnected_text")
        assertNew(third, reason: "disconnected_text")
        assertNew(fourth, reason: "disconnected_text")
        assertNew(fifth, reason: "disconnected_text")
    }

    func testCumulativeRevisionStaysInSameUtterance() {
        var detector = ASRUtteranceDetector()
        guard case .new(let id, _) = detector.observe("Hoje estou a testar") else {
            return XCTFail("first observation must start an utterance")
        }
        guard case .same(let sameID) = detector.observe("Hoje estou a estudar") else {
            return XCTFail("common prefix revision must stay in the utterance")
        }
        XCTAssertEqual(id, sameID)
        guard case .same(let finalID) = detector.observe("Hoje estou a estudar matemática") else {
            return XCTFail("cumulative extension must stay in the utterance")
        }
        XCTAssertEqual(id, finalID)
    }

    func testIDsChangeForNewUtteranceButPassCanRemainTheSame() {
        var detector = ASRUtteranceDetector()
        guard case .new(let first, _) = detector.observe("primeira frase completa") else { return XCTFail() }
        guard case .new(let second, _) = detector.observe("segunda frase completa") else { return XCTFail() }
        XCTAssertNotEqual(first, second)
    }

    private func assertNew(_ transition: ASRUtteranceDetector.Transition, reason: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case .new(_, let actualReason) = transition else {
            return XCTFail("expected new utterance", file: file, line: line)
        }
        XCTAssertEqual(actualReason, reason, file: file, line: line)
    }
}

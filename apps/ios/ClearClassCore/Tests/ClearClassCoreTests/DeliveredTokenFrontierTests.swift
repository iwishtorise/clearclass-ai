import XCTest
@testable import ClearClassCore

final class DeliveredTokenFrontierTests: XCTestCase {
    func testPartialOverlapIsRemoved() {
        var f = DeliveredTokenFrontier(); let p = UUID()
        XCTAssertEqual(f.reconcile("Céu e o", passID: p), "Céu e o")
        XCTAssertEqual(f.reconcile("Céu e o chapéu o som", passID: p), "chapéu o som")
    }
    func testLongRevisionKeepsOnlyNewSuffix() {
        var f = DeliveredTokenFrontier(); let p = UUID()
        _ = f.reconcile("Hoje estou a testar", passID: p)
        XCTAssertEqual(f.reconcile("Hoje estou a testar o ClearClass porque quero", passID: p), "o ClearClass porque quero")
    }
    func testLegitimateRepeatedWordIsPreserved() {
        var f = DeliveredTokenFrontier(); let p = UUID()
        _ = f.reconcile("sim", passID: p)
        XCTAssertEqual(f.reconcile("sim sim", passID: p), "sim")
    }
    func testDifferentPassesHaveIndependentFrontiers() {
        var f = DeliveredTokenFrontier(); let a = UUID(); let b = UUID()
        _ = f.reconcile("sim", passID: a)
        XCTAssertEqual(f.reconcile("sim", passID: b), "sim")
    }
}

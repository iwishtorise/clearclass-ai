import XCTest
@testable import ClearClassCore

final class DuckingPolicyTests: XCTestCase {
    func testRequestedDuckingPolicy() {
        XCTAssertEqual(Policy.duckDepthPercent, 35)
        XCTAssertEqual(Policy.duckAttackMs, 150)
        XCTAssertEqual(Policy.duckReleaseMs, 350)
    }

    @MainActor
    func testDuckingIsEnabledByDefaultAndCanBeDisabledWithoutStoppingNoise() {
        let noise = NoiseGenerator()
        XCTAssertTrue(noise.duckingEnabled)
        noise.setDucked(true)
        XCTAssertTrue(noise.isDucked)
        noise.setDuckingEnabled(false)
        XCTAssertFalse(noise.isDucked)
        XCTAssertFalse(noise.duckingEnabled)
    }
}

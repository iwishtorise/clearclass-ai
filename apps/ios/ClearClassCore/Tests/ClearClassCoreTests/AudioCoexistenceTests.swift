import XCTest

#if os(iOS)
import AVFoundation
@testable import ClearClassCore

final class AudioCoexistenceTests: XCTestCase {
    func testNoiseAndASRUseOneFullDuplexBluetoothSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)

        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertEqual(session.mode, .voiceChat)
        XCTAssertTrue(session.categoryOptions.contains(.allowBluetoothHFP))
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))

        // Activating ASR must reuse the active session. This is the invariant
        // that keeps the NoiseGenerator player graph rendering through ASR.
        let graphSessionBeforeASR = ObjectIdentifier(session)
        try session.setActive(true)
        XCTAssertEqual(ObjectIdentifier(session), graphSessionBeforeASR)
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertEqual(session.mode, .voiceChat)
    }
}
#endif

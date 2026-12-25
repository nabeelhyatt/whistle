import XCTest
@testable import WhistleCore

final class ConductorMessageTests: XCTestCase {
    func testTranscriptAndNotesJoinedWithBlankLine() {
        XCTAssertEqual(ConductorMessage.compose(transcript: " said \n", notes: "typed "), "said\n\ntyped")
    }

    func testTranscriptOnly() {
        XCTAssertEqual(ConductorMessage.compose(transcript: "said", notes: " "), "said")
    }

    func testNotesOnly() {
        XCTAssertEqual(ConductorMessage.compose(transcript: "", notes: "typed"), "typed")
    }

    func testBothEmptyReturnsNil() {
        XCTAssertNil(ConductorMessage.compose(transcript: " ", notes: "\n"))
    }
}

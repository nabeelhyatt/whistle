import XCTest
@testable import WhistleCore

final class CaptureDestinationTests: XCTestCase {
    func testStorageValueRoundTripsBothCases() {
        for destination in [CaptureDestination.project(id: "p:1"), .conductor(sessionId: "s1")] {
            XCTAssertEqual(CaptureDestination(storageValue: destination.storageValue), destination)
        }
    }

    func testUnknownStorageValueDecodesToNil() {
        XCTAssertNil(CaptureDestination(storageValue: "other:1"))
        XCTAssertNil(CaptureDestination(storageValue: "project:"))
        XCTAssertNil(CaptureDestination(storageValue: ""))
    }
}

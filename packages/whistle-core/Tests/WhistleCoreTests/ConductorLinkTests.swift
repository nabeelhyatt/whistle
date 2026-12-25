import XCTest
@testable import WhistleCore

final class ConductorLinkTests: XCTestCase {
    private let uuid = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"

    func testParsesWorkspaceSessionLink() {
        XCTAssertEqual(
            ConductorLink.parse("conductor://workspace?id=w1&session=s1"),
            .success(.session(sessionId: "s1", workspaceId: "w1"))
        )
    }

    func testParsesBareSessionUUID() {
        XCTAssertEqual(ConductorLink.parse(uuid), .success(.session(sessionId: uuid, workspaceId: nil)))
    }

    func testTrimsWhitespaceAndQuotes() {
        XCTAssertEqual(ConductorLink.parse("  <\"\(uuid)\">\n"), .success(.session(sessionId: uuid, workspaceId: nil)))
    }

    func testConductorIdOnlyLinkIsRecognisedAndRejectedWithGuidance() {
        XCTAssertEqual(ConductorLink.parse("conductor://conductor?id=c1"), .success(.conductorIdOnly(conductorId: "c1")))
        XCTAssertTrue(ConductorLink.conductorIdOnlyGuidance.contains("doesn't identify its chat"))
    }

    func testRejectsOtherSchemesAndGarbage() {
        for raw in ["https://example.com?session=s", "conductor://workspace?id=w1", "hello", "conductor://other"] {
            XCTAssertEqual(ConductorLink.parse(raw), .failure(.unrecognized), raw)
        }
        XCTAssertEqual(ConductorLink.parse("  "), .failure(.empty))
    }
}

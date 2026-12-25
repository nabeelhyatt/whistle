import XCTest
@testable import WhistleCore

final class ConductorServerAddressTests: XCTestCase {
    private func normalized(_ raw: String) -> String? {
        try? ConductorServerAddress.normalize(raw).get().absoluteString
    }

    func testAcceptsLoopbackHostsWithPort() {
        for raw in ["http://127.0.0.1:5000/app-mcp", "http://localhost:5000/app-mcp", "http://[::1]:5000/app-mcp"] {
            XCTAssertEqual(normalized(raw), raw)
        }
    }

    func testRejectsNonLoopbackHost() {
        XCTAssertEqual(ConductorServerAddress.normalize("http://example.com:80/app-mcp"), .failure(.notLoopback))
        XCTAssertEqual(
            ConductorServerAddress.normalize("http://127.0.0.1:80@example.com:80/"), .failure(.notLoopback)
        )
        XCTAssertEqual(ConductorServerAddress.normalize("ftp://127.0.0.1:80"), .failure(.invalidURL))
    }

    func testRejectsMissingPort() {
        XCTAssertEqual(ConductorServerAddress.normalize("http://127.0.0.1/app-mcp"), .failure(.missingPort))
    }

    func testExtractsURLFromPastedClaudeMcpAddCommand() {
        XCTAssertEqual(
            normalized("claude mcp add --transport http conductor \"http://127.0.0.1:5000/app-mcp\" --scope user"),
            "http://127.0.0.1:5000/app-mcp"
        )
    }

    func testStripsTrailingSlash() {
        XCTAssertEqual(normalized("http://127.0.0.1:5000/app-mcp/"), "http://127.0.0.1:5000/app-mcp")
    }
}

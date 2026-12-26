import XCTest
@testable import WhistleCore

final class ConductorToolsTests: XCTestCase {
    func testSendSessionMessageArgumentsIncludeQueueModeAndMessageId() {
        let call = ConductorToolCall.sendMessage(sessionId: "s", messageId: "m", text: "hello")
        XCTAssertEqual(call.name, "SendSessionMessage")
        XCTAssertEqual(call.arguments, .object([
            "sessionId": .string("s"), "messageId": .string("m"),
            "message": .string("hello"), "mode": .string("queue"),
        ]))
    }

    func testGetSessionDecodesFromStructuredContentAndFromTextJSON() async throws {
        let url = "http://127.0.0.1:5000/app-mcp"
        let session = #"{"sessions":[{"id":"S1","title":"Planner","workspaceId":"w1","state":"idle"}]}"#
        let asText = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        let transport = FakeMCPHTTPTransport()
        transport.script(url, "initialize", .result("{}"))
        transport.script(
            url, "tools/call",
            .result("{\"structuredContent\":\(session)}"),
            .result("{\"content\":[{\"type\":\"text\",\"text\":\(asText)}]}")
        )
        let client = MCPClient(serverURL: URL(string: url)!, transport: transport, clientVersion: "1")
        let expected = ConductorSessionInfo(id: "S1", title: "Planner", workspaceId: "w1", state: "idle")

        for _ in 0..<2 {
            let result = try await client.callTool(name: "GetSessions", arguments: .null, accessToken: nil)
            XCTAssertEqual(try ConductorToolCall.session(id: "s1", from: result), expected)
        }
    }

    func testGetSessionReturnsNilWhenIdIsInMissingIds() throws {
        let missing: JSONValue = .object(["missingIds": .array([.string("s1")])])
        XCTAssertNil(try ConductorToolCall.session(id: "s1", from: missing))
        XCTAssertNil(try ConductorToolCall.session(id: "s1", from: .object(["items": .array([])])))
        XCTAssertThrowsError(try ConductorToolCall.session(id: "s1", from: .string("??")))
    }

    func testDiscoveryPrefersListingToolWhenPresent() {
        XCTAssertEqual(
            ConductorDiscovery.strategy(forToolNames: ["CreateConductor", "ListConductors"]),
            .listingTool("ListConductors")
        )
    }

    func testDiscoveryFallsBackToPasteLink() {
        XCTAssertEqual(ConductorDiscovery.strategy(forToolNames: ["CreateConductor", "ListSessions"]), .pasteLink)
    }

    func testMissingRequiredToolIsReported() {
        XCTAssertEqual(ConductorToolCall.missingRequiredTool(in: ["SendSessionMessage"]), "GetSessions")
        XCTAssertNil(ConductorToolCall.missingRequiredTool(in: ["GetSessions", "SendSessionMessage"]))
    }
}

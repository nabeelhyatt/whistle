import XCTest
@testable import WhistleCore

final class MCPClientTests: XCTestCase {
    private let url = "http://127.0.0.1:5000/app-mcp"
    private var transport: FakeMCPHTTPTransport!
    private var client: MCPClient!

    override func setUp() {
        transport = FakeMCPHTTPTransport()
        client = MCPClient(serverURL: URL(string: url)!, transport: transport, clientVersion: "9.9")
        transport.script(url, "initialize", .result(
            #"{"protocolVersion":"2025-03-26"}"#, headers: ["Mcp-Session-Id": "sess-1"]
        ))
    }

    private func call() async throws -> JSONValue {
        try await client.callTool(name: "T", arguments: .object([:]), accessToken: "tok")
    }

    func testInitializeSendsProtocolVersionAndStoresSessionIdAndNegotiatedVersion() async throws {
        transport.script(url, "tools/call", .result(#"{"content":[]}"#))
        _ = try await call()

        let initialize = try XCTUnwrap(transport.requests(to: url, "initialize").first)
        let params = FakeMCPHTTPTransport.rpcBody(of: initialize)?["params"]
        XCTAssertEqual(params?["protocolVersion"], .string("2025-06-18"))
        XCTAssertEqual(params?["clientInfo"]?["version"], .string("9.9"))
        XCTAssertNil(initialize.value(forHTTPHeaderField: "Mcp-Session-Id"))

        let toolCall = try XCTUnwrap(transport.requests(to: url, "tools/call").first)
        XCTAssertEqual(toolCall.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1")
        XCTAssertEqual(toolCall.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-03-26")
    }

    func testInitializedNotificationFollowsInitialize() async throws {
        try await client.initialize(accessToken: nil)
        let methods = transport.requests.map { FakeMCPHTTPTransport.rpcBody(of: $0)?["method"]?.stringValue }
        XCTAssertEqual(methods, ["initialize", "notifications/initialized"])
    }

    func testSubsequentRequestsCarrySessionIdProtocolVersionAndBearer() async throws {
        transport.script(url, "tools/call", .result(#"{"content":[]}"#))
        _ = try await call()
        _ = try await call()

        XCTAssertEqual(transport.requests(to: url, "initialize").count, 1)
        for request in transport.requests.dropFirst() {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-03-26")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
        }
    }

    func testAcceptHeaderListsJSONAndEventStream() async throws {
        try await client.initialize(accessToken: nil)
        XCTAssertEqual(
            transport.requests.first?.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream"
        )
    }

    func testCallToolDecodesJSONBody() async throws {
        transport.script(url, "tools/call", .result(#"{"content":[{"type":"text","text":"plain"}]}"#))
        let result = try await call()
        XCTAssertEqual(result, .string("plain"))
    }

    func testCallToolDecodesSSEBodyMatchingRequestId() async throws {
        // initialize takes id 1, so the call is id 2; the other message must be skipped.
        let body = """
        data: {"jsonrpc":"2.0","method":"notifications/message","params":{}}

        data: {"jsonrpc":"2.0","id":99,"result":{"structuredContent":{"n":0}}}

        data: {"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"n":2}}}


        """
        transport.script(url, "tools/call", .init(headers: ["Content-Type": "text/event-stream"], body: body))
        let result = try await call()
        XCTAssertEqual(result["n"], .int(2))
    }

    func testCallToolPrefersStructuredContentOverTextContent() async throws {
        transport.script(url, "tools/call", .result(
            #"{"content":[{"type":"text","text":"{\"n\":1}"}],"structuredContent":{"n":2}}"#
        ))
        let result = try await call()
        XCTAssertEqual(result["n"], .int(2))
    }

    func testToolResultWithIsErrorThrowsToolError() async {
        transport.script(url, "tools/call", .result(#"{"isError":true,"content":[{"type":"text","text":"boom"}]}"#))
        await assertThrows(MCPClientError.toolError("boom")) { _ = try await self.call() }
    }

    func testListToolsFollowsNextCursor() async throws {
        transport.script(
            url, "tools/list",
            .result(#"{"tools":[{"name":"A"}],"nextCursor":"p2"}"#),
            .result(#"{"tools":[{"name":"B"}]}"#)
        )
        let names = try await client.listTools(accessToken: nil)
        XCTAssertEqual(names, ["A", "B"])
        let second = transport.requests(to: url, "tools/list")[1]
        XCTAssertEqual(FakeMCPHTTPTransport.rpcBody(of: second)?["params"]?["cursor"], .string("p2"))
    }

    func test401ThrowsUnauthorizedWithChallenge() async {
        transport.script(url, "initialize", .status(401, headers: ["WWW-Authenticate": "Bearer x"]))
        await assertThrows(MCPClientError.unauthorized(challenge: "Bearer x")) { _ = try await self.call() }
    }

    func test404WithSessionReinitializesOnceAndRetries() async throws {
        transport.script(url, "tools/call", .status(404), .result(#"{"structuredContent":{"ok":true}}"#))
        let result = try await call()
        XCTAssertEqual(result["ok"], .bool(true))
        XCTAssertEqual(transport.requests(to: url, "initialize").count, 2)
        XCTAssertEqual(transport.requests(to: url, "tools/call").count, 2)
    }

    func testConnectionRefusedMapsToServerUnreachable() async {
        transport.script(url, "initialize", .failure(.cannotConnectToHost))
        await assertThrows(MCPClientError.serverUnreachable) { _ = try await self.call() }
    }
}

extension XCTestCase {
    func assertThrows<E: Error & Equatable>(
        _ expected: E,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "got \(error)", file: file, line: line)
        }
    }
}

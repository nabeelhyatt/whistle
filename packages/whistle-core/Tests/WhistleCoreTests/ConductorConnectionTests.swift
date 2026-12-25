import XCTest
@testable import WhistleCore

final class ConductorConnectionTests: XCTestCase {
    private let server = URL(string: "http://127.0.0.1:5000/app-mcp")!
    private var mcp: String { server.absoluteString }
    private let resourceURL = "http://127.0.0.1:5000/app-mcp/.well-known/oauth-protected-resource"
    private let metadataURL = "https://auth.example/.well-known/oauth-authorization-server"
    private let registerURL = "https://auth.example/register"
    private let tokenURL = "https://auth.example/token"
    private let now = Date(timeIntervalSince1970: 10_000)

    private var transport: FakeMCPHTTPTransport!
    private var browser: FakeOAuthBrowserFlow!
    private var store: InMemoryConductorCredentialStore!

    override func setUp() {
        transport = FakeMCPHTTPTransport()
        browser = FakeOAuthBrowserFlow()
        store = InMemoryConductorCredentialStore()
    }

    private func makeConnection() -> ConductorConnection {
        let now = now
        return ConductorConnection(
            transport: transport, browser: browser, credentialStore: store,
            clientVersion: "1.0", now: { now }
        )
    }

    private func scriptDiscovery(registration: Bool = true) {
        transport.script(
            mcp, "initialize",
            .status(401, headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(resourceURL)\""]),
            .result(#"{"protocolVersion":"2025-06-18"}"#)
        )
        transport.script(mcp, "tools/list", .result(#"{"tools":[{"name":"SendSessionMessage"},{"name":"GetSessions"}]}"#))
        transport.script(resourceURL, nil, .json(#"{"authorization_servers":["https://auth.example"]}"#))
        let register = registration ? #","registration_endpoint":"https://auth.example/register""# : ""
        transport.script(metadataURL, nil, .json(
            "{\"authorization_endpoint\":\"https://auth.example/authorize\",\"token_endpoint\":\"\(tokenURL)\"\(register)}"
        ))
        transport.script(registerURL, nil, .json(#"{"client_id":"new-client"}"#, status: 201))
        transport.script(tokenURL, nil, .json(#"{"access_token":"a1","refresh_token":"r1","expires_in":3600}"#))
    }

    /// Stored credentials plus a server that accepts calls.
    private func seed(expiresIn: TimeInterval = 3600, redirect: String = "http://127.0.0.1:47823/callback") throws {
        try store.save(ConductorCredentials(
            issuer: "https://auth.example",
            tokenEndpoint: URL(string: tokenURL)!,
            registration: OAuthClientRegistration(clientId: "old-client", redirectURI: redirect),
            tokens: ConductorOAuthTokens(
                accessToken: "a0", refreshToken: "r0", expiresAt: now.addingTimeInterval(expiresIn)
            )
        ))
    }

    private func scriptSession() {
        transport.script(mcp, "initialize", .result(#"{"protocolVersion":"2025-06-18"}"#))
        transport.script(mcp, "tools/list", .result(#"{"tools":[{"name":"SendSessionMessage"},{"name":"GetSessions"}]}"#))
        transport.script(mcp, "tools/call", .result(#"{"content":[]}"#))
        transport.script(tokenURL, nil, .json(#"{"access_token":"a1","expires_in":3600}"#))
    }

    private func send(_ connection: ConductorConnection) async throws {
        try await connection.sendMessage(serverURL: server, sessionId: "s", messageId: "m", text: "hi")
    }

    private func bearer(_ request: URLRequest) -> String? {
        request.value(forHTTPHeaderField: "Authorization")
    }

    func testConnectRunsDiscoveryRegistrationAuthorizeExchangeAndPersistsCredentials() async throws {
        scriptDiscovery()
        let names = try await makeConnection().connect(serverURL: server)

        XCTAssertEqual(names, ["SendSessionMessage", "GetSessions"])
        XCTAssertEqual(transport.requests(to: registerURL).count, 1)
        XCTAssertEqual(browser.authorizationURLs.count, 1)
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.registration.clientId, "new-client")
        XCTAssertEqual(saved.tokens?.accessToken, "a1")
        XCTAssertEqual(saved.resource, mcp)
        XCTAssertEqual(transport.requests(to: mcp, "tools/list").last.flatMap(bearer), "Bearer a1")
    }

    func testConnectReusesStoredClientRegistrationWhenRedirectURIMatches() async throws {
        scriptDiscovery()
        try seed()
        try await makeConnection().connect(serverURL: server)

        XCTAssertTrue(transport.requests(to: registerURL).isEmpty)
        XCTAssertEqual(try store.load()?.registration.clientId, "old-client")
    }

    func testConnectReRegistersWhenRedirectPortChanged() async throws {
        scriptDiscovery()
        try seed(redirect: "http://127.0.0.1:1/callback")
        try await makeConnection().connect(serverURL: server)

        XCTAssertEqual(try store.load()?.registration.clientId, "new-client")
    }

    func testConnectWithoutRegistrationEndpointThrowsRegistrationUnsupported() async {
        scriptDiscovery(registration: false)
        let connection = makeConnection()
        await assertThrows(ConductorConnectionError.registrationUnsupported) {
            try await connection.connect(serverURL: self.server)
        }
        XCTAssertEqual(browser.cancelCount, 1)
    }

    func testConnectWhenServerRefusesConnectionThrowsUnreachable() async {
        transport.script(mcp, "initialize", .failure(.cannotConnectToHost))
        let connection = makeConnection()
        await assertThrows(ConductorConnectionError.serverUnreachable) {
            try await connection.connect(serverURL: self.server)
        }
    }

    func testBrowserCancelLeavesStoreUntouched() async throws {
        scriptDiscovery()
        browser.authorizeError = ConductorConnectionError.signInCancelled
        let connection = makeConnection()
        await assertThrows(ConductorConnectionError.signInCancelled) {
            try await connection.connect(serverURL: self.server)
        }
        XCTAssertNil(try store.load())
    }

    func testExpiredTokenIsRefreshedBeforeCall() async throws {
        scriptSession()
        try seed(expiresIn: 10)
        try await send(makeConnection())

        XCTAssertEqual(transport.requests(to: tokenURL).count, 1)
        XCTAssertEqual(transport.requests(to: mcp, "tools/call").first.flatMap(bearer), "Bearer a1")
        XCTAssertEqual(try store.load()?.tokens?.refreshToken, "r0", "kept when none is reissued")
    }

    func testConcurrentCallsShareOneRefresh() async throws {
        try seed(expiresIn: 0)
        let gate = TestGate()
        var reply = FakeMCPHTTPTransport.Reply.json(#"{"access_token":"a1","expires_in":3600}"#)
        reply.gate = gate
        transport.script(tokenURL, nil, reply)
        let connection = makeConnection()

        let tasks = (0..<3).map { _ in Task { try await connection.validAccessToken() } }
        while await connection.refreshWaiterCount < 3 { await Task.yield() }
        await gate.open()

        for task in tasks {
            let token = try await task.value
            XCTAssertEqual(token, "a1")
        }
        XCTAssertEqual(transport.requests(to: tokenURL).count, 1)
    }

    func test401TriggersOneRefreshAndRetry() async throws {
        scriptSession()
        transport.script(mcp, "tools/call", .status(401), .result(#"{"content":[]}"#))
        try seed()
        try await send(makeConnection())

        XCTAssertEqual(transport.requests(to: tokenURL).count, 1)
        XCTAssertEqual(transport.requests(to: mcp, "tools/call").map(bearer), ["Bearer a0", "Bearer a1"])
    }

    func testSecond401ClearsTokensAndThrowsReauthRequired() async throws {
        scriptSession()
        transport.script(mcp, "tools/call", .status(401))
        try seed()
        let connection = makeConnection()

        await assertThrows(ConductorConnectionError.reauthRequired) { try await self.send(connection) }
        XCTAssertNil(try store.load()?.tokens)
        XCTAssertEqual(transport.requests(to: tokenURL).count, 1)
    }

    func testRefreshInvalidGrantClearsTokensButKeepsRegistration() async throws {
        try seed(expiresIn: 0)
        transport.script(tokenURL, nil, .json(#"{"error":"invalid_grant"}"#, status: 400))
        let connection = makeConnection()

        await assertThrows(ConductorConnectionError.reauthRequired) {
            _ = try await connection.validAccessToken()
        }
        XCTAssertNil(try store.load()?.tokens)
        XCTAssertEqual(try store.load()?.registration.clientId, "old-client")
    }

    func testRefreshNetworkFailureDoesNotClearTokens() async throws {
        try seed(expiresIn: 0)
        transport.script(tokenURL, nil, .failure(.notConnectedToInternet))
        let connection = makeConnection()

        await assertThrows(ConductorConnectionError.serverUnreachable) {
            _ = try await connection.validAccessToken()
        }
        XCTAssertEqual(try store.load()?.tokens?.accessToken, "a0")
    }

    func testDisconnectClearsStore() async throws {
        try seed()
        let connection = makeConnection()
        try await connection.disconnect()

        XCTAssertNil(try store.load())
        await assertThrows(ConductorConnectionError.notConnected) {
            _ = try await connection.validAccessToken()
        }
    }
}

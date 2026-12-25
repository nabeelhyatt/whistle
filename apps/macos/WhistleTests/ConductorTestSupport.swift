// ConductorTestSupport.swift
// App-target fakes for the Conductor seams (core's test fakes aren't
// exported). No sockets, browser or Keychain.

import Foundation
@testable import Whistle
@testable import WhistleCore

/// Answers MCP and OAuth requests by URL path and JSON-RPC method.
final class FakeConductorTransport: MCPHTTPTransport, @unchecked Sendable {
    var isUnreachable = false
    /// Rejects MCP calls without a token (starts OAuth on connect).
    var requiresAuth = false
    /// Rejects MCP calls even with a token.
    var rejectsTokens = false
    var sessions: [String: String] = ["sess-1": "Whistle Conductor"]

    private let lock = NSLock()
    private var recordedMethods: [String] = []

    var methods: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedMethods
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if isUnreachable { throw URLError(.cannotConnectToHost) }
        let url = request.url!
        let body = request.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        let method = body?["method"]?.stringValue

        func reply(_ status: Int, _ text: String = "{}") -> (Data, HTTPURLResponse) {
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(text.utf8), response)
        }

        if url.path.contains("oauth-protected-resource") {
            return reply(200, #"{"authorization_servers":["https://auth.example"]}"#)
        }
        if url.path.contains("oauth-authorization-server") {
            return reply(200, #"{"authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","registration_endpoint":"https://auth.example/register"}"#)
        }
        if url.path == "/register" { return reply(201, #"{"client_id":"client"}"#) }
        if url.path == "/token" { return reply(400, #"{"error":"invalid_grant"}"#) }

        guard let method else { return reply(404) }
        record(method)
        if rejectsTokens || (requiresAuth && request.value(forHTTPHeaderField: "Authorization") == nil) {
            return reply(401)
        }
        guard case let .int(id)? = body?["id"] else { return reply(202) }

        let result: String
        switch method {
        case "initialize":
            result = #"{"protocolVersion":"2025-06-18"}"#
        case "tools/list":
            result = #"{"tools":[{"name":"SendSessionMessage"},{"name":"GetSessions"}]}"#
        case "tools/call" where body?["params"]?["name"]?.stringValue == "GetSessions":
            let asked = body?["params"]?["arguments"]?["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let found = asked.compactMap { id in
                sessions[id].map { "{\"id\":\"\(id)\",\"title\":\"\($0)\"}" }
            }
            let missing = asked.filter { sessions[$0] == nil }.map { "\"\($0)\"" }
            result = "{\"structuredContent\":{\"sessions\":[\(found.joined(separator: ","))],"
                + "\"missingIds\":[\(missing.joined(separator: ","))]}}"
        default:
            result = #"{"content":[]}"#
        }
        return reply(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}")
    }

    private func record(_ method: String) {
        lock.lock(); defer { lock.unlock() }
        recordedMethods.append(method)
    }
}

/// Parks in `authorize` until cancelled.
final class SuspendingBrowserFlow: OAuthBrowserFlow, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?

    var isAuthorizing: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuation != nil
    }

    func prepare() async throws -> URL { URL(string: "http://127.0.0.1:47823/callback")! }

    func authorize(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock(); defer { lock.unlock() }
            self.continuation = continuation
        }
    }

    func cancel() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: ConductorConnectionError.signInCancelled)
    }
}

final class CountingCredentialStore: ConductorCredentialStore, @unchecked Sendable {
    private let inner: InMemoryConductorCredentialStore
    private let lock = NSLock()
    private var loads = 0

    var loadCount: Int {
        lock.lock(); defer { lock.unlock() }
        return loads
    }

    init(_ credentials: ConductorCredentials? = nil) {
        inner = InMemoryConductorCredentialStore(credentials)
    }

    func load() throws -> ConductorCredentials? {
        lock.lock(); loads += 1; lock.unlock()
        return try inner.load()
    }

    func save(_ credentials: ConductorCredentials) throws { try inner.save(credentials) }
    func clear() throws { try inner.clear() }
    /// Reads without counting.
    func peek() -> ConductorCredentials? { try? inner.load() }
}

enum ConductorFixtures {
    static let address = "http://127.0.0.1:5000/app-mcp"
    static let target = ConductorTarget(sessionId: "sess-1", name: "Whistle Conductor")

    static var credentials: ConductorCredentials {
        ConductorCredentials(
            issuer: "https://auth.example",
            tokenEndpoint: URL(string: "https://auth.example/token")!,
            registration: OAuthClientRegistration(clientId: "client", redirectURI: "http://127.0.0.1:47823/callback"),
            tokens: ConductorOAuthTokens(
                accessToken: "a0", refreshToken: "r0", expiresAt: Date().addingTimeInterval(3600)
            )
        )
    }

    static var connectedSettings: ConductorSettings {
        ConductorSettings(
            serverURL: URL(string: address), targets: [target], defaultTargetId: target.id, hasConnected: true
        )
    }

    @MainActor
    static func controller(
        transport: FakeConductorTransport = FakeConductorTransport(),
        settings: ConductorSettingsStoring = InMemoryConductorSettingsStore(),
        credentials: ConductorCredentialStore = InMemoryConductorCredentialStore(),
        browser: OAuthBrowserFlow = SuspendingBrowserFlow()
    ) -> ConductorController {
        ConductorController(
            settingsStore: settings,
            credentialStore: credentials,
            browser: browser,
            transport: transport,
            clientVersion: "1.0"
        )
    }
}

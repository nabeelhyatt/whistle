// ConductorConnection.swift
// Owns the OAuth connection to a local Conductor and its MCP session. The
// credential store is only read when a call needs it, never at init.

import Foundation

/// The browser half of sign-in. The app implements it with a loopback
/// listener.
public protocol OAuthBrowserFlow: Sendable {
    /// Readies the redirect endpoint and returns its URI.
    func prepare() async throws -> URL
    /// Opens `url` and returns the callback URL. Throws
    /// `ConductorConnectionError.signInCancelled` / `.signInTimedOut`.
    func authorize(_ url: URL) async throws -> URL
    /// Releases the endpoint; a no-op when nothing is in flight.
    func cancel()
}

public enum ConductorConnectionError: Error, Equatable, Sendable {
    case serverUnreachable
    case remoteControlDisabled
    case discoveryFailed(String)
    case registrationUnsupported
    case signInCancelled
    case signInTimedOut
    case authorizationFailed(String)
    case notConnected
    case reauthRequired
    case toolUnavailable(String)
    case toolError(String)
    case server(String)
}

public actor ConductorConnection {
    private let transport: any MCPHTTPTransport
    private let browser: any OAuthBrowserFlow
    private let store: any ConductorCredentialStore
    private let clientVersion: String
    private let now: @Sendable () -> Date

    private var credentials: ConductorCredentials?
    private var hasLoadedCredentials = false
    /// Bumped by connect/disconnect so a late refresh can't overwrite them.
    private var generation = 0
    private var refreshTask: Task<String, Error>?
    /// Callers awaiting the in-flight refresh (observed by tests).
    private(set) var refreshWaiterCount = 0

    private var client: MCPClient?
    private var clientURL: URL?
    private var toolNames: [String]?
    /// Set when a server accepted an unauthenticated connect.
    private var openServerURL: URL?

    public init(
        transport: any MCPHTTPTransport = URLSessionMCPTransport(),
        browser: any OAuthBrowserFlow,
        credentialStore: any ConductorCredentialStore,
        clientVersion: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.browser = browser
        store = credentialStore
        self.clientVersion = clientVersion
        self.now = now
    }

    // MARK: - Connect / disconnect

    /// Discovery, registration, browser sign-in and token exchange, then a
    /// `tools/list` as proof of life. Returns the tool names.
    @discardableResult
    public func connect(serverURL: URL) async throws -> [String] {
        resetSession()
        let client = client(for: serverURL)
        let challenge: String?
        do {
            try await client.initialize(accessToken: nil)
            let names = try await client.listTools(accessToken: nil)
            openServerURL = serverURL
            toolNames = names
            return names
        } catch let MCPClientError.unauthorized(value) {
            challenge = value
        } catch {
            throw Self.map(error)
        }

        let resourceMetadata = try await fetchFirst(
            OAuthDiscovery.protectedResourceCandidates(serverURL: serverURL, challenge: challenge),
            what: "protected resource metadata",
            decode: OAuthDiscovery.decodeProtectedResource
        )
        let issuer = resourceMetadata.authorizationServers[0]
        guard let issuerURL = URL(string: issuer) else {
            throw ConductorConnectionError.discoveryFailed("Invalid authorization server URL")
        }
        let metadata = try await fetchFirst(
            OAuthDiscovery.authorizationServerCandidates(issuer: issuerURL),
            what: "authorization server metadata",
            decode: OAuthDiscovery.decodeAuthorizationServer
        )
        guard metadata.supportsS256 else {
            throw ConductorConnectionError.discoveryFailed("Authorization server does not support S256")
        }

        let resource = resourceMetadata.resource ?? serverURL.absoluteString
        do {
            try Task.checkCancellation()
            let redirectURI = try await browser.prepare().absoluteString
            let registration = try await registration(issuer: issuer, metadata: metadata, redirectURI: redirectURI)

            let pkce = PKCE()
            let state = PKCE().verifier
            guard let authorizationURL = OAuthRequests.authorizationURL(
                endpoint: metadata.authorizationEndpoint,
                clientId: registration.clientId,
                redirectURI: redirectURI,
                codeChallenge: pkce.challenge,
                state: state,
                scope: OAuthRequests.scope(
                    supported: metadata.scopesSupported ?? resourceMetadata.scopesSupported
                ),
                resource: resource
            ) else {
                throw ConductorConnectionError.discoveryFailed("Invalid authorization endpoint")
            }

            try Task.checkCancellation()
            let callback = try await browser.authorize(authorizationURL)
            let code = try OAuthCallback.parse(callback, expectedState: state).get()

            let (data, response) = try await postForm(
                metadata.tokenEndpoint,
                body: OAuthRequests.codeExchangeBody(
                    code: code,
                    redirectURI: redirectURI,
                    clientId: registration.clientId,
                    codeVerifier: pkce.verifier,
                    resource: resource
                )
            )
            guard response.statusCode == 200 else {
                throw ConductorConnectionError.authorizationFailed(
                    Self.oauthError(data) ?? "Token exchange failed (HTTP \(response.statusCode))"
                )
            }
            let new = ConductorCredentials(
                issuer: issuer,
                tokenEndpoint: metadata.tokenEndpoint,
                resource: resource,
                registration: registration,
                tokens: try OAuthRequests.decodeTokens(data, now: now())
            )
            try store.save(new)
            generation += 1
            credentials = new
            hasLoadedCredentials = true
        } catch {
            browser.cancel()
            switch error {
            case is ConductorConnectionError:
                throw error
            case is CancellationError:
                throw ConductorConnectionError.signInCancelled
            case let OAuthCallbackError.server(code, description):
                throw ConductorConnectionError.authorizationFailed(description ?? code)
            default:
                throw ConductorConnectionError.authorizationFailed(String(describing: error))
            }
        }

        return try await withAuthorization(serverURL: serverURL) { client, token in
            try await client.initialize(accessToken: token)
            return try await self.loadToolNames(client, token: token)
        }
    }

    /// Aborts a sign-in that is waiting on the browser.
    public nonisolated func cancelConnect() {
        browser.cancel()
    }

    public func disconnect() throws {
        generation += 1
        credentials = nil
        hasLoadedCredentials = false
        resetSession()
        try store.clear()
    }

    // MARK: - Calls

    /// Cheap `initialize`, to surface unreachable / reauth early.
    public func prepare(serverURL: URL) async throws {
        try await withAuthorization(serverURL: serverURL) { client, token in
            try await client.initialize(accessToken: token)
        }
    }

    public func sendMessage(serverURL: URL, sessionId: String, messageId: String, text: String) async throws {
        _ = try await callTool(
            .sendMessage(sessionId: sessionId, messageId: messageId, text: text), serverURL: serverURL
        )
    }

    /// `nil` when Conductor doesn't know the session.
    public func getSession(serverURL: URL, id: String) async throws -> ConductorSessionInfo? {
        let result = try await callTool(.getSessions(ids: [id]), serverURL: serverURL)
        return try ConductorToolCall.session(id: id, from: result)
    }

    // MARK: - Tokens

    public func validAccessToken() async throws -> String {
        try loadCredentialsIfNeeded()
        guard let credentials else { throw ConductorConnectionError.notConnected }
        guard let tokens = credentials.tokens else { throw ConductorConnectionError.reauthRequired }
        guard tokens.isExpired(now: now()) else { return tokens.accessToken }
        return try await refresh(replacing: tokens.accessToken)
    }

    /// Single-flight. Returns the current token without refreshing if another
    /// caller already replaced `stale`.
    private func refresh(replacing stale: String) async throws -> String {
        if let current = credentials?.tokens?.accessToken, current != stale {
            return current
        }
        let task: Task<String, Error>
        if let refreshTask {
            task = refreshTask
        } else {
            task = Task {
                defer { refreshTask = nil }
                return try await performRefresh()
            }
            refreshTask = task
        }
        refreshWaiterCount += 1
        defer { refreshWaiterCount -= 1 }
        return try await task.value
    }

    private func performRefresh() async throws -> String {
        guard var current = credentials, let tokens = current.tokens else {
            throw ConductorConnectionError.reauthRequired
        }
        guard let refreshToken = tokens.refreshToken else {
            try clearTokens()
            throw ConductorConnectionError.reauthRequired
        }
        let startedAt = generation
        let (data, response) = try await postForm(
            current.tokenEndpoint,
            body: OAuthRequests.refreshBody(
                refreshToken: refreshToken,
                clientId: current.registration.clientId,
                resource: current.resource
            )
        )
        guard startedAt == generation else { throw ConductorConnectionError.reauthRequired }

        if response.statusCode == 200 {
            var new = try OAuthRequests.decodeTokens(data, now: now())
            new.refreshToken = new.refreshToken ?? refreshToken
            current.tokens = new
            credentials = current
            try store.save(current)
            return new.accessToken
        }
        switch Self.oauthError(data) {
        case "invalid_grant":
            try clearTokens()
            throw ConductorConnectionError.reauthRequired
        case "invalid_client":
            // The registration itself is gone; keeping it would break reconnect.
            try disconnect()
            throw ConductorConnectionError.reauthRequired
        default:
            throw ConductorConnectionError.server("Token refresh failed (HTTP \(response.statusCode))")
        }
    }

    private func loadCredentialsIfNeeded() throws {
        guard !hasLoadedCredentials else { return }
        credentials = try store.load()
        hasLoadedCredentials = true
    }

    private func clearTokens() throws {
        guard var current = credentials else { return }
        current.tokens = nil
        credentials = current
        try store.save(current)
    }

    // MARK: - Plumbing

    private func callTool(_ call: ConductorToolCall, serverURL: URL) async throws -> JSONValue {
        try await withAuthorization(serverURL: serverURL) { client, token in
            var names: [String]
            if let cached = await self.toolNames {
                names = cached
            } else {
                names = try await self.loadToolNames(client, token: token)
            }
            if let missing = ConductorToolCall.missingRequiredTool(in: names) {
                await self.forgetToolNames()
                throw ConductorConnectionError.toolUnavailable(missing)
            }
            return try await client.callTool(name: call.name, arguments: call.arguments, accessToken: token)
        }
    }

    private func loadToolNames(_ client: MCPClient, token: String?) async throws -> [String] {
        let names = try await client.listTools(accessToken: token)
        toolNames = names
        return names
    }

    private func forgetToolNames() {
        toolNames = nil
    }

    /// Runs `operation` with a valid token; one 401 -> refresh -> retry.
    private func withAuthorization<T: Sendable>(
        serverURL: URL,
        _ operation: @Sendable (MCPClient, String?) async throws -> T
    ) async throws -> T {
        let client = client(for: serverURL)
        let token = openServerURL == serverURL ? nil : try await validAccessToken()
        do {
            do {
                return try await operation(client, token)
            } catch MCPClientError.unauthorized {
                guard let token else { throw ConductorConnectionError.reauthRequired }
                let fresh = try await refresh(replacing: token)
                do {
                    return try await operation(client, fresh)
                } catch MCPClientError.unauthorized {
                    if credentials?.tokens?.accessToken == fresh {
                        try clearTokens()
                    }
                    throw ConductorConnectionError.reauthRequired
                }
            }
        } catch {
            throw Self.map(error)
        }
    }

    private func client(for serverURL: URL) -> MCPClient {
        if let client, clientURL == serverURL { return client }
        let new = MCPClient(serverURL: serverURL, transport: transport, clientVersion: clientVersion)
        client = new
        clientURL = serverURL
        toolNames = nil
        return new
    }

    private func resetSession() {
        client = nil
        clientURL = nil
        toolNames = nil
        openServerURL = nil
    }

    private func registration(
        issuer: String,
        metadata: AuthorizationServerMetadata,
        redirectURI: String
    ) async throws -> OAuthClientRegistration {
        if let stored = try? store.load(), stored.issuer == issuer, stored.registration.redirectURI == redirectURI {
            return stored.registration
        }
        guard let endpoint = metadata.registrationEndpoint else {
            throw ConductorConnectionError.registrationUnsupported
        }
        var request = URLRequest(url: endpoint, timeoutInterval: MCPClient.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try OAuthRequests.registrationBody(redirectURI: redirectURI)
        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw ConductorConnectionError.authorizationFailed(
                Self.oauthError(data) ?? "Client registration failed (HTTP \(response.statusCode))"
            )
        }
        return OAuthClientRegistration(
            clientId: try OAuthRequests.decodeClientId(registrationResponse: data),
            redirectURI: redirectURI
        )
    }

    /// First candidate that answers 200 with a decodable document.
    private func fetchFirst<T>(
        _ candidates: [URL],
        what: String,
        decode: (Data) throws -> T
    ) async throws -> T {
        for url in candidates {
            var request = URLRequest(url: url, timeoutInterval: MCPClient.requestTimeout)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await transport.send(request),
                  response.statusCode == 200,
                  let document = try? decode(data)
            else { continue }
            return document
        }
        throw ConductorConnectionError.discoveryFailed("Couldn't load \(what)")
    }

    private func postForm(_ url: URL, body: Data) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: MCPClient.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch is URLError {
            throw ConductorConnectionError.serverUnreachable
        }
    }

    private static func oauthError(_ data: Data) -> String? {
        (try? JSONDecoder().decode(JSONValue.self, from: data))?["error"]?.stringValue
    }

    private static func map(_ error: Error) -> Error {
        guard let error = error as? MCPClientError else { return error }
        switch error {
        case .unauthorized: return ConductorConnectionError.reauthRequired
        case .serverUnreachable: return ConductorConnectionError.serverUnreachable
        case .http(status: 403, body: _), .http(status: 404, body: _):
            return ConductorConnectionError.remoteControlDisabled
        case let .http(status, body): return ConductorConnectionError.server("HTTP \(status): \(body)")
        case let .rpc(rpcError): return ConductorConnectionError.server(rpcError.message)
        case let .toolError(text): return ConductorConnectionError.toolError(text)
        case let .invalidResponse(text): return ConductorConnectionError.server(text)
        }
    }
}

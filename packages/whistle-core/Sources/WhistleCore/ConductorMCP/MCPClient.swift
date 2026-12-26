// MCPClient.swift
// Minimal MCP Streamable HTTP client: initialize, tools/list, tools/call.
// Responses are buffered, not streamed: the server closes a POST's stream
// after sending its response.

import Foundation

public protocol MCPHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionMCPTransport: MCPHTTPTransport {
    private let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

public enum MCPClientError: Error, Equatable, Sendable {
    /// HTTP 401; `challenge` is the raw `WWW-Authenticate` value.
    case unauthorized(challenge: String?)
    case serverUnreachable
    case http(status: Int, body: String)
    case rpc(MCPRPCError)
    case toolError(String)
    case invalidResponse(String)
}

public actor MCPClient {
    public static let protocolVersion = "2025-06-18"
    static let requestTimeout: TimeInterval = 30

    private let serverURL: URL
    private let transport: any MCPHTTPTransport
    private let clientVersion: String

    private var nextId = 0
    private var sessionId: String?
    private var negotiatedVersion: String?

    public init(serverURL: URL, transport: any MCPHTTPTransport, clientVersion: String) {
        self.serverURL = serverURL
        self.transport = transport
        self.clientVersion = clientVersion
    }

    /// (Re)starts the MCP session. Other calls do this lazily.
    public func initialize(accessToken: String?) async throws {
        sessionId = nil
        negotiatedVersion = nil
        let params: JSONValue = .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Whistle"), "version": .string(clientVersion)]),
        ])
        let (result, response) = try await rpc("initialize", params: params, accessToken: accessToken)
        sessionId = response.value(forHTTPHeaderField: "Mcp-Session-Id")
        let version = result["protocolVersion"]?.stringValue ?? Self.protocolVersion
        negotiatedVersion = version
        do {
            let notification = MCPRequest(id: nil, method: "notifications/initialized")
            _ = try await post(notification, accessToken: accessToken)
        } catch {
            sessionId = nil
            negotiatedVersion = nil
            throw error
        }
    }

    public func listTools(accessToken: String?) async throws -> [String] {
        var names: [String] = []
        var cursor: String?
        repeat {
            let params = cursor.map { JSONValue.object(["cursor": .string($0)]) }
            let result = try await call("tools/list", params: params, accessToken: accessToken)
            guard let tools = result["tools"]?.arrayValue else {
                throw MCPClientError.invalidResponse("tools/list returned no tools array")
            }
            names += tools.compactMap { $0["name"]?.stringValue }
            let next = result["nextCursor"]?.stringValue
            cursor = next == cursor ? nil : next
        } while cursor != nil
        return names
    }

    public func callTool(name: String, arguments: JSONValue, accessToken: String?) async throws -> JSONValue {
        let params: JSONValue = .object(["name": .string(name), "arguments": arguments])
        let result = try await call("tools/call", params: params, accessToken: accessToken)
        let texts = (result["content"]?.arrayValue ?? [])
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }

        if result["isError"]?.boolValue == true {
            throw MCPClientError.toolError(texts.joined(separator: "\n"))
        }
        if let structured = result["structuredContent"], structured != .null {
            return structured
        }
        guard let text = texts.first else { return .null }
        return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
    }

    // MARK: - Plumbing

    /// A request inside a session: initializes lazily, and re-initializes
    /// once if the server has dropped the session (404).
    private func call(_ method: String, params: JSONValue?, accessToken: String?) async throws -> JSONValue {
        if negotiatedVersion == nil {
            try await initialize(accessToken: accessToken)
        }
        let usedSession = sessionId
        do {
            return try await rpc(method, params: params, accessToken: accessToken).0
        } catch MCPClientError.http(status: 404, body: _) where usedSession != nil {
            try await initialize(accessToken: accessToken)
            return try await rpc(method, params: params, accessToken: accessToken).0
        }
    }

    private func rpc(
        _ method: String,
        params: JSONValue?,
        accessToken: String?
    ) async throws -> (JSONValue, HTTPURLResponse) {
        nextId += 1
        let id = nextId
        let (data, response) = try await post(
            MCPRequest(id: id, method: method, params: params), accessToken: accessToken
        )
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let payloads = contentType.contains("text/event-stream") ? SSEParser.dataPayloads(from: data) : [data]
        let message = payloads
            .compactMap { try? JSONDecoder().decode(MCPResponse.self, from: $0) }
            .first { $0.id == .int(id) && ($0.result != nil || $0.error != nil) }

        guard let message else {
            throw MCPClientError.invalidResponse("No JSON-RPC response for \(method)")
        }
        if let error = message.error {
            throw MCPClientError.rpc(error)
        }
        return (message.result ?? .null, response)
    }

    private func post(_ message: MCPRequest, accessToken: String?) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: serverURL, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if message.method != "initialize" {
            if let sessionId {
                request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
            }
            if let negotiatedVersion {
                request.setValue(negotiatedVersion, forHTTPHeaderField: "MCP-Protocol-Version")
            }
        }
        request.httpBody = try JSONEncoder().encode(message)

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError where Self.unreachableCodes.contains(error.code) {
            throw MCPClientError.serverUnreachable
        }

        switch response.statusCode {
        case 200..<300:
            return (data, response)
        case 401:
            throw MCPClientError.unauthorized(challenge: response.value(forHTTPHeaderField: "WWW-Authenticate"))
        default:
            throw MCPClientError.http(
                status: response.statusCode,
                body: String(String(decoding: data, as: UTF8.self).prefix(200))
            )
        }
    }

    static let unreachableCodes: Set<URLError.Code> = [
        .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .timedOut,
    ]
}

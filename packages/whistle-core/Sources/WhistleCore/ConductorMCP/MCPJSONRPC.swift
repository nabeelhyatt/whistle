// MCPJSONRPC.swift
// JSON-RPC 2.0 envelopes used by the MCP Streamable HTTP transport.

import Foundation

/// A request, or (with `id == nil`) a notification.
public struct MCPRequest: Encodable, Equatable, Sendable {
    public let jsonrpc = "2.0"
    public var id: Int?
    public var method: String
    public var params: JSONValue?

    public init(id: Int?, method: String, params: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, method, params
    }
}

public struct MCPRPCError: Error, Codable, Equatable, Sendable {
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public struct MCPResponse: Decodable, Equatable, Sendable {
    public var id: JSONValue?
    public var result: JSONValue?
    public var error: MCPRPCError?
}

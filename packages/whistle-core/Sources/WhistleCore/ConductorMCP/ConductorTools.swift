// ConductorTools.swift
// Everything that depends on Conductor's MCP tool names and shapes. Edit this
// file once the real tool list is known.

import Foundation

public struct ConductorSessionInfo: Equatable, Sendable {
    public var id: String
    public var title: String?
    public var workspaceId: String?
    public var state: String?

    public init(id: String, title: String? = nil, workspaceId: String? = nil, state: String? = nil) {
        self.id = id
        self.title = title
        self.workspaceId = workspaceId
        self.state = state
    }
}

/// A saved Conductor chat that captures can be sent to.
public struct ConductorTarget: Codable, Identifiable, Equatable, Sendable {
    public var sessionId: String
    public var workspaceId: String?
    public var name: String

    public var id: String { sessionId }

    public init(sessionId: String, workspaceId: String? = nil, name: String) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.name = name
    }
}

public enum ConductorToolCall: Equatable, Sendable {
    case sendMessage(sessionId: String, messageId: String, text: String)
    case getSessions(ids: [String])

    private static let sendSessionMessage = "SendSessionMessage"
    private static let getSessionsName = "GetSessions"
    public static let requiredToolNames = [sendSessionMessage, getSessionsName]

    public var name: String {
        switch self {
        case .sendMessage: return Self.sendSessionMessage
        case .getSessions: return Self.getSessionsName
        }
    }

    public var arguments: JSONValue {
        switch self {
        case let .sendMessage(sessionId, messageId, text):
            return .object([
                "sessionId": .string(sessionId),
                "messageId": .string(messageId),
                "message": .string(text),
                // Never steer: a new idea shouldn't derail a running turn.
                "mode": .string("queue"),
            ])
        case let .getSessions(ids):
            return .object(["ids": .array(ids.map(JSONValue.string))])
        }
    }

    public static func missingRequiredTool(in toolNames: [String]) -> String? {
        requiredToolNames.first { !toolNames.contains($0) }
    }

    /// Decodes a `GetSessions` result. `nil` when `id` isn't there.
    public static func session(id: String, from result: JSONValue) throws -> ConductorSessionInfo? {
        func matches(_ value: JSONValue?) -> Bool {
            value?.stringValue?.caseInsensitiveCompare(id) == .orderedSame
        }
        if result["missingIds"]?.arrayValue?.contains(where: { matches($0) }) == true {
            return nil
        }
        guard let sessions = result["sessions"]?.arrayValue ?? result["items"]?.arrayValue ?? result.arrayValue
        else {
            throw ConductorConnectionError.server("Unexpected GetSessions response")
        }
        guard let session = sessions.first(where: { matches($0["id"]) }),
              let sessionId = session["id"]?.stringValue
        else { return nil }
        return ConductorSessionInfo(
            id: sessionId,
            title: session["title"]?.stringValue ?? session["name"]?.stringValue,
            workspaceId: session["workspaceId"]?.stringValue,
            state: session["state"]?.stringValue
        )
    }
}

public enum ConductorDiscovery {
    public enum Strategy: Equatable, Sendable {
        case listingTool(String)
        case pasteLink
    }

    public static func strategy(forToolNames names: [String]) -> Strategy {
        let listing = names.first {
            let name = $0.lowercased()
            return name.contains("conductor") && (name.hasPrefix("list") || name.hasPrefix("get"))
        }
        return listing.map(Strategy.listingTool) ?? .pasteLink
    }
}

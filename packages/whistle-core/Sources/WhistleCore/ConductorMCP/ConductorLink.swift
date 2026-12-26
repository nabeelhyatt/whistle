// ConductorLink.swift
// Parses what a user pastes to identify a Conductor chat.

import Foundation

public enum ConductorLink {
    public enum Parsed: Equatable, Sendable {
        case session(sessionId: String, workspaceId: String?)
        /// Names the Conductor but not its chat; nothing can resolve it yet.
        case conductorIdOnly(conductorId: String)
    }

    public enum ParseError: Error, Equatable, Sendable {
        case empty
        case unrecognized
    }

    public static let conductorIdOnlyGuidance =
        "That link opens the Conductor but doesn't identify its chat. " +
        "In Conductor, copy the link to the Conductor's chat instead."

    public static func parse(_ raw: String) -> Result<Parsed, ParseError> {
        let wrappers = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'`<>\u{201C}\u{201D}\u{2018}\u{2019}"))
        let text = raw.trimmingCharacters(in: wrappers)
        guard !text.isEmpty else { return .failure(.empty) }

        if UUID(uuidString: text) != nil {
            return .success(.session(sessionId: text, workspaceId: nil))
        }

        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "conductor" else {
            return .failure(.unrecognized)
        }
        func value(_ name: String) -> String? {
            let value = components.queryItems?.first { $0.name == name }?.value
            return value?.isEmpty == false ? value : nil
        }
        switch components.host?.lowercased() {
        case "workspace":
            guard let sessionId = value("session") else { return .failure(.unrecognized) }
            return .success(.session(sessionId: sessionId, workspaceId: value("id")))
        case "conductor":
            guard let conductorId = value("id") else { return .failure(.unrecognized) }
            return .success(.conductorIdOnly(conductorId: conductorId))
        default:
            return .failure(.unrecognized)
        }
    }
}

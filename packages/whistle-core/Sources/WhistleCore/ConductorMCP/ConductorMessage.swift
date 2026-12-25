// ConductorMessage.swift
// The plain-text message a capture becomes.

import Foundation

public enum ConductorMessage {
    /// Transcript, blank line, notes; `nil` when both are empty.
    public static func compose(transcript: String, notes: String) -> String? {
        let parts = [transcript, notes]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}

// SSEParser.swift
// Parses a complete (buffered) `text/event-stream` body.

import Foundation

public enum SSEParser {
    /// The `data:` payload of every event, in order. Multi-line data is
    /// joined with `\n`; comments and `event:`/`id:` fields are ignored.
    public static func dataPayloads(from body: Data) -> [Data] {
        let text = String(decoding: body, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var payloads: [Data] = []
        var lines: [Substring] = []

        func flush() {
            guard !lines.isEmpty else { return }
            payloads.append(Data(lines.joined(separator: "\n").utf8))
            lines = []
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                lines.append(value)
            }
        }
        flush()
        return payloads
    }
}

// ConductorServerAddress.swift
// Validates the pasted local MCP address.

import Foundation

public enum ConductorServerAddress {
    public enum AddressError: Error, Equatable, Sendable {
        case empty
        case invalidURL
        case notLoopback
        case missingPort
    }

    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    /// Accepts a bare address or anything containing one, such as a pasted
    /// `claude mcp add ...` command.
    public static func normalize(_ raw: String) -> Result<URL, AddressError> {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.empty)
        }
        guard let range = raw.range(
            of: "https?://[^\\s\"'`<>]+", options: [.regularExpression, .caseInsensitive]
        ) else {
            return .failure(.invalidURL)
        }
        var text = String(raw[range])
        while text.hasSuffix("/") { text.removeLast() }

        guard let components = URLComponents(string: text), let host = components.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }
        let bareHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard loopbackHosts.contains(bareHost) else { return .failure(.notLoopback) }
        guard components.port != nil else { return .failure(.missingPort) }
        guard let url = components.url else { return .failure(.invalidURL) }
        return .success(url)
    }
}

// OAuthDiscovery.swift
// RFC 9728 (protected resource) and RFC 8414 (authorization server) metadata.

import Foundation

public struct ProtectedResourceMetadata: Decodable, Equatable, Sendable {
    public var resource: String?
    public var authorizationServers: [String]
    public var scopesSupported: [String]?

    private enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case scopesSupported = "scopes_supported"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resource = try container.decodeIfPresent(String.self, forKey: .resource)
        authorizationServers = try container.decode([String].self, forKey: .authorizationServers)
        scopesSupported = try container.decodeIfPresent([String].self, forKey: .scopesSupported)
        guard !authorizationServers.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .authorizationServers, in: container,
                debugDescription: "authorization_servers is empty"
            )
        }
    }
}

public struct AuthorizationServerMetadata: Decodable, Equatable, Sendable {
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var registrationEndpoint: URL?
    public var scopesSupported: [String]?
    public var codeChallengeMethodsSupported: [String]?

    private enum CodingKeys: String, CodingKey {
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case scopesSupported = "scopes_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
    }

    /// Absent `code_challenge_methods_supported` is taken as "supported".
    public var supportsS256: Bool {
        codeChallengeMethodsSupported?.contains("S256") ?? true
    }
}

/// A `WWW-Authenticate: Bearer ...` challenge.
public struct WWWAuthenticateChallenge: Equatable, Sendable {
    public var resourceMetadata: String?
    public var error: String?

    public static func parse(_ header: String) -> WWWAuthenticateChallenge? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bearer") else { return nil }
        return WWWAuthenticateChallenge(
            resourceMetadata: parameter("resource_metadata", in: trimmed),
            error: parameter("error", in: trimmed)
        )
    }

    private static func parameter(_ name: String, in header: String) -> String? {
        let pattern = "(?:^|[\\s,])\(name)\\s*=\\s*(?:\"([^\"]*)\"|([^\\s,]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header))
        else { return nil }
        for group in 1...2 {
            if let range = Range(match.range(at: group), in: header) {
                return String(header[range])
            }
        }
        return nil
    }
}

public enum OAuthDiscovery {
    private static let resourcePath = "/.well-known/oauth-protected-resource"

    /// Candidates in order: the challenge's `resource_metadata`, the suffix
    /// form (what Conductor serves), then the RFC 9728 path-insertion form.
    public static func protectedResourceCandidates(serverURL: URL, challenge: String?) -> [URL] {
        let header = challenge.flatMap(WWWAuthenticateChallenge.parse)?.resourceMetadata
        return unique([
            header.flatMap { URL(string: $0) },
            URL(string: trimmingSlash(serverURL.absoluteString) + resourcePath),
            wellKnown(resourcePath, insertedInto: serverURL),
        ])
    }

    public static func authorizationServerCandidates(issuer: URL) -> [URL] {
        let base = trimmingSlash(issuer.absoluteString)
        return unique([
            wellKnown("/.well-known/oauth-authorization-server", insertedInto: issuer),
            URL(string: base + "/.well-known/oauth-authorization-server"),
            URL(string: base + "/.well-known/openid-configuration"),
        ])
    }

    public static func decodeProtectedResource(_ data: Data) throws -> ProtectedResourceMetadata {
        try JSONDecoder().decode(ProtectedResourceMetadata.self, from: data)
    }

    public static func decodeAuthorizationServer(_ data: Data) throws -> AuthorizationServerMetadata {
        try JSONDecoder().decode(AuthorizationServerMetadata.self, from: data)
    }

    private static func wellKnown(_ wellKnownPath: String, insertedInto url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.path == "/" ? "" : trimmingSlash(components.path)
        components.path = wellKnownPath + path
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func trimmingSlash(_ string: String) -> String {
        var result = string
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func unique(_ urls: [URL?]) -> [URL] {
        var seen: Set<URL> = []
        return urls.compactMap { $0 }.filter { seen.insert($0).inserted }
    }
}

// ConductorOAuth.swift
// Pure builders and decoders for the authorization-code + PKCE flow with a
// public client (dynamic client registration).

import Foundation

public struct OAuthClientRegistration: Codable, Equatable, Sendable {
    public var clientId: String
    public var redirectURI: String

    public init(clientId: String, redirectURI: String) {
        self.clientId = clientId
        self.redirectURI = redirectURI
    }
}

public struct ConductorOAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var scope: String?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil, scope: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }

    /// A token with no known expiry is never considered expired (a 401 then
    /// drives the refresh).
    public func isExpired(now: Date, skew: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(skew) >= expiresAt
    }
}

public enum OAuthRequests {
    public static let requiredScope = "local:full"

    /// `nil` when the server lists its scopes and ours isn't among them.
    public static func scope(supported: [String]?) -> String? {
        guard let supported else { return requiredScope }
        return supported.contains(requiredScope) ? requiredScope : nil
    }

    public static func registrationBody(redirectURI: String) throws -> Data {
        let body: JSONValue = .object([
            "client_name": .string("Whistle"),
            "redirect_uris": .array([.string(redirectURI)]),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]),
            "token_endpoint_auth_method": .string("none"),
        ])
        return try JSONEncoder().encode(body)
    }

    public static func authorizationURL(
        endpoint: URL,
        clientId: String,
        redirectURI: String,
        codeChallenge: String,
        state: String,
        scope: String?,
        resource: String
    ) -> URL? {
        var pairs = [
            ("response_type", "code"),
            ("client_id", clientId),
            ("redirect_uri", redirectURI),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("state", state),
        ]
        if let scope { pairs.append(("scope", scope)) }
        pairs.append(("resource", resource))

        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        let existing = components.percentEncodedQuery.map { $0 + "&" } ?? ""
        components.percentEncodedQuery = existing + formEncode(pairs)
        return components.url
    }

    public static func codeExchangeBody(
        code: String,
        redirectURI: String,
        clientId: String,
        codeVerifier: String,
        resource: String
    ) -> Data {
        Data(formEncode([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientId),
            ("code_verifier", codeVerifier),
            ("resource", resource),
        ]).utf8)
    }

    public static func refreshBody(refreshToken: String, clientId: String, resource: String?) -> Data {
        var pairs = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientId),
        ]
        if let resource { pairs.append(("resource", resource)) }
        return Data(formEncode(pairs).utf8)
    }

    public static func decodeClientId(registrationResponse data: Data) throws -> String {
        struct Response: Decodable { let client_id: String }
        return try JSONDecoder().decode(Response.self, from: data).client_id
    }

    public static func decodeTokens(_ data: Data, now: Date) throws -> ConductorOAuthTokens {
        struct Response: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Double?
            let scope: String?
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        return ConductorOAuthTokens(
            accessToken: response.access_token,
            refreshToken: response.refresh_token,
            expiresAt: response.expires_in.map { now.addingTimeInterval($0) }
                ?? jwtExpiry(response.access_token),
            scope: response.scope
        )
    }

    private static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        switch claims["exp"] {
        case let .int(seconds): return Date(timeIntervalSince1970: Double(seconds))
        case let .double(seconds): return Date(timeIntervalSince1970: seconds)
        default: return nil
        }
    }

    private static func formEncode(_ pairs: [(String, String)]) -> String {
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
        )
        func escape(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        }
        return pairs.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
    }
}

public enum OAuthCallbackError: Error, Equatable, Sendable {
    case server(error: String, description: String?)
    case stateMismatch
    case missingCode
}

public enum OAuthCallback {
    /// The authorization code from the redirect URL.
    public static func parse(_ url: URL, expectedState: String) -> Result<String, OAuthCallbackError> {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") {
            let description = value("error_description")?.replacingOccurrences(of: "+", with: " ")
            return .failure(.server(error: error, description: description))
        }
        guard value("state") == expectedState else { return .failure(.stateMismatch) }
        guard let code = value("code"), !code.isEmpty else { return .failure(.missingCode) }
        return .success(code)
    }
}

// ConductorCredentialStore.swift
// Persistence seam for the OAuth credentials. The app's implementation is
// Keychain-backed.

import Foundation

public struct ConductorCredentials: Codable, Equatable, Sendable {
    public var issuer: String
    public var tokenEndpoint: URL
    /// RFC 8707 resource the tokens were requested for.
    public var resource: String?
    public var registration: OAuthClientRegistration
    /// `nil` once revoked or expired beyond refresh; the registration is kept.
    public var tokens: ConductorOAuthTokens?

    public init(
        issuer: String,
        tokenEndpoint: URL,
        resource: String? = nil,
        registration: OAuthClientRegistration,
        tokens: ConductorOAuthTokens?
    ) {
        self.issuer = issuer
        self.tokenEndpoint = tokenEndpoint
        self.resource = resource
        self.registration = registration
        self.tokens = tokens
    }
}

public protocol ConductorCredentialStore: Sendable {
    func load() throws -> ConductorCredentials?
    func save(_ credentials: ConductorCredentials) throws
    func clear() throws
}

public final class InMemoryConductorCredentialStore: ConductorCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ConductorCredentials?

    public init(_ credentials: ConductorCredentials? = nil) {
        self.credentials = credentials
    }

    public func load() throws -> ConductorCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return credentials
    }

    public func save(_ credentials: ConductorCredentials) throws {
        lock.lock()
        defer { lock.unlock() }
        self.credentials = credentials
    }

    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        credentials = nil
    }
}

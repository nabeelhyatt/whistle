// PKCE.swift
// RFC 7636 verifier and S256 challenge.

import CryptoKit
import Foundation

public struct PKCE: Equatable, Sendable {
    public let verifier: String
    public let challenge: String

    /// - Parameter byteSource: injectable for deterministic test vectors.
    public init(byteSource: (Int) -> [UInt8] = PKCE.randomBytes) {
        verifier = PKCE.base64URL(Data(byteSource(32)))
        challenge = PKCE.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

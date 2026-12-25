import XCTest
@testable import WhistleCore

final class OAuthDiscoveryTests: XCTestCase {
    private let server = URL(string: "http://127.0.0.1:5000/app-mcp")!

    func testParsesResourceMetadataURLFromWWWAuthenticate() {
        let challenge = WWWAuthenticateChallenge.parse(
            #"bEaReR realm="x", error="invalid_token", resource_metadata="http://127.0.0.1:5000/meta""#
        )
        XCTAssertEqual(challenge?.resourceMetadata, "http://127.0.0.1:5000/meta")
        XCTAssertEqual(challenge?.error, "invalid_token")
    }

    func testWWWAuthenticateWithoutResourceMetadataReturnsNil() {
        XCTAssertNil(WWWAuthenticateChallenge.parse(#"Bearer realm="x""#)?.resourceMetadata)
        XCTAssertNil(WWWAuthenticateChallenge.parse("Basic realm=x"))
    }

    func testProtectedResourceCandidatesPreferHeaderThenSuffixThenRFCForm() {
        let candidates = OAuthDiscovery.protectedResourceCandidates(
            serverURL: server, challenge: #"Bearer resource_metadata="http://127.0.0.1:5000/meta""#
        )
        XCTAssertEqual(candidates.map(\.absoluteString), [
            "http://127.0.0.1:5000/meta",
            "http://127.0.0.1:5000/app-mcp/.well-known/oauth-protected-resource",
            "http://127.0.0.1:5000/.well-known/oauth-protected-resource/app-mcp",
        ])
    }

    func testDecodesProtectedResourceMetadata() throws {
        let metadata = try OAuthDiscovery.decodeProtectedResource(Data(
            #"{"resource":"r","authorization_servers":["https://auth.example"]}"#.utf8
        ))
        XCTAssertEqual(metadata.resource, "r")
        XCTAssertEqual(metadata.authorizationServers, ["https://auth.example"])
    }

    func testRejectsMetadataWithNoAuthorizationServers() {
        XCTAssertThrowsError(try OAuthDiscovery.decodeProtectedResource(Data(#"{"authorization_servers":[]}"#.utf8)))
        XCTAssertThrowsError(try OAuthDiscovery.decodeProtectedResource(Data(#"{"resource":"r"}"#.utf8)))
    }

    func testAuthorizationServerCandidatesCoverPathInsertionAndOIDC() {
        let candidates = OAuthDiscovery.authorizationServerCandidates(issuer: URL(string: "https://a.example/tenant")!)
        XCTAssertEqual(candidates.map(\.absoluteString), [
            "https://a.example/.well-known/oauth-authorization-server/tenant",
            "https://a.example/tenant/.well-known/oauth-authorization-server",
            "https://a.example/tenant/.well-known/openid-configuration",
        ])
    }

    func testDecodesAuthorizationServerMetadataWithAndWithoutRegistrationEndpoint() throws {
        let base = #""authorization_endpoint":"https://a.example/authorize","token_endpoint":"https://a.example/token""#
        let without = try OAuthDiscovery.decodeAuthorizationServer(Data("{\(base)}".utf8))
        XCTAssertNil(without.registrationEndpoint)
        XCTAssertTrue(without.supportsS256)
        let with = try OAuthDiscovery.decodeAuthorizationServer(Data(
            "{\(base),\"registration_endpoint\":\"https://a.example/register\",\"code_challenge_methods_supported\":[\"plain\"]}".utf8
        ))
        XCTAssertEqual(with.registrationEndpoint?.absoluteString, "https://a.example/register")
        XCTAssertFalse(with.supportsS256)
    }
}

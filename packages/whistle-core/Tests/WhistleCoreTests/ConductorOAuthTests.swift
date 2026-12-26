import XCTest
@testable import WhistleCore

final class ConductorOAuthTests: XCTestCase {
    private let redirect = "http://127.0.0.1:47823/callback"

    private func authorizationItems(scope: String?) -> [String: String] {
        let url = OAuthRequests.authorizationURL(
            endpoint: URL(string: "https://a.example/authorize")!,
            clientId: "client", redirectURI: redirect, codeChallenge: "challenge",
            state: "state", scope: scope, resource: "http://127.0.0.1:5000/app-mcp"
        )!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testAuthorizationURLContainsPKCEStateScopeResourceAndRedirect() {
        XCTAssertEqual(authorizationItems(scope: OAuthRequests.scope(supported: nil)), [
            "response_type": "code", "client_id": "client", "redirect_uri": redirect,
            "code_challenge": "challenge", "code_challenge_method": "S256", "state": "state",
            "scope": "local:full", "resource": "http://127.0.0.1:5000/app-mcp",
        ])
    }

    func testAuthorizationURLOmitsScopeWhenServerDoesNotAdvertiseIt() {
        XCTAssertNil(authorizationItems(scope: OAuthRequests.scope(supported: ["openid"]))["scope"])
        XCTAssertEqual(OAuthRequests.scope(supported: ["local:full"]), "local:full")
    }

    func testRegistrationBodyIsPublicClientWithLoopbackRedirect() throws {
        let body = try JSONDecoder().decode(JSONValue.self, from: OAuthRequests.registrationBody(redirectURI: redirect))
        XCTAssertEqual(body["client_name"], .string("Whistle"))
        XCTAssertEqual(body["token_endpoint_auth_method"], .string("none"))
        XCTAssertEqual(body["redirect_uris"], .array([.string(redirect)]))
        XCTAssertEqual(body["grant_types"], .array([.string("authorization_code"), .string("refresh_token")]))
    }

    func testCodeExchangeAndRefreshBodiesAreFormEncoded() {
        let exchange = String(decoding: OAuthRequests.codeExchangeBody(
            code: "a+b&c=d", redirectURI: redirect, clientId: "client", codeVerifier: "v", resource: "r"
        ), as: UTF8.self)
        XCTAssertTrue(exchange.hasPrefix("grant_type=authorization_code&code=a%2Bb%26c%3Dd&"))
        XCTAssertTrue(exchange.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A47823%2Fcallback"))

        let refresh = String(decoding: OAuthRequests.refreshBody(
            refreshToken: "r t", clientId: "client", resource: nil
        ), as: UTF8.self)
        XCTAssertEqual(refresh, "grant_type=refresh_token&refresh_token=r%20t&client_id=client")
    }

    func testTokenResponseComputesExpiryFromExpiresIn() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let tokens = try OAuthRequests.decodeTokens(
            Data(#"{"access_token":"a","refresh_token":"r","expires_in":60}"#.utf8), now: now
        )
        XCTAssertEqual(tokens.expiresAt, Date(timeIntervalSince1970: 1060))
        XCTAssertEqual(tokens.refreshToken, "r")
    }

    func testTokenResponseFallsBackToJWTExpClaim() throws {
        let payload = PKCE.base64URL(Data(#"{"exp":5000}"#.utf8))
        let tokens = try OAuthRequests.decodeTokens(
            Data("{\"access_token\":\"h.\(payload).s\"}".utf8), now: Date()
        )
        XCTAssertEqual(tokens.expiresAt, Date(timeIntervalSince1970: 5000))
    }

    func testIsExpiredHonorsSkew() {
        let tokens = ConductorOAuthTokens(accessToken: "a", expiresAt: Date(timeIntervalSince1970: 1000))
        XCTAssertFalse(tokens.isExpired(now: Date(timeIntervalSince1970: 939), skew: 60))
        XCTAssertTrue(tokens.isExpired(now: Date(timeIntervalSince1970: 940), skew: 60))
    }

    private func callback(_ query: String) -> Result<String, OAuthCallbackError> {
        OAuthCallback.parse(URL(string: "\(redirect)?\(query)")!, expectedState: "s")
    }

    func testCallbackWithMismatchedStateIsRejected() {
        XCTAssertEqual(callback("code=c&state=other"), .failure(.stateMismatch))
        XCTAssertEqual(callback("code=c&state=s"), .success("c"))
    }

    func testCallbackWithErrorParamSurfacesDescription() {
        XCTAssertEqual(
            callback("error=access_denied&error_description=User+said+no&state=s"),
            .failure(.server(error: "access_denied", description: "User said no"))
        )
    }

    func testCallbackMissingCodeIsRejected() {
        XCTAssertEqual(callback("state=s"), .failure(.missingCode))
    }
}

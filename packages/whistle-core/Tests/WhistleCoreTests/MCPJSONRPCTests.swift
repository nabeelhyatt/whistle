import XCTest
@testable import WhistleCore

final class MCPJSONRPCTests: XCTestCase {
    func testEncodesRequestWithIdAndNotificationWithout() throws {
        func encode(_ request: MCPRequest) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
        }
        let request = try encode(MCPRequest(id: 7, method: "tools/list"))
        XCTAssertEqual(request, .object(["jsonrpc": .string("2.0"), "id": .int(7), "method": .string("tools/list")]))
        XCTAssertNil(try encode(MCPRequest(id: nil, method: "notifications/initialized"))["id"])
    }

    func testDecodesResultAndErrorResponses() throws {
        func decode(_ json: String) throws -> MCPResponse {
            try JSONDecoder().decode(MCPResponse.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"jsonrpc":"2.0","id":1,"result":{"a":true}}"#).result?["a"], .bool(true))
        XCTAssertEqual(
            try decode(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"nope"}}"#).error,
            MCPRPCError(code: -32601, message: "nope")
        )
    }
}

import XCTest
@testable import WhistleCore

final class SSEParserTests: XCTestCase {
    private func parse(_ body: String) -> [String] {
        SSEParser.dataPayloads(from: Data(body.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    func testSSESingleEvent() {
        XCTAssertEqual(parse("data: {\"a\":1}\n\n"), ["{\"a\":1}"])
    }

    func testSSEMultiLineDataIsJoined() {
        XCTAssertEqual(parse("data: one\ndata: two\n\n"), ["one\ntwo"])
    }

    func testSSEIgnoresCommentsAndEventFields() {
        XCTAssertEqual(parse(": ping\nevent: message\nid: 4\ndata: x\n\n"), ["x"])
    }

    func testSSEHandlesCRLFAndMissingTrailingBlankLine() {
        XCTAssertEqual(parse("event: message\r\ndata: x\r\n\r\ndata: y"), ["x", "y"])
    }

    func testSSEMultipleEventsReturnsAllPayloads() {
        XCTAssertEqual(parse("data: a\n\ndata: b\n\n"), ["a", "b"])
    }
}

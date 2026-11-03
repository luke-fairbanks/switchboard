import XCTest
@testable import Switchboard

final class HTTPRequestTests: XCTestCase {
    private func parse(_ s: String) -> HTTPRequest.ParseResult { HTTPRequest.parse(Data(s.utf8)) }

    func testIncompleteHeaders() {
        guard case .incomplete = parse("POST /event HTTP/1.1\r\nHost: x\r\n") else { return XCTFail() }
    }

    func testWaitsForBody() {
        guard case .needsBody(let expects) = parse("POST /event HTTP/1.1\r\nContent-Length: 10\r\n\r\n{\"a\"") else {
            return XCTFail()
        }
        XCTAssertFalse(expects)
        guard case .needsBody(true) = parse("POST /event HTTP/1.1\r\nContent-Length: 4\r\nExpect: 100-Continue\r\n\r\n") else {
            return XCTFail()
        }
    }

    func testCompleteRequest() throws {
        let result = parse("POST /event?x=1 HTTP/1.1\r\nX-Agent: codex\r\nContent-Length: 2\r\n\r\n{}extra")
        guard case .complete(let request) = result else { return XCTFail() }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/event")
        XCTAssertEqual(request.headers["x-agent"], "codex")
        XCTAssertEqual(request.body, Data("{}".utf8))
    }

    func testGetWithoutBody() {
        guard case .complete(let request) = parse("GET /health HTTP/1.1\r\n\r\n") else { return XCTFail() }
        XCTAssertEqual(request.path, "/health")
        XCTAssertTrue(request.body.isEmpty)
    }

    func testHeaderValuesWithColons() {
        guard case .complete(let request) = parse("GET / HTTP/1.1\r\nHost: 127.0.0.1:47821\r\n\r\n") else { return XCTFail() }
        XCTAssertEqual(request.headers["host"], "127.0.0.1:47821")
    }
}

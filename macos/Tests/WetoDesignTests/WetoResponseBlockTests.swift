import XCTest
@testable import WetoDesign

final class WetoResponseBlockTests: XCTestCase {

    func test_the_found_address_is_the_first_occurrence_in_the_body() throws {
        let body = #"{"status":"ok","data":{"ip":"203.0.113.28"},"echo":"203.0.113.28"}"#
        let range = try XCTUnwrap(WetoResponseBlock.highlightRange(of: "203.0.113.28", in: body))
        XCTAssertEqual(String(body[range]), "203.0.113.28")
        XCTAssertEqual(body.distance(from: body.startIndex, to: range.lowerBound), 29, "второе вхождение не берётся")
    }

    func test_nothing_is_marked_without_an_address_or_when_the_body_lacks_it() {
        XCTAssertNil(WetoResponseBlock.highlightRange(of: nil, in: "203.0.113.28"))
        XCTAssertNil(WetoResponseBlock.highlightRange(of: "", in: "203.0.113.28"))
        XCTAssertNil(WetoResponseBlock.highlightRange(of: "198.51.100.7", in: "203.0.113.28"))
    }
}

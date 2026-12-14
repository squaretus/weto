import XCTest
@testable import WetoSystem
import WetoCore

/// Проверка адреса через настоящий `IPChecker`; подменена одна граница — `HTTPFetching`.
final class IPCheckerTests: XCTestCase {

    private actor ScriptedFetcher: HTTPFetching {
        enum Reply {
            case body(String, status: Int = 200)
            case failure(Error)
        }

        private let replies: [String: Reply]
        private(set) var requests: [(url: String, headers: [String: String])] = []

        init(_ replies: [String: Reply]) { self.replies = replies }

        func fetch(from url: URL, headers: [String: String]) async throws -> HTTPResponse {
            requests.append((url.absoluteString, headers))
            switch replies[url.absoluteString] ?? .failure(URLError(.timedOut)) {
            case .body(let text, let status):
                let response = HTTPResponse(data: Data(text.utf8), statusCode: status, duration: 0.041)
                guard (200..<300).contains(status) else { throw HTTPFetchError(statusCode: status, response: response) }
                return response
            case .failure(let error):
                throw error
            }
        }
    }

    private func request(
        _ name: String, _ url: String, field: String? = nil, headers: [String: String] = [:]
    ) -> IPServiceRequest {
        IPServiceRequest(
            service: IPService.custom(name: name, url: url, jsonField: field, headers: []), headers: headers
        )
    }

    func test_the_answers_come_back_in_the_order_of_the_requests_with_their_traces() async {
        let fetcher = ScriptedFetcher([
            "https://a.example/ip": .body("{\"data\":{\"ip\":\"203.0.113.28\"}}"),
            "https://b.example/ip": .body("198.51.100.7\n"),
        ])

        let readings = await IPChecker(fetcher: fetcher).check([
            request("a", "https://a.example/ip", field: "data.ip"),
            request("b", "https://b.example/ip"),
        ])

        XCTAssertEqual(readings.map(\.name), ["a", "b"])
        XCTAssertEqual(readings.map(\.answer), [.address("203.0.113.28"), .address("198.51.100.7")])
        XCTAssertEqual(readings[0].trace?.httpStatus, 200)
        XCTAssertEqual(readings[0].trace?.durationMilliseconds, 41)
        XCTAssertEqual(readings[0].trace?.url, "https://a.example/ip")
        XCTAssertTrue(readings[0].trace?.body?.contains("203.0.113.28") ?? false)
    }

    func test_headers_travel_with_the_request_and_never_into_the_trace() async throws {
        let fetcher = ScriptedFetcher(["https://a.example/ip": .body("203.0.113.28")])

        let readings = await IPChecker(fetcher: fetcher).check([
            request("a", "https://a.example/ip", headers: ["X-Key": "k3y-value-77"]),
        ])

        let sent = await fetcher.requests
        XCTAssertEqual(sent.first?.headers, ["X-Key": "k3y-value-77"])
        let trace = try XCTUnwrap(readings.first?.trace)
        XCTAssertFalse("\(trace)".contains("k3y-value-77"))
    }

    func test_every_failure_is_named() async {
        let fetcher = ScriptedFetcher([
            "https://http.example/ip": .body("denied", status: 401),
            "https://v6.example/ip": .body("2001:db8::1"),
            "https://json.example/ip": .body("{\"ip\":\"203.0.113.28\"}"),
            "https://text.example/ip": .body("hello"),
        ])

        let readings = await IPChecker(fetcher: fetcher).check([
            request("http", "https://http.example/ip"),
            request("v6", "https://v6.example/ip"),
            request("json", "https://json.example/ip", field: "data.ip"),
            request("text", "https://text.example/ip"),
            request("silent", "https://silent.example/ip"),
        ])

        XCTAssertEqual(readings[0].answer, .failure(.http(401)))
        XCTAssertEqual(readings[1].answer, .failure(.ipv6))
        XCTAssertEqual(readings[2].answer, .failure(.missingField("data.ip")))
        XCTAssertEqual(readings[3].answer, .failure(.notAnAddress))
        guard case .failure(.transport) = readings[4].answer else { return XCTFail("\(readings[4].answer)") }
        XCTAssertEqual(readings[0].trace?.httpStatus, 401, "код отказа в трассе")
    }

    /// Ответ 3xx приходит от `URLSessionHTTPFetcher(redirectPolicy: .refuse)` как `HTTPFetchError`:
    /// читается тем же отказом по коду, что и 4xx.
    func test_a_redirect_answer_is_an_http_refusal() async {
        let fetcher = ScriptedFetcher(["https://a.example/ip": .body("", status: 301)])

        let readings = await IPChecker(fetcher: fetcher).check([request("a", "https://a.example/ip")])

        XCTAssertEqual(readings.first?.answer, .failure(.http(301)))
        XCTAssertEqual(IPServiceFailure.http(301).displayText, "Сервис отказал: 301")
    }

    func test_an_invalid_url_is_a_failure_without_a_request() async {
        let fetcher = ScriptedFetcher([:])

        let readings = await IPChecker(fetcher: fetcher).check([request("bad", "http://example.com/ip")])

        XCTAssertEqual(readings.first?.answer, .failure(.transport("некорректный URL")))
        let sent = await fetcher.requests
        XCTAssertTrue(sent.isEmpty)
    }
}

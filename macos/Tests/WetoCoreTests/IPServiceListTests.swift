import XCTest
@testable import WetoCore

final class IPServiceListTests: XCTestCase {

    private func custom(_ name: String) -> IPService {
        IPService.custom(name: name, url: "https://\(name).example/ip", jsonField: nil, headers: [])
    }

    func test_a_missing_list_is_the_builtin_geojs_alone() {
        let list = IPServiceList(stored: nil)
        XCTAssertEqual(list.services, [IPService.geojs])
        XCTAssertEqual(IPService.geojs.url, "https://get.geojs.io/v1/ip.json")
        XCTAssertEqual(IPService.geojs.jsonField, "ip")
        XCTAssertTrue(IPService.geojs.builtin)
    }

    func test_the_name_is_unique_regardless_of_case() {
        var list = IPServiceList(stored: nil)
        XCTAssertTrue(list.add(custom("myip")).isSuccess)
        XCTAssertEqual(list.add(custom("MyIP")).failureValue, .duplicateName)
        XCTAssertEqual(list.add(custom("GeoJS")).failureValue, .duplicateName, "и со встроенным тоже")
        XCTAssertEqual(list.services.count, 2)
    }

    /// Тексты отказов — дословно как у Linux.
    func test_refusals_read_the_same_as_on_linux() {
        var list = IPServiceList(stored: nil)
        XCTAssertEqual(
            list.add(IPService.custom(name: "  ", url: "https://e.example/ip", jsonField: nil, headers: [])).failureValue,
            .emptyName
        )
        XCTAssertEqual(
            list.add(IPService.custom(name: "a", url: "ftp://e.example/ip", jsonField: nil, headers: [])).failureValue,
            .invalidURL
        )
        XCTAssertEqual(
            list.add(IPService.custom(name: "a", url: "http://e.example/ip", jsonField: nil, headers: [])).failureValue,
            .invalidURL
        )
        XCTAssertEqual(IPServiceListError.emptyName.displayText, "Введите название сервиса")
        XCTAssertEqual(IPServiceListError.invalidURL.displayText, "Адрес сервиса должен начинаться с https://")
        XCTAssertEqual(IPServiceListError.notFound.displayText, "Такого сервиса нет")
    }

    func test_an_added_service_is_active_and_never_builtin() {
        var list = IPServiceList(stored: nil)
        var forged = custom("myip")
        forged.builtin = true
        _ = list.add(forged)
        XCTAssertEqual(list.service(named: "myip")?.builtin, false)
        XCTAssertEqual(list.service(named: "myip")?.enabled, true)
        XCTAssertEqual(list.service(named: "myip")?.id, list.service(named: "myip")?.id.lowercased())
    }

    func test_the_last_active_service_cannot_be_turned_off() {
        var list = IPServiceList(stored: nil)
        XCTAssertEqual(list.setEnabled(false, id: "geojs").failureValue, .lastActive)
        XCTAssertEqual(list.active.count, 1)

        let extra = custom("myip")
        _ = list.add(extra)
        XCTAssertTrue(list.setEnabled(false, id: "geojs").isSuccess, "есть другой активный")
        XCTAssertEqual(list.setEnabled(false, id: extra.id).failureValue, .lastActive)
    }

    func test_the_builtin_cannot_be_removed() {
        var list = IPServiceList(stored: nil)
        XCTAssertEqual(list.remove(id: "geojs").failureValue, .builtinRemoval)
        XCTAssertEqual(
            IPServiceListError.builtinRemoval.displayText,
            "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
        )
    }

    func test_removing_the_last_active_service_turns_the_builtin_back_on() {
        var list = IPServiceList(stored: nil)
        let extra = custom("myip")
        _ = list.add(extra)
        _ = list.setEnabled(false, id: "geojs")
        XCTAssertEqual(list.active.map(\.name), ["myip"])

        XCTAssertTrue(list.remove(id: extra.id).isSuccess)
        XCTAssertEqual(list.active.map(\.name), ["geojs"])
    }

    func test_a_corrupted_stored_list_is_brought_to_the_invariants() {
        var disabled = IPService.geojs
        disabled.enabled = false
        XCTAssertEqual(IPServiceList(stored: [disabled]).active.map(\.name), ["geojs"], "активных нет")
        XCTAssertEqual(IPServiceList(stored: []).services, [IPService.geojs])

        let withoutBuiltin = IPServiceList(stored: [custom("myip")])
        XCTAssertEqual(withoutBuiltin.services.map(\.name), ["geojs", "myip"], "встроенный возвращается")
    }

    func test_the_service_survives_a_json_round_trip_without_secret_values() throws {
        let service = IPService(
            id: "abc", name: "api", url: "https://api.example/v1?x=1", jsonField: "data.ip",
            headers: [
                IPServiceHeader(name: "X-Plain", value: "open"),
                IPServiceHeader(name: "Authorization", value: "Bearer leaked", secret: true),
            ]
        )
        let text = String(decoding: try JSONEncoder().encode(service), as: UTF8.self)
        XCTAssertFalse(text.contains("leaked"), "у секретного заголовка значения в настройках нет")
        let decoded = try JSONDecoder().decode(IPService.self, from: Data(text.utf8))
        XCTAssertEqual(decoded.headers.last, IPServiceHeader(name: "Authorization", value: nil, secret: true))
        XCTAssertEqual(decoded.headers.first?.value, "open")
    }

    func test_the_url_must_be_https_with_a_host() {
        XCTAssertTrue(IPService.isValidURL("https://api.example/ip?key=1"))
        XCTAssertTrue(IPService.isValidURL("HTTPS://api.example/ip"))
        XCTAssertFalse(IPService.isValidURL("http://api.example/ip"))
        XCTAssertFalse(IPService.isValidURL("https://"))
        XCTAssertFalse(IPService.isValidURL("api.example/ip"))
        XCTAssertFalse(IPService.isValidURL("ftp://api.example/ip"))
        XCTAssertFalse(IPService.isValidURL(""))
    }
}

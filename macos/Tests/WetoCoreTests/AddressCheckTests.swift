import XCTest
@testable import WetoCore

final class AddressCheckTests: XCTestCase {

    private func reading(_ name: String, _ address: String?) -> IPServiceReading {
        IPServiceReading(
            id: name, name: name,
            answer: address.map { .address($0) } ?? .failure(.transport("таймаут запроса"))
        )
    }

    private func agreement(_ answers: [(String, String?)]) -> AddressAgreement {
        AddressCheck.agreement(of: answers.map { reading($0.0, $0.1) })
    }

    // MARK: - Согласие

    func test_a_single_service_agrees_with_itself_or_is_not_enough() {
        XCTAssertEqual(agreement([("geojs", "203.0.113.28")]), .agreed("203.0.113.28"))
        XCTAssertEqual(agreement([("geojs", nil)]), .insufficient)
    }

    func test_two_services_must_both_answer_with_the_same_address() {
        XCTAssertEqual(
            agreement([("geojs", "203.0.113.28"), ("myip", "203.0.113.28")]), .agreed("203.0.113.28")
        )
        XCTAssertEqual(
            agreement([("geojs", "203.0.113.28"), ("myip", "198.51.100.7")]),
            .disagreed([
                AddressGroup(address: "203.0.113.28", services: ["geojs"]),
                AddressGroup(address: "198.51.100.7", services: ["myip"]),
            ])
        )
        XCTAssertEqual(agreement([("geojs", "203.0.113.28"), ("myip", nil)]), .insufficient)
        XCTAssertEqual(agreement([("geojs", nil), ("myip", nil)]), .insufficient)
    }

    func test_three_services_need_two_equal_answers_and_no_different_one() {
        XCTAssertEqual(
            agreement([("a", "203.0.113.28"), ("b", "203.0.113.28"), ("c", "203.0.113.28")]),
            .agreed("203.0.113.28")
        )
        XCTAssertEqual(
            agreement([("a", "203.0.113.28"), ("b", "203.0.113.28"), ("c", nil)]),
            .agreed("203.0.113.28"), "двух одинаковых при одном молчащем довольно"
        )
        XCTAssertEqual(
            agreement([("a", "203.0.113.28"), ("b", nil), ("c", nil)]),
            .insufficient, "один ответ из трёх — мало"
        )
        XCTAssertEqual(agreement([("a", nil), ("b", nil), ("c", nil)]), .insufficient)
    }

    func test_one_different_answer_is_a_disagreement_even_against_a_majority() {
        XCTAssertEqual(
            agreement([("a", "203.0.113.28"), ("b", "203.0.113.28"), ("c", "198.51.100.7")]),
            .disagreed([
                AddressGroup(address: "203.0.113.28", services: ["a", "b"]),
                AddressGroup(address: "198.51.100.7", services: ["c"]),
            ])
        )
    }

    /// Четыре выбраны: два одинаковых, один другой, один молчит — расхождение, а не согласие.
    func test_four_services_two_equal_one_different_one_silent_disagree() {
        XCTAssertEqual(
            agreement([
                ("geojs", "203.0.113.28"), ("myip", "203.0.113.28"),
                ("ifconfig", "198.51.100.7"), ("whoami", nil),
            ]),
            .disagreed([
                AddressGroup(address: "203.0.113.28", services: ["geojs", "myip"]),
                AddressGroup(address: "198.51.100.7", services: ["ifconfig"]),
            ])
        )
    }

    func test_groups_are_ordered_by_size_then_by_first_appearance() {
        let result = agreement([
            ("a", "198.51.100.7"), ("b", "203.0.113.28"), ("c", "203.0.113.28"), ("d", "192.0.2.1"),
        ])
        guard case .disagreed(let groups) = result else { return XCTFail("ожидалось расхождение") }
        XCTAssertEqual(groups.map(\.address), ["203.0.113.28", "198.51.100.7", "192.0.2.1"])
        XCTAssertEqual(groups.first?.services, ["b", "c"])
    }

    // MARK: - Извлечение адреса

    private func extract(_ body: String, field: String?) -> Result<String, IPServiceFailure> {
        AddressCheck.extractAddress(from: Data(body.utf8), field: field)
    }

    func test_the_address_is_taken_from_the_json_field() {
        XCTAssertEqual(try extract(#"{"ip":"203.0.113.28"}"#, field: "ip").get(), "203.0.113.28")
    }

    func test_the_field_path_goes_through_objects_and_array_indexes() {
        XCTAssertEqual(
            try extract(#"{"data":{"ip":"203.0.113.28"}}"#, field: "data.ip").get(), "203.0.113.28"
        )
        XCTAssertEqual(
            try extract(#"{"items":[{"ip":"198.51.100.7"},{"ip":"203.0.113.28"}]}"#, field: "items.1.ip").get(),
            "203.0.113.28"
        )
    }

    func test_without_a_field_the_whole_trimmed_body_is_the_address() {
        XCTAssertEqual(try extract("203.0.113.28\n", field: nil).get(), "203.0.113.28")
        XCTAssertEqual(try extract("  203.0.113.28 ", field: "").get(), "203.0.113.28")
    }

    func test_a_missing_field_is_reported_with_its_path() {
        XCTAssertEqual(extract(#"{"ip":"203.0.113.28"}"#, field: "data.ip"), .failure(.missingField("data.ip")))
        XCTAssertEqual(extract("203.0.113.28", field: "ip"), .failure(.missingField("ip")), "не JSON")
        XCTAssertEqual(extract(#"{"ip":null}"#, field: "ip"), .failure(.missingField("ip")))
    }

    func test_a_value_that_is_not_an_address_is_rejected() {
        XCTAssertEqual(extract(#"{"ip":"not-an-ip"}"#, field: "ip"), .failure(.notAnAddress))
        XCTAssertEqual(extract(#"{"ip":42}"#, field: "ip"), .failure(.notAnAddress))
        XCTAssertEqual(extract("<html>blocked</html>", field: nil), .failure(.notAnAddress))
        XCTAssertEqual(extract("203.0.113.999", field: nil), .failure(.notAnAddress))
    }

    func test_ipv6_is_rejected_as_such() {
        XCTAssertEqual(extract(#"{"ip":"2001:db8::1"}"#, field: "ip"), .failure(.ipv6))
        XCTAssertEqual(extract("2001:db8::1", field: nil), .failure(.ipv6))
    }

    // MARK: - Проверка нового сервиса

    func test_the_verdict_of_a_new_service_follows_the_reference_address() {
        XCTAssertEqual(
            AddressCheck.verdict(of: .address("203.0.113.28"), reference: "203.0.113.28").text,
            "Адрес 203.0.113.28 совпадает с текущим адресом выхода"
        )
        XCTAssertEqual(
            AddressCheck.verdict(of: .address("203.0.113.28"), reference: nil).text,
            "Адрес 203.0.113.28. Сравнить не с чем — адрес выхода ещё не проверен"
        )
        let differs = AddressCheck.verdict(of: .address("198.51.100.7"), reference: "203.0.113.28")
        XCTAssertEqual(
            differs.text,
            "Сервис назвал 198.51.100.7, текущий адрес выхода — 203.0.113.28. "
                + "Провайдер выпускает этот сервис другим выходом: с ним цели вставали бы на паузу при исправном VPN"
        )
        XCTAssertFalse(differs.isAcceptable)
        XCTAssertTrue(AddressCheck.verdict(of: .address("203.0.113.28"), reference: nil).isAcceptable)
    }

    func test_the_verdict_texts_of_failures() {
        func text(_ failure: IPServiceFailure) -> String {
            AddressCheck.verdict(of: .failure(failure), reference: "203.0.113.28").text
        }
        XCTAssertEqual(text(.http(401)), "Сервис отказал: 401")
        XCTAssertEqual(text(.transport("таймаут запроса (DNS)")), "Сервис не ответил: таймаут запроса (DNS)")
        XCTAssertEqual(text(.missingField("data.ip")), "В ответе нет поля data.ip")
        XCTAssertEqual(
            text(.notAnAddress),
            "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        )
        XCTAssertTrue(text(.ipv6).hasPrefix("Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4."))
        XCTAssertFalse(AddressCheck.verdict(of: .failure(.ipv6), reference: nil).isAcceptable)
    }

    // MARK: - Тексты

    /// Тексты отказов одни и те же в журнале проверок и в проверке при добавлении — канон Linux.
    func test_the_failure_texts_are_the_ones_of_the_verdict() {
        XCTAssertEqual(IPServiceFailure.http(301).displayText, "Сервис отказал: 301")
        XCTAssertEqual(IPServiceFailure.transport("нет сети").displayText, "Сервис не ответил: нет сети")
        XCTAssertEqual(IPServiceFailure.missingField("data.ip").displayText, "В ответе нет поля data.ip")
        XCTAssertEqual(
            IPServiceFailure.notAnAddress.displayText,
            "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        )
        XCTAssertEqual(
            IPServiceFailure.ipv6.displayText,
            "Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4. "
                + "У большинства сервисов есть отдельный адрес для IPv4 — обычно поддомен v4 или ipv4, или параметр в URL"
        )
    }

    func test_the_disagreement_of_a_check_is_explained_by_its_reason_text() {
        let report = AddressCheckReport(
            readings: [reading("a", "203.0.113.28"), reading("b", "198.51.100.7")], checkedAt: Date()
        )
        XCTAssertEqual(
            report.failureDetail, "Сервисы адреса разошлись: a — 203.0.113.28; b — 198.51.100.7"
        )
    }

    func test_the_disagreement_reason_names_every_group() {
        let reason = UnprovenReason.ipServicesDisagree([
            AddressGroup(address: "203.0.113.28", services: ["geojs", "myip"]),
            AddressGroup(address: "198.51.100.7", services: ["ifconfig"]),
        ])
        XCTAssertEqual(
            reason.displayText,
            "Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ifconfig — 198.51.100.7"
        )
    }

    func test_the_consensus_line_depends_on_the_number_of_active_services() {
        XCTAssertEqual(AddressCheck.consensusText(activeCount: 1), "нужен ответ единственного сервиса")
        XCTAssertEqual(AddressCheck.consensusText(activeCount: 2), "оба сервиса, один и тот же адрес")
        XCTAssertEqual(AddressCheck.consensusText(activeCount: 3), "два одинаковых ответа из 3, без расхождений")
        XCTAssertEqual(AddressCheck.consensusText(activeCount: 4), "два одинаковых ответа из 4, без расхождений")
    }

    func test_the_silent_services_are_named_in_the_right_number() {
        XCTAssertEqual(AddressCheck.silentText(["ifconfig"]), "ifconfig не ответил")
        XCTAssertEqual(AddressCheck.silentText(["ifconfig", "whoami"]), "ifconfig, whoami не ответили")
    }

    // MARK: - Расхождение с ipinfo

    private func report(_ answers: [(String, String?)]) -> AddressCheckReport {
        AddressCheckReport(readings: answers.map { reading($0.0, $0.1) }, checkedAt: Date(timeIntervalSince1970: 0))
    }

    /// Сервисы согласились на A, а ipinfo назвал B ≠ A: группы — сервисы с A, затем `ipinfo` с B.
    func test_ipinfo_naming_another_address_than_the_agreed_one_is_a_disagreement() {
        let groups = report([("geojs", "203.0.113.28"), ("myip", "203.0.113.28")])
            .ipinfoDisagreement(ipinfoAddress: "198.51.100.7")

        XCTAssertEqual(groups, [
            AddressGroup(address: "203.0.113.28", services: ["geojs", "myip"]),
            AddressGroup(address: "198.51.100.7", services: ["ipinfo"]),
        ])
        XCTAssertEqual(
            UnprovenReason.ipServicesDisagree(groups ?? []).displayText,
            "Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ipinfo — 198.51.100.7"
        )
    }

    /// Молчащий сервис в группу не попадает: имена — только назвавшие адрес.
    func test_the_services_group_of_a_disagreement_names_only_those_who_answered() {
        let groups = report([("geojs", "203.0.113.28"), ("myip", nil), ("x", "203.0.113.28")])
            .ipinfoDisagreement(ipinfoAddress: "198.51.100.7")

        XCTAssertEqual(groups?.first, AddressGroup(address: "203.0.113.28", services: ["geojs", "x"]))
    }

    /// Нет расхождения: адреса совпали, ipinfo не назвал адрес или расходятся сами сервисы.
    func test_there_is_no_ipinfo_disagreement_without_an_agreement_and_a_different_address() {
        let agreed = report([("geojs", "203.0.113.28"), ("myip", "203.0.113.28")])
        XCTAssertNil(agreed.ipinfoDisagreement(ipinfoAddress: "203.0.113.28"))
        XCTAssertNil(agreed.ipinfoDisagreement(ipinfoAddress: nil))

        let disagreed = report([("geojs", "203.0.113.28"), ("myip", "198.51.100.7")])
        XCTAssertNil(disagreed.ipinfoDisagreement(ipinfoAddress: "192.0.2.9"), "расходятся сами сервисы")

        let insufficient = report([("geojs", "203.0.113.28"), ("myip", nil)])
        XCTAssertNil(insufficient.ipinfoDisagreement(ipinfoAddress: "198.51.100.7"))
    }

    func test_the_failure_of_a_check_is_explained_for_the_journal() {
        let report = AddressCheckReport(
            readings: [reading("geojs", nil), reading("myip", "203.0.113.28"), reading("x", nil)],
            checkedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(report.agreement, .insufficient)
        XCTAssertEqual(
            report.failureDetail,
            "geojs — Сервис не ответил: таймаут запроса; x — Сервис не ответил: таймаут запроса"
        )
        XCTAssertNil(
            AddressCheckReport(readings: [reading("geojs", "203.0.113.28")], checkedAt: Date()).failureDetail
        )
    }
}

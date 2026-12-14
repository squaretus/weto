import XCTest
@testable import WetoShared
import WetoCore
import WetoDesign
import WetoSystem

/// Модель карточки «Сервисы адреса»: строки списка, подпись, цвет вывода и поток
/// «проверить → показать → сохранить». Сам вид проверяется глазами.
@MainActor
final class IPServicesCardModelTests: XCTestCase {

    private let address = "203.0.113.28"
    private let other = "198.51.100.7"

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var secrets: InMemorySecretStore!

    override func setUp() async throws {
        suiteName = "com.weto.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        secrets = InMemorySecretStore()
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Подписи и строки

    private func service(_ name: String, field: String? = nil, headers: Int = 0, enabled: Bool = true) -> IPService {
        IPService(
            id: "id-\(name)", name: name, url: "https://\(name).example/ip", jsonField: field,
            headers: (0..<headers).map { IPServiceHeader(name: "X-\($0)", secret: true) },
            enabled: enabled
        )
    }

    func test_caption_says_how_the_answer_is_read_and_how_many_headers_go_with_it() {
        XCTAssertEqual(
            IPServicesPresentation.caption(for: service("myip", field: "data.ip")),
            "JSON, поле data.ip: https://myip.example/ip"
        )
        XCTAssertEqual(
            IPServicesPresentation.caption(for: service("ifconfig", headers: 1)),
            "текст: https://ifconfig.example/ip · заголовков: 1"
        )
        XCTAssertEqual(
            IPServicesPresentation.caption(for: service("x", field: "  ", headers: 2)),
            "текст: https://x.example/ip · заголовков: 2",
            "пустое поле — это весь ответ"
        )
    }

    private func check(_ answers: [(String, String?)], milliseconds: Int = 142) -> AddressCheckReport {
        AddressCheckReport(
            readings: answers.map { name, address in
                IPServiceReading(
                    id: name == "geojs" ? IPService.builtinID : "id-\(name)", name: name,
                    answer: address.map { .address($0) } ?? .failure(.transport("таймаут запроса")),
                    trace: GeoServiceTrace(
                        service: name, url: "https://\(name).example/ip",
                        httpStatus: address == nil ? nil : 200,
                        durationMilliseconds: milliseconds
                    )
                )
            },
            checkedAt: Date(timeIntervalSince1970: 0)
        )
    }

    func test_rows_carry_the_last_answer_the_lock_and_the_trash() {
        let list = [IPService.geojs, service("myip"), service("whoami", enabled: false)]
        let last = check([("geojs", address), ("myip", nil)])

        let rows = IPServicesPresentation.rows(services: list, check: last)

        XCTAssertEqual(rows.map(\.name), ["geojs", "myip", "whoami"])
        XCTAssertEqual(rows[0].last, .address(address, milliseconds: 142))
        XCTAssertFalse(rows[0].isRemovable, "у встроенного корзины нет")
        XCTAssertFalse(rows[0].isLocked, "активных двое")
        XCTAssertEqual(rows[1].last, .silent)
        XCTAssertTrue(rows[1].isRemovable)
        XCTAssertNil(rows[2].last, "выключенного в проверке не было")
        XCTAssertFalse(rows[2].isEnabled)
        XCTAssertFalse(rows[2].isLocked, "выключенный не заперт: включить можно всегда")
    }

    func test_the_only_active_service_is_locked_and_without_a_check_has_no_answer() {
        let rows = IPServicesPresentation.rows(services: [IPService.geojs], check: nil)
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].isEnabled && rows[0].isLocked)
        XCTAssertNil(rows[0].last)

        let two = IPServicesPresentation.rows(
            services: [IPService.geojs, service("myip", enabled: false)], check: nil
        )
        XCTAssertTrue(two[0].isLocked)
        XCTAssertFalse(two[1].isLocked)
    }

    func test_the_last_answer_is_matched_by_id_not_by_position() {
        let list = [service("a"), service("b")]
        let last = check([("b", other), ("a", address)])
        let rows = IPServicesPresentation.rows(services: list, check: last)
        XCTAssertEqual(rows[0].last, .address(address, milliseconds: 142))
        XCTAssertEqual(rows[1].last, .address(other, milliseconds: 142))
    }

    func test_the_consent_line_follows_the_number_of_active_services() {
        XCTAssertEqual(IPServicesPresentation.consentText(activeCount: 1), "нужен ответ единственного сервиса")
        XCTAssertEqual(IPServicesPresentation.consentText(activeCount: 2), "оба сервиса, один и тот же адрес")
        XCTAssertEqual(
            IPServicesPresentation.consentText(activeCount: 4), "два одинаковых ответа из 4, без расхождений"
        )
    }

    // MARK: - Название, цвет, ответ

    func test_the_default_name_is_the_second_label_of_the_host() {
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "https://api.myip.example/v4?format=json"), "myip")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "https://v4.ifconfig.example/ip"), "ifconfig")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "https://whoami.example/raw"), "whoami")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "http://user:pass@host.example:8080/x"), "host")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "https://localhost/x"), "localhost")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "http://203.0.113.5/ip"), "203.0.113.5")
        XCTAssertEqual(IPServicesPresentation.defaultName(forURL: "  "), "")
    }

    func test_the_note_is_green_for_a_matched_address_amber_for_ipv6_and_no_reference_red_otherwise() {
        typealias P = IPServicesPresentation
        XCTAssertEqual(P.tone(for: .matchesExit(address)), .ok)
        XCTAssertEqual(P.tone(for: .noReference(address)), .degraded, "сравнить не с чем — янтарный, но сохранить можно")
        XCTAssertEqual(P.tone(for: .ipv6), .degraded)
        XCTAssertEqual(P.tone(for: .differs(address: other, reference: address)), .blocked)
        XCTAssertEqual(P.tone(for: .missingField("data.ip")), .blocked)
        XCTAssertEqual(P.tone(for: .notAnAddress), .blocked)
        XCTAssertEqual(P.tone(for: .http(401)), .blocked)
        XCTAssertEqual(P.tone(for: .unreachable("таймаут запроса")), .blocked)
    }

    func test_the_response_meta_says_the_code_or_that_nobody_answered() {
        let answered = GeoServiceTrace(service: "s", url: "u", httpStatus: 200, durationMilliseconds: 184)
        XCTAssertEqual(IPServicesPresentation.replyMeta(answered), "200 · 184 мс")
        let silent = GeoServiceTrace(service: "s", url: "u", durationMilliseconds: 5000, failure: "таймаут запроса")
        XCTAssertEqual(IPServicesPresentation.replyMeta(silent), "нет ответа · 5000 мс")
        XCTAssertEqual(IPServicesPresentation.replyMeta(nil), "нет ответа")
    }

    func test_the_reference_is_the_address_of_the_guards_current_reading() {
        let reading = GeoReading(ip: address, primaryCountry: "KZ", confirmedCountry: "KZ", confirmSource: nil)
        XCTAssertEqual(IPServicesPresentation.referenceAddress(for: .protected(reading)), address)
        XCTAssertNil(IPServicesPresentation.referenceAddress(for: .disabled), "чтения нет — сравнивать не с чем")
    }

    // MARK: - Форма

    /// Что вернуть на запрос: адрес в теле, или отказ.
    private enum Reply {
        case body(String, status: Int = 200)
        case http(Int, body: String)
        case silent
    }

    private final class FakeChecker: IPChecking, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [IPServiceRequest] = []
        var reply: Reply = .silent
        /// Если задан — ответ ждёт, пока тест не отпустит его.
        var gate: Gate?

        var requests: [IPServiceRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

        func check(_ requests: [IPServiceRequest]) async -> [IPServiceReading] {
            lock.lock(); _requests += requests; lock.unlock()
            if let gate { await gate.pass() }
            return requests.map { request in
                switch reply {
                case .body(let text, let status):
                    let answer: IPServiceAnswer
                    switch AddressCheck.extractAddress(from: Data(text.utf8), field: request.jsonField) {
                    case .success(let value): answer = .address(value)
                    case .failure(let failure): answer = .failure(failure)
                    }
                    return IPServiceReading(
                        id: request.id, name: request.name, answer: answer,
                        trace: GeoServiceTrace(
                            service: request.name, url: request.url, httpStatus: status,
                            durationMilliseconds: 184, body: text
                        )
                    )
                case .http(let code, let body):
                    return IPServiceReading(
                        id: request.id, name: request.name, answer: .failure(.http(code)),
                        trace: GeoServiceTrace(
                            service: request.name, url: request.url, httpStatus: code,
                            durationMilliseconds: 63, body: body
                        )
                    )
                case .silent:
                    return IPServiceReading(
                        id: request.id, name: request.name, answer: .failure(.transport("таймаут запроса")),
                        trace: GeoServiceTrace(
                            service: request.name, url: request.url, durationMilliseconds: 5000,
                            failure: "таймаут запроса"
                        )
                    )
                }
            }
        }
    }

    private actor Gate {
        private var arrived = false
        private var continuation: CheckedContinuation<Void, Never>?

        func pass() async {
            arrived = true
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilArrived() async {
            while !arrived { await Task.yield() }
        }

        func release() { continuation?.resume(); continuation = nil }
    }

    private struct Harness {
        let model: IPServicesCardModel
        let settings: SettingsStore
        let checker: FakeChecker
    }

    private func makeHarness(
        reference: String?? = .some(nil), last: AddressCheckReport? = nil
    ) -> Harness {
        let settings = SettingsStore(defaults: defaults, secrets: secrets)
        let checker = FakeChecker()
        let referenceValue = reference ?? nil
        let model = IPServicesCardModel(
            settings: settings, checker: checker,
            reference: { referenceValue }, lastCheck: { last }
        )
        return Harness(model: model, settings: settings, checker: checker)
    }

    func test_the_form_opens_with_the_first_character_and_check_needs_an_address() {
        let h = makeHarness()
        XCTAssertFalse(h.model.isFormVisible)
        XCTAssertFalse(h.model.canCheck)

        h.model.url = "   "
        XCTAssertFalse(h.model.isFormVisible, "пробелы — не адрес")

        h.model.url = "https://api.myip.example/v4"
        XCTAssertTrue(h.model.isFormVisible)
        XCTAssertTrue(h.model.canCheck)
        XCTAssertNil(h.model.result)
        XCTAssertFalse(h.model.canSave)
    }

    func test_a_matching_address_can_be_saved_and_the_name_comes_from_the_host() async {
        let h = makeHarness(reference: address)
        h.checker.reply = .body(#"{"status":"ok","data":{"ip":"203.0.113.28"}}"#)
        h.model.url = "https://api.myip.example/v4?format=json"
        h.model.field = "data.ip"

        await h.model.check()

        let result = try? XCTUnwrap(h.model.result)
        XCTAssertEqual(result?.text, "Адрес 203.0.113.28 совпадает с текущим адресом выхода")
        XCTAssertEqual(result?.tone, .ok)
        XCTAssertEqual(result?.meta, "200 · 184 мс")
        XCTAssertEqual(result?.highlight, address)
        XCTAssertEqual(result?.body, #"{"status":"ok","data":{"ip":"203.0.113.28"}}"#)
        XCTAssertTrue(h.model.canSave)
        XCTAssertEqual(h.model.name, "myip")
        XCTAssertFalse(h.model.isChecking)
        XCTAssertEqual(h.checker.requests.first?.jsonField, "data.ip")
        XCTAssertEqual(h.checker.requests.first?.url, "https://api.myip.example/v4?format=json")
    }

    func test_without_a_reference_the_answer_is_amber_but_saveable() async {
        let h = makeHarness(reference: nil)
        h.checker.reply = .body("203.0.113.28\n")
        h.model.url = "https://whoami.example/raw"

        await h.model.check()

        XCTAssertEqual(h.model.result?.tone, .degraded)
        XCTAssertEqual(
            h.model.result?.text,
            "Адрес 203.0.113.28. Сравнить не с чем — адрес выхода ещё не проверен"
        )
        XCTAssertTrue(h.model.canSave)
    }

    func test_another_exit_ipv6_a_missing_field_and_a_refusal_cannot_be_saved() async {
        let h = makeHarness(reference: address)
        h.model.url = "https://whoami.example/raw"

        h.checker.reply = .body("198.51.100.7\n")
        await h.model.check()
        XCTAssertEqual(h.model.result?.tone, .blocked)
        XCTAssertTrue(h.model.result?.text.hasPrefix("Сервис назвал 198.51.100.7, текущий адрес выхода — 203.0.113.28.") == true)
        XCTAssertFalse(h.model.canSave)

        h.checker.reply = .body("2001:db8:85a3::8a2e:370:7334\n")
        await h.model.check()
        XCTAssertEqual(h.model.result?.tone, .degraded)
        XCTAssertFalse(h.model.canSave, "IPv6 — янтарный, но сохранить нельзя")

        h.model.field = "data.ip"
        h.checker.reply = .body(#"{"ip":"203.0.113.28"}"#)
        await h.model.check()
        XCTAssertEqual(h.model.result?.text, "В ответе нет поля data.ip")
        XCTAssertFalse(h.model.canSave)

        h.checker.reply = .http(401, body: #"{"error":"invalid api key"}"#)
        await h.model.check()
        XCTAssertEqual(h.model.result?.text, "Сервис отказал: 401")
        XCTAssertEqual(h.model.result?.meta, "401 · 63 мс")
        XCTAssertEqual(h.model.result?.body, #"{"error":"invalid api key"}"#)
        XCTAssertNil(h.model.result?.highlight)
        XCTAssertFalse(h.model.canSave)

        h.checker.reply = .silent
        await h.model.check()
        XCTAssertEqual(h.model.result?.text, "Сервис не ответил: таймаут запроса")
        XCTAssertEqual(h.model.result?.meta, "нет ответа · 5000 мс")
        XCTAssertNil(h.model.result?.body)
        XCTAssertFalse(h.model.canSave)
    }

    func test_an_address_without_a_scheme_is_refused_before_any_request() async {
        let h = makeHarness(reference: address)
        h.model.url = "myip.example/ip"

        await h.model.check()

        XCTAssertEqual(h.model.error, IPServiceListError.invalidURL.displayText)
        XCTAssertTrue(h.checker.requests.isEmpty, "сеть ради заведомого отказа не нужна")
        XCTAssertNil(h.model.result)
    }

    func test_header_values_travel_with_the_request_but_secrets_stay_out_of_the_service() async throws {
        let h = makeHarness(reference: address)
        h.checker.reply = .body("203.0.113.28")
        h.model.url = "https://api.myip.example/v4"
        h.model.addHeader()
        h.model.addHeader()
        h.model.addHeader()
        h.model.headers[0].name = "Accept"
        h.model.headers[0].value = "text/plain"
        h.model.headers[1].name = "X-Api-Key"
        h.model.headers[1].value = "k3y-value-77"
        h.model.headers[1].secret = true
        h.model.headers[2].value = "без имени"

        await h.model.check()

        let request = try XCTUnwrap(h.checker.requests.first)
        XCTAssertEqual(request.headers, ["Accept": "text/plain", "X-Api-Key": "k3y-value-77"])
        let service = try XCTUnwrap(h.model.result?.service)
        XCTAssertEqual(service.headers, [
            IPServiceHeader(name: "Accept", value: "text/plain", secret: false),
            IPServiceHeader(name: "X-Api-Key", value: nil, secret: true),
        ])
        XCTAssertFalse(String(describing: service).contains("k3y-value-77"))
    }

    func test_any_edit_of_what_was_checked_drops_the_result() async {
        let h = makeHarness(reference: address)
        h.checker.reply = .body("203.0.113.28")
        h.model.url = "https://whoami.example/raw"
        h.model.addHeader()

        func checked() async {
            await h.model.check()
            XCTAssertTrue(h.model.canSave)
        }

        await checked()
        h.model.url = "https://whoami.example/other"
        XCTAssertNil(h.model.result)
        XCTAssertFalse(h.model.canSave)

        await checked()
        h.model.field = "ip"
        XCTAssertNil(h.model.result)

        h.checker.reply = .body(#"{"ip":"203.0.113.28"}"#)
        await checked()
        h.model.headers[0].name = "X-Key"
        XCTAssertNil(h.model.result)

        await checked()
        h.model.headers[0].secret = true
        XCTAssertNil(h.model.result)

        await checked()
        h.model.removeHeader(id: h.model.headers[0].id)
        XCTAssertNil(h.model.result)

        await checked()
        h.model.name = "другое"
        XCTAssertNotNil(h.model.result, "название к проверке не относится")
        XCTAssertTrue(h.model.canSave)
    }

    func test_an_answer_to_an_earlier_edit_is_not_shown() async {
        let h = makeHarness(reference: address)
        let gate = Gate()
        h.checker.gate = gate
        h.checker.reply = .body("203.0.113.28")
        h.model.url = "https://whoami.example/raw"

        let running = Task { await h.model.check() }
        await gate.waitUntilArrived()
        XCTAssertTrue(h.model.isChecking)
        XCTAssertFalse(h.model.canCheck, "повторное нажатие во время запроса игнорируется")

        h.model.url = "https://whoami.example/other"
        XCTAssertFalse(h.model.isChecking, "правка снимает ожидание ответа")
        await gate.release()
        await running.value

        XCTAssertNil(h.model.result, "ответ на прежний адрес не показывается")
        XCTAssertFalse(h.model.canSave)
        XCTAssertFalse(h.model.isChecking)
    }

    // MARK: - Сохранение

    func test_saving_adds_the_service_keeps_secrets_in_the_store_and_resets_the_form() async throws {
        let h = makeHarness(reference: address)
        h.checker.reply = .body(#"{"data":{"ip":"203.0.113.28"}}"#)
        h.model.url = "https://api.myip.example/v4"
        h.model.field = "data.ip"
        h.model.addHeader()
        h.model.headers[0].name = "X-Api-Key"
        h.model.headers[0].value = "k3y-value-77"
        h.model.headers[0].secret = true
        await h.model.check()
        h.model.name = "  my ip "

        h.model.save()

        let added = try XCTUnwrap(h.settings.ipService(named: "my ip"))
        XCTAssertEqual(added.url, "https://api.myip.example/v4")
        XCTAssertEqual(added.jsonField, "data.ip")
        XCTAssertTrue(added.enabled)
        XCTAssertEqual(h.settings.ipServiceRequest(for: added).headers, ["X-Api-Key": "k3y-value-77"])
        let stored = try XCTUnwrap(defaults.string(forKey: "ipServices"))
        XCTAssertFalse(stored.contains("k3y-value-77"))

        XCTAssertEqual(h.model.url, "")
        XCTAssertEqual(h.model.field, "")
        XCTAssertEqual(h.model.name, "")
        XCTAssertTrue(h.model.headers.isEmpty)
        XCTAssertNil(h.model.result)
        XCTAssertNil(h.model.error)
        XCTAssertFalse(h.model.isFormVisible)
    }

    func test_a_result_that_is_not_good_is_never_saved() async {
        let h = makeHarness(reference: address)
        h.checker.reply = .body("198.51.100.7")
        h.model.url = "https://whoami.example/raw"
        await h.model.check()

        h.model.save()

        XCTAssertEqual(h.settings.ipServices.map(\.name), ["geojs"])
        XCTAssertNotNil(h.model.result, "форма остаётся как была")
    }

    func test_a_duplicate_name_is_refused_with_the_stores_text_and_the_result_stays() async {
        let h = makeHarness(reference: address)
        h.checker.reply = .body("203.0.113.28")
        h.model.url = "https://geojs.example/ip"
        await h.model.check()
        h.model.name = "GeoJS"

        h.model.save()

        XCTAssertEqual(h.model.error, "Сервис с таким именем уже есть")
        XCTAssertNotNil(h.model.result)
        XCTAssertEqual(h.settings.ipServices.count, 1)
    }

    func test_cancel_clears_the_form_and_the_error() async {
        let h = makeHarness(reference: address)
        h.checker.reply = .body("203.0.113.28")
        h.model.url = "https://whoami.example/raw"
        h.model.addHeader()
        await h.model.check()
        h.model.name = "x"

        h.model.cancel()

        XCTAssertEqual(h.model.url, "")
        XCTAssertEqual(h.model.name, "")
        XCTAssertTrue(h.model.headers.isEmpty)
        XCTAssertNil(h.model.result)
        XCTAssertFalse(h.model.isFormVisible)
    }

    func test_a_secret_store_failure_keeps_the_service_out_and_says_why() async {
        let settings = SettingsStore(defaults: defaults, secrets: FailingSecretStore())
        let checker = FakeChecker()
        checker.reply = .body("203.0.113.28")
        let model = IPServicesCardModel(
            settings: settings, checker: checker, reference: { self.address }, lastCheck: { nil }
        )
        model.url = "https://whoami.example/raw"
        model.addHeader()
        model.headers[0].name = "X-Key"
        model.headers[0].value = "k3y-value-77"
        model.headers[0].secret = true
        await model.check()

        model.save()

        XCTAssertEqual(settings.ipServices.map(\.name), ["geojs"])
        XCTAssertTrue(model.error?.hasPrefix("Не удалось сохранить секретные заголовки") == true)
        XCTAssertFalse(model.error?.contains("k3y-value-77") == true)
    }

    // MARK: - Список

    func test_toggling_and_removing_go_through_the_store_and_its_refusals_become_the_error_line() throws {
        let h = makeHarness()
        let builtin = IPService.geojs

        h.model.setEnabled(false, id: builtin.id)
        XCTAssertEqual(h.model.error, "Последний активный сервис выключить нельзя")
        XCTAssertTrue(h.settings.activeIPServices.contains { $0.id == builtin.id })

        h.model.remove(id: builtin.id)
        XCTAssertEqual(
            h.model.error,
            "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
        )

        XCTAssertTrue(h.settings.addIPService(service("myip")).isSuccess)
        h.model.setEnabled(false, id: builtin.id)
        XCTAssertNil(h.model.error, "удачное действие снимает прежнюю ошибку")
        XCTAssertEqual(h.settings.activeIPServices.map(\.name), ["myip"])

        h.model.remove(id: "id-myip")
        XCTAssertEqual(h.settings.ipServices.map(\.name), ["geojs"])
        XCTAssertTrue(h.settings.ipServices[0].enabled, "удалили так, что активных нет — встроенный включается")
    }

    func test_rows_come_from_the_settings_and_the_last_check_of_the_guard() {
        let last = check([("geojs", address)])
        let h = makeHarness(last: last)
        XCTAssertEqual(h.model.rows.map(\.name), ["geojs"])
        XCTAssertEqual(h.model.rows.first?.last, .address(address, milliseconds: 142))
        XCTAssertEqual(h.model.consentText, "нужен ответ единственного сервиса")
    }
}

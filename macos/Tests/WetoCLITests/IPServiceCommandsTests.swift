import XCTest
@testable import WetoCLI
import WetoCore
import WetoShared
import WetoSystem

/// `weto ipservice …` против временного набора и каталога. Граница сети — поддельный
/// `HTTPFetching`: разбор ответа, проверка и настройки здесь настоящие.
@MainActor
final class IPServiceCommandsTests: XCTestCase {

    private var h: CLIHarness!
    private let myip = "https://myip.example.com/ip"
    private let address = "203.0.113.28"

    override func setUp() async throws {
        h = CLIHarness()
    }

    override func tearDown() async throws {
        h.tearDown()
    }

    private func reopened() -> SettingsStore {
        SettingsStore(defaults: h.defaults, secrets: FileSecretStore(directory: h.paths.dataDirectory))
    }

    private func names(_ store: SettingsStore) -> [String] {
        store.ipServices.map { "\($0.name):\($0.enabled ? "on" : "off")" }
    }

    private var all: String { (h.output.lines + h.output.errors).joined(separator: "\n") }

    private func liveGuard(check: GuardStatus.AddressCheckStatus? = nil, reading: String? = "203.0.113.28") throws {
        h.guardProcess.alive = [4100]
        var status = GuardStatus(
            pid: 4100, updatedAt: h.now, lastProbeAt: nil,
            phase: .init(kind: "protected", title: "На страже", action: "цели работают", evidence: "—"),
            pauseDeadline: nil,
            reading: reading.map { .init(ip: $0, country: "KZ", confirmedCountry: "KZ", confirmSource: "freeipapi") },
            outgoing: .init(interface: "utun6", address: "198.18.0.1"),
            vpn: .init(kind: "tunnel", name: "utun6", status: "carrying", via: nil),
            targets: [], pauseCeilingSeconds: 60
        )
        status.ipServices = ["geojs", "myip"]
        status.addressCheck = check
        try status.write(to: h.paths.statusFile)
    }

    // MARK: - add

    func test_a_service_that_names_the_current_address_is_added_and_enabled() {
        h.ipServer.serve(myip, "203.0.113.28\n")

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.success, all)

        XCTAssertEqual(h.output.lines, [
            "Ответ: 200 за 41 мс",
            "Тело: 203.0.113.28",
            "Адрес 203.0.113.28 совпадает с текущим адресом выхода",
            "Сервис myip добавлен и включён.",
        ])
        XCTAssertEqual(names(reopened()), ["geojs:on", "myip:on"])
    }

    func test_the_reference_is_the_address_the_running_guard_remembers() throws {
        h.ipServer.serve(myip, "198.51.100.7")
        try liveGuard(reading: "198.51.100.7")

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.success, all)
        XCTAssertTrue(h.output.lines.contains("Адрес 198.51.100.7 совпадает с текущим адресом выхода"))
        XCTAssertEqual(h.ipServer.requests.map(\.url), [myip], "активные сервисы не опрашивались: опора известна")
    }

    func test_a_service_that_names_another_address_is_refused() {
        h.ipServer.serve(myip, "198.51.100.7")

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.failure)

        XCTAssertTrue(h.output.lines.contains {
            $0.hasPrefix("Сервис назвал 198.51.100.7, текущий адрес выхода — 203.0.113.28. Провайдер выпускает")
        }, all)
        XCTAssertEqual(h.output.errors, ["Сервис не добавлен."])
        XCTAssertEqual(names(reopened()), ["geojs:on"])
    }

    func test_without_a_reference_the_service_is_added_anyway() {
        h.ipServer.serve(Constants.geojsIPURL, "", status: 500)
        h.ipServer.serve(myip, "198.51.100.7")

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.success, all)
        XCTAssertTrue(h.output.lines.contains("Адрес 198.51.100.7. Сравнить не с чем — адрес выхода ещё не проверен"))
        XCTAssertEqual(reopened().ipServices.count, 2)
    }

    func test_an_ipv6_answer_is_refused_with_the_hint() {
        h.ipServer.serve(myip, "2001:db8::1")

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.failure)
        XCTAssertTrue(h.output.lines.contains {
            $0.hasPrefix("Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4.")
        }, all)
        XCTAssertEqual(reopened().ipServices.count, 1)
    }

    func test_a_field_path_picks_the_address_out_of_json() {
        h.ipServer.serve(myip, "{\"data\":{\"ip\":\"203.0.113.28\"}}")

        XCTAssertEqual(h.run("ipservice add myip \(myip) --field data.ip"), ExitCode.success, all)
        XCTAssertEqual(reopened().ipService(named: "myip")?.jsonField, "data.ip")
    }

    func test_a_missing_field_and_a_json_answer_without_a_field_are_named() {
        h.ipServer.serve(myip, "{\"ip\":\"203.0.113.28\"}")

        XCTAssertEqual(h.run("ipservice add myip \(myip) --field data.ip"), ExitCode.failure)
        XCTAssertTrue(h.output.lines.contains("В ответе нет поля data.ip"), all)

        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.failure)
        XCTAssertTrue(h.output.lines.contains(
            "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        ), all)
        XCTAssertEqual(reopened().ipServices.count, 1)
    }

    func test_an_http_refusal_and_a_silent_service_are_named() {
        h.ipServer.serve(myip, "denied", status: 401)
        XCTAssertEqual(h.run("ipservice add myip \(myip)"), ExitCode.failure)
        XCTAssertTrue(h.output.lines.contains("Сервис отказал: 401"), all)

        XCTAssertEqual(h.run("ipservice add quiet https://quiet.example.com/ip"), ExitCode.failure)
        XCTAssertTrue(h.output.lines.contains { $0.hasPrefix("Сервис не ответил: ") }, all)
        XCTAssertEqual(reopened().ipServices.count, 1)
    }

    func test_a_duplicate_name_is_refused_before_any_request() {
        XCTAssertEqual(h.run("ipservice add GeoJS \(myip)"), ExitCode.failure)
        XCTAssertEqual(h.output.errors, ["Сервис с таким именем уже есть"])
        XCTAssertTrue(h.ipServer.requests.isEmpty, "сеть не трогалась")
    }

    func test_a_bad_url_and_an_empty_name_are_usage_errors() {
        XCTAssertEqual(h.run("ipservice add myip ftp://example.com/ip"), ExitCode.usage)
        XCTAssertEqual(h.cli.execute(.ipServiceAdd(NewIPService(name: "  ", url: myip))), ExitCode.usage)
        XCTAssertTrue(h.ipServer.requests.isEmpty)
    }

    // MARK: - Заголовки

    func test_a_secret_header_reaches_the_request_and_only_the_secret_store() throws {
        h.ipServer.serve(myip, "203.0.113.28")
        h.stdinLines = ["k3y-value-77"]

        XCTAssertEqual(
            h.run("ipservice add myip \(myip) --header Accept=text/plain --secret-header X-Access-Key"),
            ExitCode.success, all
        )

        let sent = try XCTUnwrap(h.ipServer.requests.last { $0.url == myip }).headers
        XCTAssertEqual(sent["X-Access-Key"], "k3y-value-77")
        XCTAssertEqual(sent["Accept"], "text/plain")
        XCTAssertEqual(h.stdin.prompts, ["Значение заголовка X-Access-Key: "])

        let service = try XCTUnwrap(reopened().ipService(named: "myip"))
        XCTAssertEqual(service.headers.map(\.name), ["Accept", "X-Access-Key"])
        XCTAssertEqual(service.headers[0].value, "text/plain")
        XCTAssertTrue(service.headers[1].secret)
        XCTAssertNil(service.headers[1].value)

        let stored = h.defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
        XCTAssertFalse(stored.contains("k3y-value-77"), "в настройках секрета нет")
        let file = h.paths.dataDirectory.appendingPathComponent(Constants.ipServiceSecretsAccount)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("k3y-value-77"))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode.map { $0 & 0o777 }, 0o600)
        XCTAssertFalse(all.contains("k3y-value-77"), "в выводе секрета нет")
    }

    func test_secret_values_are_read_one_line_per_flag_in_order() throws {
        h.ipServer.serve(myip, "203.0.113.28")
        h.stdinLines = ["first", "second"]

        XCTAssertEqual(
            h.run("ipservice add myip \(myip) --secret-header X-One --secret-header X-Two"),
            ExitCode.success, all
        )

        let service = try XCTUnwrap(reopened().ipService(named: "myip"))
        let request = reopened().ipServiceRequest(for: service)
        XCTAssertEqual(request.headers, ["X-One": "first", "X-Two": "second"])
    }

    func test_a_missing_secret_line_is_a_usage_error() {
        h.ipServer.serve(myip, "203.0.113.28")

        XCTAssertEqual(h.run("ipservice add myip \(myip) --secret-header X-One"), ExitCode.usage)
        XCTAssertTrue(h.output.errors.last?.contains("X-One") ?? false, all)
        XCTAssertEqual(reopened().ipServices.count, 1)
        XCTAssertTrue(h.ipServer.requests.isEmpty)
    }

    func test_a_refused_service_leaves_no_secret_behind() {
        h.ipServer.serve(myip, "198.51.100.7")
        h.stdinLines = ["hidden"]

        XCTAssertEqual(h.run("ipservice add myip \(myip) --secret-header X-One"), ExitCode.failure)
        let file = h.paths.dataDirectory.appendingPathComponent(Constants.ipServiceSecretsAccount)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_removing_a_service_forgets_its_secrets() {
        h.ipServer.serve(myip, "203.0.113.28")
        h.stdinLines = ["hidden"]
        h.run("ipservice add myip \(myip) --secret-header X-One")
        let file = h.paths.dataDirectory.appendingPathComponent(Constants.ipServiceSecretsAccount)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        XCTAssertEqual(h.run("ipservice remove myip"), ExitCode.success, all)
        XCTAssertEqual(h.output.lines.last, "Сервис myip удалён.")
        XCTAssertEqual(names(reopened()), ["geojs:on"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Системная установка, команду дал не root: подсказка называет команду,
    /// а значений заголовков в ней нет.
    func test_the_sudo_hint_never_carries_header_values() {
        h.installSystemGuard()

        XCTAssertEqual(
            h.run("ipservice add myip \(myip) --header Authorization=Bearer-abc123 --secret-header X-Key"),
            ExitCode.failure
        )

        let hint = h.output.errors.joined()
        XCTAssertEqual(
            hint,
            "охрана установлена на всю машину — sudo weto ipservice add myip \(myip) "
                + "--header Authorization=<значение> --secret-header X-Key"
        )
        XCTAssertFalse(hint.contains("abc123"))
        XCTAssertTrue(h.ipServer.requests.isEmpty)
    }

    // MARK: - test, on, off, remove

    func test_test_checks_an_existing_service_with_its_stored_secrets() throws {
        h.ipServer.serve(myip, "203.0.113.28")
        h.stdinLines = ["hidden"]
        h.run("ipservice add myip \(myip) --secret-header X-One")

        XCTAssertEqual(h.run("ipservice test myip"), ExitCode.success, all)
        XCTAssertTrue(h.output.lines.contains("Адрес 203.0.113.28 совпадает с текущим адресом выхода"))
        // Адрес выхода спрашивают geojs и myip параллельно, и «последний» запрос от гонки
        // зависит: проверяются все запросы именно к проверяемому сервису.
        let toService = h.ipServer.requests.filter { $0.url == myip }
        XCTAssertFalse(toService.isEmpty, "сервис не спрашивали")
        XCTAssertTrue(toService.allSatisfy { $0.headers["X-One"] == "hidden" }, "\(toService)")

        XCTAssertEqual(h.run("ipservice test nothing"), ExitCode.failure)
        XCTAssertTrue(h.output.errors.last?.contains("Такого сервиса нет") ?? false)
        XCTAssertEqual(names(reopened()), ["geojs:on", "myip:on"], "проверка ничего не меняет")
    }

    func test_off_and_on_switch_a_service_but_the_last_active_stays() {
        h.ipServer.serve(myip, "203.0.113.28")
        h.run("ipservice add myip \(myip)")

        XCTAssertEqual(h.run("ipservice off geojs"), ExitCode.success)
        XCTAssertEqual(names(reopened()), ["geojs:off", "myip:on"])
        XCTAssertEqual(h.output.lines.last, "Сервис geojs выключен")

        XCTAssertEqual(h.run("ipservice off myip"), ExitCode.failure)
        XCTAssertEqual(h.output.errors.last, "Последний активный сервис выключить нельзя")

        XCTAssertEqual(h.run("ipservice on geojs"), ExitCode.success)
        XCTAssertEqual(h.output.lines.last, "Сервис geojs включён")
        XCTAssertEqual(names(reopened()), ["geojs:on", "myip:on"])
    }

    func test_the_builtin_service_cannot_be_removed() {
        XCTAssertEqual(h.run("ipservice remove geojs"), ExitCode.failure)
        XCTAssertEqual(
            h.output.errors.last,
            "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
        )
    }

    /// Правка списка вердикт не обесценивает: изменением конфигурации охраны она не считается.
    func test_editing_the_list_does_not_count_as_a_guard_configuration_change() {
        h.ipServer.serve(myip, "203.0.113.28")
        var changes: [GuardConfigurationChange] = []
        h.settings.onGuardConfigurationChange { changes.append($0) }

        h.run("ipservice add myip \(myip)")
        h.run("ipservice off geojs")
        h.run("ipservice remove myip")

        XCTAssertTrue(changes.isEmpty, "\(changes)")
        XCTAssertEqual(names(h.settings), ["geojs:on"], "последний активный ушёл — встроенный включился")
    }

    // MARK: - list

    func test_list_shows_a_line_per_service_and_the_consent() {
        h.ipServer.serve(myip, "203.0.113.28")
        h.stdinLines = ["hidden"]
        h.run("ipservice add myip \(myip) --header Accept=text/plain --secret-header X-One")
        h.run("ipservice off geojs")
        h.output.reset()

        XCTAssertEqual(h.run("ipservice list"), ExitCode.success)

        XCTAssertEqual(h.output.lines, [
            "выкл  geojs  https://get.geojs.io/v1/ip.json  поле ip",
            "вкл   myip   https://myip.example.com/ip  весь ответ  заголовков: 2",
            "Согласие: нужен ответ единственного сервиса",
        ])
        XCTAssertFalse(all.contains("hidden"))
    }

    /// Охрана жива и знает, что назвал каждый сервис, — последний адрес в строке.
    func test_list_names_the_last_address_of_each_service_when_the_guard_runs() throws {
        h.ipServer.serve(myip, "203.0.113.28")
        h.run("ipservice add myip \(myip)")
        h.output.reset()
        try liveGuard(check: GuardStatus.AddressCheckStatus(
            checkedAt: h.now, outcome: "insufficient", address: nil,
            answers: [
                .init(name: "geojs", address: address, failure: nil),
                .init(name: "myip", address: nil, failure: "Сервис не ответил: таймаут запроса"),
            ]
        ))

        XCTAssertEqual(h.run("ipservice list"), ExitCode.success)

        XCTAssertEqual(h.output.lines, [
            "вкл   geojs  https://get.geojs.io/v1/ip.json  поле ip  203.0.113.28",
            "вкл   myip   https://myip.example.com/ip  весь ответ",
            "Согласие: оба сервиса, один и тот же адрес",
        ])
    }

    // MARK: - status

    func test_status_names_the_active_services_and_the_last_address_check() throws {
        try liveGuard(check: GuardStatus.AddressCheckStatus(
            checkedAt: h.now, outcome: "insufficient", address: nil,
            answers: [
                .init(name: "geojs", address: address, failure: nil),
                .init(name: "myip", address: nil, failure: "Сервис не ответил: таймаут запроса"),
            ]
        ))

        XCTAssertEqual(h.run("status"), ExitCode.success)
        XCTAssertTrue(h.output.lines.contains("Сервисы:  geojs, myip"), all)
        XCTAssertTrue(h.output.lines.contains("Адрес:    myip не ответил"), all)

        h.output.reset()
        XCTAssertEqual(h.run("status --json"), ExitCode.success)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(h.output.lines.joined().utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["ipServices"] as? [String], ["geojs", "myip"])
        let check = try XCTUnwrap(object["addressCheck"] as? [String: Any])
        XCTAssertEqual(check["outcome"] as? String, "insufficient")
        let answers = try XCTUnwrap(check["answers"] as? [[String: Any]])
        XCTAssertEqual(answers[0]["address"] as? String, address)
        XCTAssertEqual(answers[1]["failure"] as? String, "Сервис не ответил: таймаут запроса")
    }

    func test_status_of_an_agreement_and_of_a_disagreement() {
        func text(_ outcome: String, _ address: String?, _ answers: [GuardStatus.AddressAnswerStatus]) -> String {
            GuardStatus.AddressCheckStatus(checkedAt: h.now, outcome: outcome, address: address, answers: answers).text
        }
        XCTAssertEqual(
            text("agreed", address, [.init(name: "geojs", address: address, failure: nil),
                                     .init(name: "myip", address: address, failure: nil),
                                     .init(name: "ifconfig", address: nil, failure: "x")]),
            "geojs, myip — 203.0.113.28; ifconfig не ответил"
        )
        XCTAssertEqual(
            text("disagreed", nil, [.init(name: "geojs", address: address, failure: nil),
                                     .init(name: "myip", address: address, failure: nil),
                                     .init(name: "ifconfig", address: "198.51.100.7", failure: nil)]),
            "geojs, myip — 203.0.113.28; ifconfig — 198.51.100.7"
        )
    }

    func test_the_summary_without_a_guard_names_the_services() {
        h.run("target add claude")
        XCTAssertEqual(h.run("status"), ExitCode.notRunning)
        XCTAssertTrue(h.output.lines.contains("Сервисы:  geojs"), all)
    }

    // MARK: - check без охраны

    func test_check_without_a_guard_pauses_on_disagreeing_address_services() {
        h.run("target add claude")
        h.ipServer.serve(myip, "198.51.100.7")
        h.stdinLines = []
        h.settings.addIPService(IPService.custom(name: "myip", url: myip, jsonField: nil, headers: []))
        h.output.reset()

        XCTAssertEqual(h.run("check"), ExitCode.notRunning)

        XCTAssertTrue(h.output.lines.contains {
            $0.hasPrefix("Вердикт:  Сервисы адреса разошлись: geojs — 203.0.113.28; myip — 198.51.100.7")
        }, all)
        XCTAssertTrue(h.guardProcess.checksRequested.isEmpty)
    }

    /// Локальная улика (туннель не поднят) весомее расхождения сервисов: она завершает цели,
    /// а «не доказано» только ставило бы их на паузу.
    func test_check_without_a_guard_keeps_the_local_evidence_over_a_disagreement() {
        h.run("target add claude")
        h.run("vpn set --tunnel wg0")
        h.ipServer.serve(myip, "198.51.100.7")
        h.settings.addIPService(IPService.custom(name: "myip", url: myip, jsonField: nil, headers: []))
        h.output.reset()

        XCTAssertEqual(h.run("check"), ExitCode.notRunning)

        XCTAssertTrue(h.output.lines.contains(
            "Вердикт:  VPN-туннель wg0 не поднят — работающая охрана завершила бы цели"
        ), all)
        XCTAssertTrue(h.output.lines.contains { $0.hasPrefix("Адрес:") }, "расхождение всё равно показано: \(all)")
    }

    // MARK: - Аргументы и справка

    func test_bad_arguments_exit_with_two() {
        for line in [
            "ipservice add only-a-name",
            "ipservice add myip \(myip) --field",
            "ipservice add myip \(myip) --header no-equals",
            "ipservice add myip \(myip) --bogus x",
            "ipservice on",
            "ipservice off a b",
            "ipservice list extra",
            "ipservice frobnicate",
        ] {
            let arguments = line.split(separator: " ").map(String.init)
            guard case .failure = CommandParser.parse(arguments) else { return XCTFail("принято: \(line)") }
        }
    }

    func test_help_describes_the_object() {
        XCTAssertEqual(h.run("ipservice help"), ExitCode.success)
        XCTAssertTrue(h.output.lines.joined().contains("weto ipservice add <имя> <url>"))
        XCTAssertTrue(h.output.lines.joined().contains("--secret-header"))

        h.output.reset()
        h.run("help")
        XCTAssertTrue(h.output.lines.joined().contains("weto ipservice list | add <имя> <url> | test <имя> | on <имя> | off <имя> | remove <имя>"))
    }
}

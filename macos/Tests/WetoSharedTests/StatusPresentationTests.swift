import XCTest
@testable import WetoShared
import WetoCore

final class StatusPresentationTests: XCTestCase {

    private let reading = GeoReading(
        ip: "203.0.113.28",
        primaryCountry: "KZ",
        confirmedCountry: "KZ",
        confirmSource: .freeipapi
    )

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private var allReasons: [UnprovenReason] {
        [.geoUnavailable("таймаут запроса"), .addressChanged(observed: "198.51.100.7"), .confirmationUnavailable]
    }

    private var allEvidence: [UnsafeEvidence] {
        [.vpnAppNotRunning, .blacklistedIP("203.0.113.28"), .blockedCountry(code: "RU", source: "ipinfo"),
         .countryConflict(primary: "KZ", confirmed: "DE"), .notWhitelistedIP("203.0.113.28"),
         .notWhitelistedCountry("KZ"), .pauseExpired(ceiling: 60)]
    }

    /// Заголовок статуса — это состояние охраны, а не причина: шесть слов из `GuardPhase`,
    /// одинаковых на обеих платформах. Своего заголовка у представления больше нет.
    func test_phase_titles_are_the_six_canonical_words() {
        XCTAssertEqual(GuardPhase.disabled.title, "Охрана выключена")
        XCTAssertEqual(GuardPhase.verifying(cause: .coldStart).title, "Проверяю выход")
        XCTAssertEqual(GuardPhase.protected(reading).title, "На страже")
        XCTAssertEqual(
            GuardPhase.interference(reading, reason: .confirmationUnavailable).title,
            "На страже",
            "тот же заголовок, что у protected — разница в улике строкой ниже и в цвете щита"
        )
        XCTAssertEqual(GuardPhase.paused(since: t0, reason: .confirmationUnavailable).title, "Выход не подтверждён")
        XCTAssertEqual(GuardPhase.danger(.pauseExpired(ceiling: 60)).title, "Небезопасно")
    }

    // MARK: - Объяснение тремя строками (что сделано, почему, что дальше)

    /// Таблица «состояние × причина» без пустых клеток: каждая фаза с каждой уликой даёт три непустые строки.
    func test_every_phase_and_reason_combination_has_three_lines() {
        var phases: [GuardPhase] = [.disabled, .protected(reading)]
        for cause in [VerdictStaleness.Cause.coldStart, .networkChanged] {
            phases.append(.verifying(cause: cause))
        }
        for reason in allReasons {
            phases.append(.paused(since: t0, reason: reason))
            phases.append(.interference(reading, reason: reason))
        }
        for evidence in allEvidence { phases.append(.danger(evidence)) }

        for phase in phases {
            let explanation = StatusPresentation.explanation(for: phase)
            for text in [explanation.title, explanation.action, explanation.evidence, explanation.next] {
                XCTAssertFalse(text.isEmpty, "пустая клетка у \(phase)")
                XCTAssertFalse(text.contains("Optional") || text.contains("nil"), "сырой опционал у \(phase): \(text)")
            }
            XCTAssertEqual(explanation.title, phase.title)
        }
    }

    /// Проба в полёте, вердикта про текущий путь ещё нет — но цели работают: пауза
    /// начинается с плохого результата, а не с его ожидания. Ни «на паузе», ни отсчёта.
    func test_verifying_explains_the_lost_verdict_while_targets_keep_running() {
        let e = StatusPresentation.explanation(for: .verifying(cause: .coldStart))
        XCTAssertEqual(e.title, "Проверяю выход")
        XCTAssertEqual(e.action, "Цели работают")
        XCTAssertEqual(e.evidence, "Прежний вердикт не годится: вердикта ещё не было")
        XCTAssertEqual(e.next, "Жду ответа сервисов о безопасности выхода")
    }

    func test_protected_names_the_exit() {
        let e = StatusPresentation.explanation(for: .protected(reading))
        XCTAssertEqual(e.action, "Цели работают")
        XCTAssertEqual(e.evidence, "Выход 203.0.113.28, страна KZ подтверждена freeipapi")
        XCTAssertEqual(e.next, "Дальше ничего делать не нужно")
    }

    /// Обещать «ещё N проб — и пауза» больше нечем: счёта неудачных проб у охраны нет,
    /// и первый же неответ ставит на паузу. Поэтому строка «что дальше» у интерференции
    /// говорит про улику, а не про отсчёт, — и обещание проверяется прогоном настоящей
    /// машины: доказанная неизменность адреса существует ровно до первого неответа,
    /// который уводит в паузу немедленно.
    func test_interference_promises_no_countdown_because_silence_pauses_at_once() {
        var machine = GuardMachine(phase: .protected(reading))
        let detail = "таймаут запроса"

        // Единственный вход сюда: ipinfo молчит, резерв назвал прежний адрес.
        XCTAssertEqual(machine.apply(.verdict(.safe, geo: .degraded(previous: reading, detail: detail)), at: t0), .none)
        XCTAssertEqual(machine.phase, .interference(reading, reason: .geoUnavailable(detail)))
        let e = StatusPresentation.explanation(for: machine.phase)
        XCTAssertEqual(e.title, "На страже")
        XCTAssertEqual(e.action, "Цели работают")
        XCTAssertEqual(e.evidence, "Сервисы адреса не ответили, ipinfo назвал прежний адрес 203.0.113.28")
        XCTAssertEqual(e.next, "Адрес 203.0.113.28 доказанно тот же — жду ответа сервисов адреса")

        // Ответа нет вовсе — цели встают той же пробой, без всякого «ещё N».
        XCTAssertEqual(
            machine.apply(.verdict(.unproven(.geoUnavailable(detail)), geo: .unavailable(detail)), at: t0),
            .pause
        )
        guard case .paused = machine.phase else {
            return XCTFail("первый же неответ обязан ставить на паузу, а не \(machine.phase)")
        }
    }

    func test_paused_explains_the_ceiling() {
        let e = StatusPresentation.explanation(for: .paused(since: t0, reason: .confirmationUnavailable))
        XCTAssertEqual(e.title, "Выход не подтверждён")
        XCTAssertEqual(e.action, "Цели остановлены")
        XCTAssertEqual(e.evidence, "Подтверждающие сервисы недоступны")
        XCTAssertEqual(e.next, "Ждём ответа сервисов; возобновятся при подтверждении безопасного выхода, без него завершатся по истечении отсчёта")
    }

    func test_danger_forbids_launch() {
        let e = StatusPresentation.explanation(for: .danger(.blockedCountry(code: "RU", source: "ipinfo")))
        XCTAssertEqual(e.action, "Цели завершены")
        XCTAssertEqual(e.evidence, "Обнаружена страна RU по данным ipinfo")
        XCTAssertEqual(e.next, "Запуск запрещён до подтверждения безопасного выхода")
    }

    func test_disabled_tells_what_to_do() {
        let e = StatusPresentation.explanation(for: .disabled)
        XCTAssertEqual(e.action, "Цели работают")
        XCTAssertEqual(e.evidence, "Цели не выбраны — охрана ничего не завершает")
        XCTAssertEqual(e.next, "Добавьте приложение или команду в настройках")
    }

    /// Отсчёт до завершения стоит на пилюле каждой стоящей цели — в строке «что дальше»
    /// он только повторял их: два одинаковых таймера на одном экране.
    func test_paused_does_not_repeat_the_countdown_the_pills_show() {
        let e = StatusPresentation.explanation(for: .paused(since: t0, reason: .confirmationUnavailable))
        XCTAssertFalse(e.next.contains(" с "), "секунд в объяснении нет")
        XCTAssertFalse(e.next.contains(":"), "минут в объяснении нет")
    }

    // MARK: - Видимость блока объяснения в попапе

    /// Там, где охрана ничего не сделала с целями — целей нет (`.disabled`) или они
    /// работают штатно (`.protected`) — попап не объясняет ничего: заголовок, гео-показания,
    /// футер, как до появления паузы. Остальные четыре фазы объясняют себя всегда.
    func test_explanation_is_shown_only_where_something_happened_to_targets() {
        XCTAssertFalse(StatusPresentation.shouldExplain(.disabled))
        XCTAssertFalse(StatusPresentation.shouldExplain(.protected(reading)))

        XCTAssertTrue(StatusPresentation.shouldExplain(.verifying(cause: .coldStart)))
        XCTAssertTrue(StatusPresentation.shouldExplain(.interference(reading, reason: .confirmationUnavailable)))
        XCTAssertTrue(StatusPresentation.shouldExplain(.paused(since: t0, reason: .confirmationUnavailable)))
        XCTAssertTrue(StatusPresentation.shouldExplain(.danger(.pauseExpired(ceiling: 60))))
    }

    // MARK: - Подсказка про незапущенные цели

    func test_idle_targets_hint_only_when_protected() {
        XCTAssertEqual(StatusPresentation.idleTargets(for: .protected(reading)).hint, "— VPN можно выключать")
        XCTAssertNil(StatusPresentation.idleTargets(for: .paused(since: t0, reason: .confirmationUnavailable)).hint)
        XCTAssertNil(StatusPresentation.idleTargets(for: .danger(.vpnAppNotRunning)).hint)
    }

    /// Совет «VPN можно выключать» имеет смысл ровно в одном состоянии — когда
    /// охрана на страже и подтвердила безопасность.
    func test_idle_targets_hint_offers_to_disconnect_only_when_protected() {
        let notice = StatusPresentation.idleTargets(for: .protected(reading))

        XCTAssertEqual(notice.text, "Цели не запущены")
        XCTAssertEqual(notice.hint, "— VPN можно выключать")
    }

    /// После срабатывания охраны цели молчат не потому, что всё хорошо:
    /// VPN уже выключен, и советовать выключить его — ложь.
    func test_idle_targets_hint_is_silent_after_the_kill_switch() {
        let notice = StatusPresentation.idleTargets(for: .danger(.vpnAppNotRunning))

        XCTAssertEqual(notice.text, "Цели не запущены")
        XCTAssertNil(notice.hint, "выключенный VPN не повод советовать его выключить")
    }

    func test_idle_targets_hint_is_silent_while_paused() {
        XCTAssertNil(
            StatusPresentation.idleTargets(for: .paused(since: t0, reason: .confirmationUnavailable)).hint
        )
        XCTAssertNil(StatusPresentation.idleTargets(for: .verifying(cause: .coldStart)).hint)
    }

    func test_idle_targets_hint_is_silent_when_guard_is_off() {
        XCTAssertNil(StatusPresentation.idleTargets(for: .disabled).hint)
    }

    // MARK: - Строки по чтению и по отчёту пробы

    func test_lines_are_ip_and_both_sources() {
        XCTAssertEqual(
            StatusPresentation.lines(for: .protected(reading), reading: reading),
            [
                StatusLine(key: "IP", value: "203.0.113.28"),
                StatusLine(key: "ipinfo", value: "KZ"),
                StatusLine(key: "freeipapi", value: "KZ"),
            ]
        )
    }

    func test_lines_hide_the_reading_while_verifying() {
        XCTAssertEqual(
            StatusPresentation.lines(for: .verifying(cause: .coldStart), reading: reading),
            [StatusLine(key: "IP", value: "неизвестен"), StatusLine(key: "ipinfo", value: "—"),
             StatusLine(key: "подтверждение", value: "—")]
        )
    }

    /// Под паузой вердикт по-прежнему про этот путь — прошлое чтение показывать честно:
    /// именно оно объясняет, почему цели стоят, а не завершены.
    func test_paused_still_shows_the_last_known_reading() {
        let lines = StatusPresentation.lines(
            for: .paused(since: t0, reason: .geoUnavailable("таймаут запроса")), reading: reading
        )
        XCTAssertEqual(lines.map(\.value), ["203.0.113.28", "KZ", "KZ"])
    }

    // 1770000000 = 2026-02-02 02:40:00 UTC
    private let moment = Date(timeIntervalSince1970: 1_770_000_000)

    func test_silent_ipinfo_shows_who_failed_instead_of_blank_dashes() {
        let report = GeoProbeReport(
            ip: nil,
            ipinfo: .failed(.timedOut(nil)),
            confirmation: .notRequested,
            confirmSource: nil,
            hasNetworkPath: true,
            checkedAt: moment
        )

        XCTAssertEqual(
            StatusPresentation.lines(
                for: .paused(since: t0, reason: .geoUnavailable("таймаут запроса")),
                report: report,
                timeZone: TimeZone(identifier: "UTC")!
            ),
            [
                StatusLine(key: "ipinfo", value: "таймаут запроса"),
                StatusLine(key: "подтверждение", value: "не запрашивалось"),
                StatusLine(key: "сеть", value: "есть"),
                StatusLine(key: "Проверено", value: "02:40:00"),
            ]
        )
    }

    func test_successful_probe_names_the_address_and_the_service_that_answered() {
        let report = GeoProbeReport(
            ip: "203.0.113.28",
            ipinfo: .answered("KZ"),
            confirmation: .answered("KZ"),
            confirmSource: .freeipapi,
            hasNetworkPath: true,
            checkedAt: moment
        )

        XCTAssertEqual(
            StatusPresentation.lines(
                for: .protected(reading),
                report: report,
                timeZone: TimeZone(identifier: "UTC")!
            ),
            [
                StatusLine(key: "IP", value: "203.0.113.28"),
                StatusLine(key: "ipinfo", value: "KZ"),
                StatusLine(key: "freeipapi", value: "KZ"),
                StatusLine(key: "Проверено", value: "02:40:00"),
            ]
        )
    }

    // MARK: - Сервисы адреса

    private func answer(_ name: String, _ address: String) -> IPServiceReading {
        IPServiceReading(id: name, name: name, answer: .address(address))
    }

    private func silent(_ name: String) -> IPServiceReading {
        IPServiceReading(id: name, name: name, answer: .failure(.http(429)))
    }

    private func check(_ readings: IPServiceReading...) -> AddressCheckReport {
        AddressCheckReport(readings: readings, checkedAt: moment)
    }

    private let utc = TimeZone(identifier: "UTC")!

    private var fullReport: GeoProbeReport {
        GeoProbeReport(
            ip: "203.0.113.28", ipinfo: .answered("KZ"), confirmation: .answered("KZ"),
            confirmSource: .freeipapi, hasNetworkPath: true, checkedAt: moment.addingTimeInterval(-600)
        )
    }

    func test_agreement_names_the_services_and_shows_the_time_of_the_address_check() {
        let lines = StatusPresentation.lines(
            for: .protected(reading), report: fullReport,
            addressCheck: check(answer("geojs", "203.0.113.28"), answer("myip", "203.0.113.28")),
            timeZone: utc
        )
        XCTAssertEqual(lines, [
            StatusLine(key: "IP", value: "203.0.113.28"),
            StatusLine(key: "Адрес", value: "geojs, myip"),
            StatusLine(key: "ipinfo", value: "KZ"),
            StatusLine(key: "freeipapi", value: "KZ"),
            StatusLine(key: "Проверено", value: "02:40:00"),
        ])
    }

    func test_agreement_lists_the_silent_services_after_a_semicolon() {
        let one = StatusPresentation.lines(
            for: .protected(reading), report: fullReport,
            addressCheck: check(answer("geojs", "203.0.113.28"), answer("myip", "203.0.113.28"), silent("ifconfig")),
            timeZone: utc
        )
        XCTAssertEqual(one[1], StatusLine(key: "Адрес", value: "geojs, myip; ifconfig не ответил"))

        let two = StatusPresentation.lines(
            for: .protected(reading), report: fullReport,
            addressCheck: check(
                answer("geojs", "203.0.113.28"), answer("myip", "203.0.113.28"), silent("ifconfig"), silent("whoami")
            ),
            timeZone: utc
        )
        XCTAssertEqual(two[1], StatusLine(key: "Адрес", value: "geojs, myip; ifconfig, whoami не ответили"))
    }

    /// Полной пробы не было — страны берутся из запомненного чтения, а не из прочерков.
    func test_agreement_takes_countries_from_the_reading_when_there_is_no_report() {
        let lines = StatusPresentation.lines(
            for: .protected(reading), report: nil,
            addressCheck: check(answer("geojs", "203.0.113.28")),
            timeZone: utc
        )
        XCTAssertEqual(lines.map(\.key), ["IP", "Адрес", "ipinfo", "freeipapi", "Проверено"])
        XCTAssertEqual(lines.map(\.value), ["203.0.113.28", "geojs", "KZ", "KZ", "02:40:00"])
    }

    func test_disagreement_shows_a_line_per_address_with_blank_keys_after_the_first() {
        let lines = StatusPresentation.lines(
            for: .paused(since: t0, reason: .ipServicesDisagree([])), report: fullReport,
            addressCheck: check(
                answer("geojs", "203.0.113.28"), answer("myip", "203.0.113.28"), answer("ifconfig", "198.51.100.7")
            ),
            timeZone: utc
        )
        XCTAssertEqual(lines, [
            StatusLine(key: "IP", value: "203.0.113.28 — geojs, myip"),
            StatusLine(key: "", value: "198.51.100.7 — ifconfig"),
            StatusLine(key: "ipinfo", value: "KZ"),
            StatusLine(key: "Проверено", value: "02:40:00"),
        ])
        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count, "строки различимы для списка")
    }

    /// Сервисы согласились на A, а ipinfo назвал B: строка на адрес, ipinfo — отдельной группой;
    /// страна ipinfo про не тот адрес в строки не идёт.
    func test_an_ipinfo_address_that_differs_from_the_agreed_one_is_shown_as_a_disagreement() {
        let report = GeoProbeReport(
            ip: "198.51.100.99", ipinfo: .answered("KZ"), confirmation: .answered("KZ"),
            confirmSource: .freeipapi, hasNetworkPath: true, checkedAt: moment.addingTimeInterval(1)
        )
        let lines = StatusPresentation.lines(
            for: .paused(since: t0, reason: .ipServicesDisagree([])), report: report,
            addressCheck: check(answer("geojs", "203.0.113.28")),
            timeZone: utc
        )
        XCTAssertEqual(lines, [
            StatusLine(key: "IP", value: "203.0.113.28 — geojs"),
            StatusLine(key: "", value: "198.51.100.99 — ipinfo"),
            StatusLine(key: "Проверено", value: "02:40:00"),
        ])
    }

    /// Отчёт старше проверки адреса описывает прежний адрес, а не ответ ipinfo на эту проверку:
    /// пока идёт проба после смены адреса, расхождения он не показывает.
    func test_a_report_older_than_the_address_check_is_not_a_disagreement() {
        let lines = StatusPresentation.lines(
            for: .paused(since: t0, reason: .addressChanged(observed: "203.0.113.28")),
            report: GeoProbeReport(
                ip: "198.51.100.99", ipinfo: .answered("KZ"), confirmation: .answered("KZ"),
                confirmSource: .freeipapi, hasNetworkPath: true, checkedAt: moment.addingTimeInterval(-600)
            ),
            addressCheck: check(answer("geojs", "203.0.113.28")),
            timeZone: utc
        )
        XCTAssertEqual(lines.first, StatusLine(key: "IP", value: "203.0.113.28"))
        XCTAssertEqual(lines[1], StatusLine(key: "Адрес", value: "geojs"))
    }

    func test_insufficient_answers_with_ipinfo_name_ipinfo_as_the_source_of_the_address() {
        let lines = StatusPresentation.lines(
            for: .interference(reading, reason: .geoUnavailable("сервисы адреса не ответили")),
            report: fullReport,
            addressCheck: check(silent("geojs"), silent("myip")),
            timeZone: utc
        )
        XCTAssertEqual(lines, [
            StatusLine(key: "IP", value: "203.0.113.28 — ipinfo"),
            StatusLine(key: "Адрес", value: "geojs, myip не ответили"),
            StatusLine(key: "ipinfo", value: "KZ"),
            StatusLine(key: "freeipapi", value: "KZ"),
            StatusLine(key: "Проверено", value: "02:40:00"),
        ])
    }

    func test_without_an_address_check_the_old_lines_stay() {
        XCTAssertEqual(
            StatusPresentation.lines(for: .protected(reading), report: nil, addressCheck: nil, reading: reading),
            StatusPresentation.lines(for: .protected(reading), reading: reading)
        )
    }

    /// Помехи — это ответ ipinfo при молчании сервисов адреса, а не «ipinfo молчит».
    func test_interference_says_that_the_address_services_were_silent() {
        let e = StatusPresentation.explanation(
            for: .interference(reading, reason: .geoUnavailable("сервисы адреса не ответили"))
        )
        XCTAssertEqual(e.evidence, "Сервисы адреса не ответили, ipinfo назвал прежний адрес 203.0.113.28")
        XCTAssertEqual(e.next, "Адрес 203.0.113.28 доказанно тот же — жду ответа сервисов адреса")
    }

    func test_a_disagreement_pause_names_the_groups() {
        let reason = UnprovenReason.ipServicesDisagree([
            AddressGroup(address: "203.0.113.28", services: ["geojs", "myip"]),
            AddressGroup(address: "198.51.100.7", services: ["ifconfig"]),
        ])
        XCTAssertEqual(
            StatusPresentation.explanation(for: .paused(since: t0, reason: reason)).evidence,
            "Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ifconfig — 198.51.100.7"
        )
    }

    func test_detail_joins_lines_for_notifications() {
        XCTAssertEqual(
            StatusPresentation.detail(for: .protected(reading), reading: reading),
            "IP: 203.0.113.28 · ipinfo: KZ · freeipapi: KZ"
        )
    }

    func test_detail_is_nil_when_nothing_is_known() {
        XCTAssertNil(StatusPresentation.detail(for: .danger(.vpnAppNotRunning), reading: nil))
    }

    /// Упавший туннель — такая же локальная улика, как закрытый клиент: прежние
    /// адрес и страна про текущий выход не говорят ничего.
    func test_tunnel_evidence_hides_the_previous_exit_like_a_closed_app() {
        let reading = GeoReading(ip: "203.0.113.28", primaryCountry: "KZ", confirmedCountry: "KZ", confirmSource: .freeipapi)
        XCTAssertNil(StatusPresentation.detail(for: .danger(.vpnTunnelDown("wg0")), reading: reading))
        XCTAssertNil(StatusPresentation.detail(
            for: .danger(.trafficBypassesTunnel(tunnel: "wg0", via: "eth0")), reading: reading
        ))
        XCTAssertNotNil(StatusPresentation.detail(
            for: .danger(.blockedCountry(code: "RU", source: "ipinfo")), reading: reading
        ))
        XCTAssertEqual(
            StatusPresentation.explanation(for: .danger(.vpnTunnelDown("wg0"))).evidence,
            "VPN-туннель wg0 не поднят"
        )
    }
}

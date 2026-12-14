import Foundation
import WetoCore
import WetoDesign

public struct StatusLine: Equatable, Sendable, Identifiable {
    public let key: String
    public let value: String

    /// У строк расхождения ключ пустой, поэтому различает их ещё и значение.
    public var id: String { "\(key)|\(value)" }

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// Что написать, когда целей на машине не запущено. Совет про VPN — часть
/// смысла, а не оформления, поэтому решение живёт здесь и проверяется тестом.
public struct IdleTargetsNotice: Equatable, Sendable {
    public let text: String

    /// Появляется только тогда, когда это правда: после срабатывания охраны
    /// цели молчат не потому, что всё хорошо, а потому что VPN уже упал.
    public let hint: String?

    public init(text: String, hint: String?) {
        self.text = text
        self.hint = hint
    }
}

/// Три строки объяснения: что сделал weto, почему, что дальше. Заголовок — состояние, не причина.
public struct StatusExplanation: Equatable, Sendable {
    public let title: String
    public let action: String
    public let evidence: String
    public let next: String

    public init(title: String, action: String, evidence: String, next: String) {
        self.title = title
        self.action = action
        self.evidence = evidence
        self.next = next
    }
}

public enum StatusPresentation {

    /// Объяснение состояния тремя строками: что сделано с целями, почему —
    /// улика фазы, и что дальше. Отсчёта паузы здесь нет: он стоит на пилюле каждой
    /// стоящей цели, и второй такой же над ними только повторял их.
    public static func explanation(for phase: GuardPhase) -> StatusExplanation {
        switch phase {
        case .disabled:
            return StatusExplanation(
                title: phase.title, action: "Цели работают",
                evidence: "Цели не выбраны — охрана ничего не завершает",
                next: "Добавьте приложение или команду в настройках"
            )
        case .verifying(let cause):
            // Проба в полёте, вердикта про текущий путь ещё нет — и цели работают:
            // пауза начинается с плохого результата, а не с его ожидания. Ни «на паузе»,
            // ни отсчёта здесь быть не может — считать нечего, пока ответа нет.
            return StatusExplanation(
                title: phase.title, action: "Цели работают",
                evidence: "Прежний вердикт не годится: \(cause.displayText)",
                next: "Жду ответа сервисов о безопасности выхода"
            )
        case .protected(let reading):
            return StatusExplanation(
                title: phase.title, action: "Цели работают",
                evidence: exitDescription(reading),
                next: "Дальше ничего делать не нужно"
            )
        case .interference(let reading, _):
            // Это ответ, а не тишина: ipinfo назвал прежний адрес, пока сервисы адреса молчали.
            // Считать тут нечего — отсчёта неудачных проб у охраны больше нет.
            return StatusExplanation(
                title: phase.title, action: "Цели работают",
                evidence: "Сервисы адреса не ответили, ipinfo назвал прежний адрес \(reading.ip)",
                next: "Адрес \(reading.ip) доказанно тот же — жду ответа сервисов адреса"
            )
        case .paused(_, let reason):
            return StatusExplanation(
                title: phase.title, action: "Цели остановлены", evidence: reason.displayText,
                next: "Ждём ответа сервисов; возобновятся при подтверждении безопасного выхода, без него завершатся по истечении отсчёта"
            )
        case .danger(let evidence):
            return StatusExplanation(
                title: phase.title, action: "Цели завершены", evidence: evidence.displayText,
                next: "Запуск запрещён до подтверждения безопасного выхода"
            )
        }
    }

    /// Стоит ли показывать объяснение в попапе. `explanation` остаётся тотальной — отвечает
    /// на каждую фазу три непустые строки, — а это отдельное решение о том, что видит
    /// пользователь: там, где охрана ничего не сделала с целями (`.disabled` — целей нет,
    /// `.protected` — работают штатно, объяснять нечего), попап выглядит так же, как до
    /// появления паузы — заголовок, гео-показания, футер целей, без строк объяснения.
    public static func shouldExplain(_ phase: GuardPhase) -> Bool {
        switch phase {
        case .disabled, .protected: return false
        case .verifying, .interference, .paused, .danger: return true
        }
    }

    private static func exitDescription(_ reading: GeoReading) -> String {
        guard let confirmed = reading.confirmedCountry, let source = reading.confirmSource else {
            return "Выход \(reading.ip), страна \(reading.primaryCountry) по данным ipinfo"
        }
        return "Выход \(reading.ip), страна \(confirmed) подтверждена \(source.rawValue)"
    }

    /// Совет «VPN можно выключать» правдив ровно в одном состоянии: свежий safe.
    /// Под паузой и после доказательства цели молчат не потому, что всё хорошо.
    public static func idleTargets(for phase: GuardPhase) -> IdleTargetsNotice {
        if case .protected = phase {
            return IdleTargetsNotice(text: "Цели не запущены", hint: "— VPN можно выключать")
        }
        return IdleTargetsNotice(text: "Цели не запущены", hint: nil)
    }

    public static let unknownIP = "неизвестен"
    public static let missingValue = "—"
    public static let confirmationLabel = "подтверждение"

    public static func lines(for phase: GuardPhase, reading: GeoReading?) -> [StatusLine] {
        let known = knownReading(for: phase, reading: reading)

        // Подпись строки — имя сервиса, который реально ответил: подтверждающих
        // два, и показывать чужое имя было бы ложью.
        return [
            StatusLine(key: "IP", value: known?.ip ?? unknownIP),
            StatusLine(key: "ipinfo", value: known?.primaryCountry ?? missingValue),
            StatusLine(
                key: known?.confirmSource?.rawValue ?? confirmationLabel,
                value: known?.confirmedCountry ?? missingValue
            ),
        ]
    }

    /// Строки по отчёту последней пробы: показываем, кто именно ответил, кто молчит
    /// и была ли вообще сеть. Без этого отказ ipinfo выглядел на экране как пустые прочерки.
    public static func lines(
        for phase: GuardPhase,
        report: GeoProbeReport,
        timeZone: TimeZone = .current
    ) -> [StatusLine] {
        var lines: [StatusLine] = []

        // Адрес есть только когда ipinfo ответил: показывать «неизвестен» рядом
        // с текстом отказа значило бы повторять одно и то же дважды.
        if let ip = report.ip {
            lines.append(StatusLine(key: "IP", value: ip))
        }

        lines.append(StatusLine(key: "ipinfo", value: text(for: report.ipinfo)))
        lines.append(StatusLine(
            key: report.confirmSource?.rawValue ?? confirmationLabel,
            value: text(for: report.confirmation)
        ))

        // Про сеть спрашиваем системный монитор, и строка нужна лишь тогда,
        // когда что-то не сложилось: это ответ на «мой VPN виноват или сервис?».
        if !report.isFullyAnswered {
            lines.append(StatusLine(key: "сеть", value: report.hasNetworkPath ? "есть" : "нет"))
        }

        lines.append(StatusLine(key: "Проверено", value: time(report.checkedAt, in: timeZone)))
        return lines
    }

    /// Строки с учётом проверки адреса: она идёт каждый такт, а полная проба — только
    /// когда адрес новый, поэтому отчёт пробы может быть старше и описывать тот же адрес.
    /// Без проверки адреса — прежние строки.
    public static func lines(
        for phase: GuardPhase,
        report: GeoProbeReport?,
        addressCheck: AddressCheckReport?,
        reading: GeoReading? = nil,
        timeZone: TimeZone = .current
    ) -> [StatusLine] {
        guard let addressCheck else {
            if let report { return lines(for: phase, report: report, timeZone: timeZone) }
            return lines(for: phase, reading: reading)
        }
        let known = knownReading(for: phase, reading: reading)
        let checked = StatusLine(key: "Проверено", value: time(addressCheck.checkedAt, in: timeZone))
        var lines: [StatusLine] = []

        // Сервисы согласились на один адрес, а ipinfo назвал другой: расхождение, и ipinfo
        // в нём — отдельная группа. Страна ipinfo про не тот адрес молчит. Отчёт старше
        // проверки адреса — про прежний адрес, а не ответ на эту проверку: пока идёт проба
        // после смены адреса, расхождением он не считается.
        var ipinfoAddress: String?
        if let report, case .answered = report.ipinfo, report.checkedAt >= addressCheck.checkedAt {
            ipinfoAddress = report.ip
        }
        if let groups = addressCheck.ipinfoDisagreement(ipinfoAddress: ipinfoAddress) {
            lines += groupLines(groups)
            lines.append(checked)
            return lines
        }

        switch addressCheck.agreement {
        case .agreed(let address):
            lines.append(StatusLine(key: "IP", value: address))
            var names = addressCheck.names(answering: address).joined(separator: ", ")
            if !addressCheck.silentNames.isEmpty {
                names += "; " + AddressCheck.silentText(addressCheck.silentNames)
            }
            lines.append(StatusLine(key: "Адрес", value: names))
            lines += countryLines(for: address, report: report, known: known)
        case .disagreed(let groups):
            lines += groupLines(groups)
            lines.append(ipinfoLine(report: report, known: known))
        case .insufficient:
            if let ip = report?.ip {
                lines.append(StatusLine(key: "IP", value: "\(ip) — ipinfo"))
            }
            lines.append(StatusLine(key: "Адрес", value: AddressCheck.silentText(addressCheck.silentNames)))
            lines += countryLines(for: report?.ip, report: report, known: known)
        }
        lines.append(checked)
        return lines
    }

    /// Строка на адрес: первая с ключом `IP`, следующие с пустым — рендер без ключа.
    private static func groupLines(_ groups: [AddressGroup]) -> [StatusLine] {
        groups.enumerated().map { index, group in
            StatusLine(key: index == 0 ? "IP" : "", value: "\(group.address) — \(group.services.joined(separator: ", "))")
        }
    }

    /// Страны — из отчёта пробы, если он про этот адрес, иначе из запомненного чтения.
    private static func countryLines(for address: String?, report: GeoProbeReport?, known: GeoReading?) -> [StatusLine] {
        if let report, report.ip != nil, report.ip == address {
            return [
                StatusLine(key: "ipinfo", value: text(for: report.ipinfo)),
                StatusLine(key: report.confirmSource?.rawValue ?? confirmationLabel, value: text(for: report.confirmation)),
            ]
        }
        if let known, known.ip == address {
            return [
                StatusLine(key: "ipinfo", value: known.primaryCountry),
                StatusLine(key: known.confirmSource?.rawValue ?? confirmationLabel, value: known.confirmedCountry ?? missingValue),
            ]
        }
        return [
            StatusLine(key: "ipinfo", value: missingValue),
            StatusLine(key: confirmationLabel, value: missingValue),
        ]
    }

    private static func ipinfoLine(report: GeoProbeReport?, known: GeoReading?) -> StatusLine {
        if let report { return StatusLine(key: "ipinfo", value: text(for: report.ipinfo)) }
        return StatusLine(key: "ipinfo", value: known?.primaryCountry ?? missingValue)
    }

    private static func text(for outcome: GeoProbeReport.SourceOutcome) -> String {
        switch outcome {
        case .answered(let value): return value
        case .failed(let failure): return failure.displayText
        case .notRequested: return "не запрашивалось"
        }
    }

    private static func time(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// Что мы имеем право показывать как известное про выход.
    ///
    /// «Проверка» не знает ничего: вердикта про текущий путь нет, и прошлые адрес
    /// со страной читались бы как «я всё ещё под VPN». Локальная улика (закрытый
    /// клиент, упавший туннель) — то же самое.
    public static func knownReading(for phase: GuardPhase, reading: GeoReading?) -> GeoReading? {
        switch phase {
        case .verifying: return nil
        case .protected(let current), .interference(let current, _): return current
        case .danger(let evidence) where evidence.isLocal: return nil
        default: return reading
        }
    }

    public static func detail(for phase: GuardPhase, reading: GeoReading?) -> String? {
        guard knownReading(for: phase, reading: reading) != nil else { return nil }
        return lines(for: phase, reading: reading)
            .map { "\($0.key): \($0.value)" }
            .joined(separator: " · ")
    }
}

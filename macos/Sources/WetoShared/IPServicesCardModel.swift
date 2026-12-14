import Foundation
import Observation
import WetoCore
import WetoSystem
import WetoDesign

/// Строка списка сервисов адреса, какой её видит пользователь.
public struct IPServiceRow: Equatable, Identifiable, Sendable {

    /// Последний ответ сервиса в строке справа.
    public enum Last: Equatable, Sendable {
        case address(String, milliseconds: Int?)
        case silent
    }

    public let id: String
    public let name: String
    public let caption: String
    public let last: Last?
    public let isEnabled: Bool
    /// Единственный активный: выключить нельзя.
    public let isLocked: Bool
    /// У встроенного корзины нет.
    public let isRemovable: Bool
}

/// Тексты карточки: дословно те же, что в `linux/crates/weto-core/src/ip_service.rs`
/// (Linux и Windows берут их оттуда).
public enum IPServicesCardText {
    public static let consentHint =
        "Сколько сервисов адреса должны назвать один и тот же адрес. "
        + "Если хотя бы один назвал другой адрес — цели встают на паузу до совпадения."
    public static let urlHint =
        "Адрес сервиса, который отвечает внешним IPv4. "
        + "Ключ доступа кладите в секретный заголовок, а не в URL: URL пишется в журнал целиком."
    public static let jsonFieldHint =
        "Путь к полю с адресом через точку, например data.ip. Пусто — весь ответ и есть адрес."
    public static let secretLockHint =
        "Секретное значение: хранится в защищённом хранилище, в выгрузке скрыто"
    public static let lastActive = IPServiceListError.lastActive.displayText
}

/// Чистая часть карточки: подписи, строки, цвет вывода, название по умолчанию.
public enum IPServicesPresentation {

    /// `JSON, поле ip: <url>` или `текст: <url>`, плюс число заголовков.
    public static func caption(for service: IPService) -> String {
        var text = service.field.map { "JSON, поле \($0): \(service.url)" } ?? "текст: \(service.url)"
        if !service.headers.isEmpty { text += " · заголовков: \(service.headers.count)" }
        return text
    }

    /// Последний ответ берётся из последней проверки адреса охраны по идентификатору
    /// сервиса. Сервиса там не было (выключен, добавлен позже) — сказать нечего.
    public static func rows(services: [IPService], check: AddressCheckReport?) -> [IPServiceRow] {
        let activeCount = services.filter(\.enabled).count
        return services.map { service in
            IPServiceRow(
                id: service.id,
                name: service.name,
                caption: caption(for: service),
                last: check?.readings.first { $0.id == service.id }.map { reading in
                    switch reading.answer {
                    case .address(let address):
                        return .address(address, milliseconds: reading.trace?.durationMilliseconds)
                    case .failure:
                        return .silent
                    }
                },
                isEnabled: service.enabled,
                isLocked: service.enabled && activeCount == 1,
                isRemovable: !service.builtin
            )
        }
    }

    public static func consentText(activeCount: Int) -> String {
        AddressCheck.consensusText(activeCount: activeCount)
    }

    /// Название по умолчанию из адреса: второй справа слог хоста
    /// (`api.myip.example` → `myip`). Адрес по IP называется собой.
    public static func defaultName(forURL text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let rest = trimmed.range(of: "://").map { String(trimmed[$0.upperBound...]) } ?? trimmed
        let authority = rest.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? ""
        let hostPort = authority.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let host = hostPort.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let labels = host.split(separator: ".").map(String.init)
        guard !labels.isEmpty else { return "" }
        if labels.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) { return host }
        return labels.count == 1 ? labels[0] : labels[labels.count - 2]
    }

    /// Цвет вывода: зелёный — адрес сошёлся с выходом; янтарный — адрес годный, но сравнить
    /// не с чем, и IPv6 (повод поискать адрес IPv4); красный — всё остальное.
    public static func tone(for verdict: IPServiceVerdict) -> StatusTone {
        switch verdict {
        case .matchesExit: return .ok
        case .noReference, .ipv6: return .degraded
        default: return .blocked
        }
    }

    /// `200 · 184 мс`, а когда ответа нет — `нет ответа · 5000 мс`.
    public static func replyMeta(_ trace: GeoServiceTrace?) -> String {
        let head = trace?.httpStatus.map(String.init) ?? "нет ответа"
        guard let milliseconds = trace?.durationMilliseconds else { return head }
        return "\(head) · \(milliseconds) мс"
    }

    /// Опорный адрес проверки — адрес текущего проверенного чтения охраны.
    /// Чтения нет — сравнивать не с чем.
    public static func referenceAddress(for phase: GuardPhase) -> String? {
        phase.reading?.ip
    }
}

/// Проверенное: ровно то, что будет сохранено, и то, что показано.
public struct IPServiceTestResult: Equatable, Sendable {
    public let service: IPService
    /// Значения секретных заголовков по имени. В настройки не попадают никогда.
    public let secrets: [String: String]
    public let verdict: IPServiceVerdict
    /// `200 · 184 мс`.
    public let meta: String
    /// Сырое тело ответа; `nil` — тела нет.
    public let body: String?
    /// Найденный адрес, выделяемый в теле.
    public let highlight: String?

    public var text: String { verdict.text }
    public var tone: StatusTone { IPServicesPresentation.tone(for: verdict) }
    public var isAcceptable: Bool { verdict.isAcceptable }
}

/// Карточка «Сервисы адреса»: список, правка списка и форма добавления
/// «проверить → показать → сохранить». Инварианты списка живут в `SettingsStore`
/// и здесь только вызываются; отказ выводится одной строкой ошибки внизу карточки.
@Observable
@MainActor
public final class IPServicesCardModel {

    /// Заголовок в форме. Секретное значение хранится в черновике, пока форма открыта,
    /// и уходит только в защищённое хранилище.
    public struct HeaderDraft: Identifiable, Equatable {
        public let id = UUID()
        public var name = ""
        public var value = ""
        public var secret = false
    }

    // Любая правка проверяемого сбрасывает результат: сохраняться должно ровно то, что проверено.
    public var url = "" { didSet { if url != oldValue { invalidate() } } }
    public var field = "" { didSet { if field != oldValue { invalidate() } } }
    public var headers: [HeaderDraft] = [] { didSet { if headers != oldValue { invalidate() } } }
    /// Название к проверке не относится: правка его результат не трогает.
    public var name = ""

    public private(set) var result: IPServiceTestResult?
    public private(set) var isChecking = false
    public private(set) var error: String?

    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let checker: IPChecking
    @ObservationIgnored private let reference: @MainActor () -> String?
    @ObservationIgnored private let lastCheck: @MainActor () -> AddressCheckReport?
    /// Растёт с каждой правкой формы: ответ на прежнюю правку не показывается.
    @ObservationIgnored private var generation = 0

    public init(
        settings: SettingsStore,
        checker: IPChecking,
        reference: @escaping @MainActor () -> String?,
        lastCheck: @escaping @MainActor () -> AddressCheckReport?
    ) {
        self.settings = settings
        self.checker = checker
        self.reference = reference
        self.lastCheck = lastCheck
    }

    // MARK: - Список

    public var rows: [IPServiceRow] {
        IPServicesPresentation.rows(services: settings.ipServices, check: lastCheck())
    }

    public var consentText: String {
        IPServicesPresentation.consentText(activeCount: settings.activeIPServices.count)
    }

    public func setEnabled(_ enabled: Bool, id: String) {
        show(settings.setIPServiceEnabled(id, enabled))
    }

    public func remove(id: String) {
        show(settings.removeIPService(id))
    }

    private func show(_ outcome: Result<Void, IPServiceListError>) {
        switch outcome {
        case .success: error = nil
        case .failure(let failure): error = failure.displayText
        }
    }

    // MARK: - Форма

    /// Форма раскрывается, как только в поле адреса есть текст.
    public var isFormVisible: Bool { !trimmedURL.isEmpty }
    public var canCheck: Bool { isFormVisible && !isChecking }
    public var canSave: Bool { result?.isAcceptable == true }

    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    public func addHeader() {
        headers.append(HeaderDraft())
    }

    public func removeHeader(id: UUID) {
        headers.removeAll { $0.id == id }
    }

    private func invalidate() {
        generation += 1
        result = nil
        error = nil
        isChecking = false
    }

    /// Сервис и секреты из формы. Имя — из поля, а пока его нет — из адреса:
    /// проверке имя не нужно, а сохранению пригодится.
    private func candidate() -> (service: IPService, secrets: [String: String], requestHeaders: [String: String]) {
        var list: [IPServiceHeader] = []
        var secrets: [String: String] = [:]
        var requestHeaders: [String: String] = [:]
        for draft in headers {
            let headerName = draft.name.trimmingCharacters(in: .whitespaces)
            guard !headerName.isEmpty else { continue }
            if draft.secret {
                if !draft.value.isEmpty {
                    secrets[headerName] = draft.value
                    requestHeaders[headerName] = draft.value
                }
                list.append(IPServiceHeader(name: headerName, value: nil, secret: true))
            } else {
                requestHeaders[headerName] = draft.value
                list.append(IPServiceHeader(name: headerName, value: draft.value, secret: false))
            }
        }
        let typed = name.trimmingCharacters(in: .whitespaces)
        let service = IPService.custom(
            name: typed.isEmpty ? IPServicesPresentation.defaultName(forURL: trimmedURL) : typed,
            url: trimmedURL, jsonField: field, headers: list
        )
        return (service, secrets, requestHeaders)
    }

    /// Спрашивает один сервис, ipinfo не трогая, и показывает сырой ответ и вывод.
    public func check() async {
        guard canCheck else { return }
        let (service, secrets, requestHeaders) = candidate()

        // Адрес без схемы — отказ до запроса: сеть ради заведомого отказа не нужна.
        guard IPService.isValidURL(service.url) else {
            error = IPServiceListError.invalidURL.displayText
            return
        }

        error = nil
        result = nil
        isChecking = true
        let mine = generation
        let reference = reference()

        let readings = await checker.check([IPServiceRequest(service: service, headers: requestHeaders)])
        guard mine == generation else { return }
        isChecking = false

        guard let reading = readings.first else {
            error = "Проверка прервалась"
            return
        }
        let trace = reading.trace
        let body = trace?.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        result = IPServiceTestResult(
            service: service,
            secrets: secrets,
            verdict: AddressCheck.verdict(of: reading.answer, reference: reference),
            meta: IPServicesPresentation.replyMeta(trace),
            body: (body?.isEmpty ?? true) ? nil : body,
            highlight: reading.answer.address
        )
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            name = IPServicesPresentation.defaultName(forURL: service.url)
        }
    }

    /// Сохраняет только годную проверку; значения секретов уходят в защищённое хранилище.
    public func save() {
        guard let result, result.isAcceptable else { return }
        var service = result.service
        service.name = name.trimmingCharacters(in: .whitespaces)
        switch settings.addIPService(service, secretValues: result.secrets) {
        case .success: cancel()
        case .failure(let failure): error = failure.displayText
        }
    }

    /// «Отменить» и успешное сохранение: форма как новая.
    public func cancel() {
        url = ""
        field = ""
        headers = []
        name = ""
        invalidate()
    }
}

import Foundation

/// Адрес и сервисы, которые его назвали.
public struct AddressGroup: Equatable, Sendable {
    public let address: String
    /// Имена сервисов в порядке списка настроек.
    public let services: [String]

    /// Имя ipinfo среди групп расхождения: он не сервис адреса, но называет адрес так же.
    public static let ipinfoName = "ipinfo"

    public init(address: String, services: [String]) {
        self.address = address
        self.services = services
    }
}

/// Отчего сервис адреса не дал адреса.
public enum IPServiceFailure: Error, Equatable, Sendable {
    case http(Int)
    /// Сеть, таймаут, TLS — текст отказа как в журнале (`GeoFailure.displayText`).
    case transport(String)
    /// В ответе нет поля, заданного путём `jsonField`.
    case missingField(String)
    case notAnAddress
    /// Охрана сравнивает адреса IPv4: у IPv6 выход — другой.
    case ipv6

    /// Один текст и для журнала проверок, и для проверки при добавлении сервиса.
    public var displayText: String {
        switch self {
        case .http(let code): return "Сервис отказал: \(code)"
        case .transport(let text): return "Сервис не ответил: \(text)"
        case .missingField(let path): return "В ответе нет поля \(path)"
        case .notAnAddress: return "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        case .ipv6:
            return "Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4. "
                + "У большинства сервисов есть отдельный адрес для IPv4 — обычно поддомен v4 или ipv4, или параметр в URL"
        }
    }
}

public enum IPServiceAnswer: Equatable, Sendable {
    case address(String)
    case failure(IPServiceFailure)

    public var address: String? {
        if case .address(let value) = self { return value }
        return nil
    }
}

/// Ответ одного сервиса: разобранный и сырой (трасса — код, время, тело).
public struct IPServiceReading: Equatable, Sendable {
    public let id: String
    public let name: String
    public let answer: IPServiceAnswer
    public let trace: GeoServiceTrace?

    public init(id: String, name: String, answer: IPServiceAnswer, trace: GeoServiceTrace? = nil) {
        self.id = id
        self.name = name
        self.answer = answer
        self.trace = trace
    }
}

/// Согласие сервисов адреса — чистая функция от их ответов.
public enum AddressAgreement: Equatable, Sendable {
    case agreed(String)
    /// Ответившие назвали разные адреса. Группы упорядочены по числу сервисов по убыванию,
    /// при равенстве — по первому появлению в списке настроек.
    case disagreed([AddressGroup])
    /// Ответов мало, чтобы назвать адрес: молчание — не расхождение.
    case insufficient
}

/// Итог одной проверки адреса: ответы сервисов и что из них вышло.
public struct AddressCheckReport: Equatable, Sendable {
    public let readings: [IPServiceReading]
    public let agreement: AddressAgreement
    public let checkedAt: Date
    public let durationMilliseconds: Int?

    public init(readings: [IPServiceReading], checkedAt: Date, durationMilliseconds: Int? = nil) {
        self.readings = readings
        self.agreement = AddressCheck.agreement(of: readings)
        self.checkedAt = checkedAt
        self.durationMilliseconds = durationMilliseconds
    }

    public var traces: [GeoServiceTrace] { readings.compactMap(\.trace) }

    public var agreedAddress: String? {
        if case .agreed(let address) = agreement { return address }
        return nil
    }

    /// Сервисы согласились на A, а полная проба — ipinfo — назвала B ≠ A: какой адрес наш,
    /// неизвестно. Группы расхождения — сервисы с A, затем `ipinfo` с B. `nil` — расхождения
    /// нет: адреса совпали, ipinfo не назвал адрес или расходятся сами сервисы
    /// (тогда расходятся они, а не ipinfo).
    public func ipinfoDisagreement(ipinfoAddress: String?) -> [AddressGroup]? {
        guard case .agreed(let agreed) = agreement, let ipinfoAddress, ipinfoAddress != agreed else { return nil }
        return [
            AddressGroup(address: agreed, services: names(answering: agreed)),
            AddressGroup(address: ipinfoAddress, services: [AddressGroup.ipinfoName]),
        ]
    }

    /// Имена сервисов, назвавших адрес, и промолчавших — в порядке списка.
    public func names(answering address: String) -> [String] {
        readings.filter { $0.answer.address == address }.map(\.name)
    }

    public var silentNames: [String] {
        readings.filter { $0.answer.address == nil }.map(\.name)
    }

    /// Почему проверка неудачна — для журнала проверок. `nil` у согласия.
    public var failureDetail: String? {
        switch agreement {
        case .agreed: return nil
        case .disagreed(let groups):
            return UnprovenReason.ipServicesDisagree(groups).displayText
        case .insufficient:
            let reasons = readings.compactMap { reading -> String? in
                guard case .failure(let failure) = reading.answer else { return nil }
                return "\(reading.name) — \(failure.displayText)"
            }
            return reasons.isEmpty ? "сервисы адреса не дали согласия" : reasons.joined(separator: "; ")
        }
    }
}

/// Результат проверки нового сервиса при добавлении — сохранить можно только «годно».
public enum IPServiceVerdict: Equatable, Sendable {
    case matchesExit(String)
    case noReference(String)
    case differs(address: String, reference: String)
    case ipv6
    case missingField(String)
    case notAnAddress
    case http(Int)
    case unreachable(String)

    public var isAcceptable: Bool {
        switch self {
        case .matchesExit, .noReference: return true
        default: return false
        }
    }

    public var text: String {
        switch self {
        case .matchesExit(let address):
            return "Адрес \(address) совпадает с текущим адресом выхода"
        case .noReference(let address):
            return "Адрес \(address). Сравнить не с чем — адрес выхода ещё не проверен"
        case .differs(let address, let reference):
            return "Сервис назвал \(address), текущий адрес выхода — \(reference). "
                + "Провайдер выпускает этот сервис другим выходом: с ним цели вставали бы на паузу при исправном VPN"
        case .ipv6:
            return "Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4. "
                + "У большинства сервисов есть отдельный адрес для IPv4 — обычно поддомен v4 или ipv4, или параметр в URL"
        case .missingField(let path):
            return "В ответе нет поля \(path)"
        case .notAnAddress:
            return "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        case .http(let code):
            return "Сервис отказал: \(code)"
        case .unreachable(let text):
            return "Сервис не ответил: \(text)"
        }
    }
}

public enum AddressCheck {

    /// Адрес из тела ответа: по пути к полю или, если пути нет, из всего тела.
    /// Результат — канонический IPv4; всё остальное — отказ с причиной.
    public static func extractAddress(from body: Data, field: String?) -> Result<String, IPServiceFailure> {
        let path = field?.trimmingCharacters(in: .whitespaces) ?? ""
        let candidate: String
        if path.isEmpty {
            candidate = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            guard let root = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]),
                  let leaf = value(at: path, in: root)
            else { return .failure(.missingField(path)) }
            guard let text = leaf as? String else { return .failure(.notAnAddress) }
            candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return classify(candidate)
    }

    private static func classify(_ text: String) -> Result<String, IPServiceFailure> {
        guard let parsed = IPAddress.parse(text) else { return .failure(.notAnAddress) }
        guard !parsed.isIPv6 else { return .failure(.ipv6) }
        return .success(parsed.bytes.map(String.init).joined(separator: "."))
    }

    private static func value(at path: String, in root: Any) -> Any? {
        var current: Any = root
        for segment in path.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            if let object = current as? [String: Any], let next = object[segment] {
                current = next
            } else if let array = current as? [Any], let index = Int(segment), array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return current is NSNull ? nil : current
    }

    /// Правило согласия. N — число активных сервисов, ответивших адресом — A:
    /// - N = 1: ответил — согласие;
    /// - N = 2: оба и равны — согласие, оба и разные — расхождение, иначе недостаточно;
    /// - N ≥ 3: среди ответивших есть разные — расхождение, иначе два одинаковых — согласие.
    public static func agreement(of readings: [IPServiceReading]) -> AddressAgreement {
        let answered = readings.compactMap { reading in
            reading.answer.address.map { (name: reading.name, address: $0) }
        }
        let distinct = Set(answered.map(\.address))

        switch readings.count {
        case 0:
            return .insufficient
        case 1:
            return answered.first.map { .agreed($0.address) } ?? .insufficient
        case 2:
            guard answered.count == 2 else { return .insufficient }
            return distinct.count == 1 ? .agreed(answered[0].address) : .disagreed(groups(of: answered))
        default:
            if distinct.count > 1 { return .disagreed(groups(of: answered)) }
            guard answered.count >= 2, let address = distinct.first else { return .insufficient }
            return .agreed(address)
        }
    }

    private static func groups(of answered: [(name: String, address: String)]) -> [AddressGroup] {
        var order: [String] = []
        var names: [String: [String]] = [:]
        for item in answered {
            if names[item.address] == nil { order.append(item.address) }
            names[item.address, default: []].append(item.name)
        }
        return order.enumerated()
            .sorted { lhs, rhs in
                let left = names[lhs.element]?.count ?? 0
                let right = names[rhs.element]?.count ?? 0
                return left != right ? left > right : lhs.offset < rhs.offset
            }
            .map { AddressGroup(address: $0.element, services: names[$0.element] ?? []) }
    }

    /// Строка «Согласие» карточки сервисов адреса.
    public static func consensusText(activeCount: Int) -> String {
        switch activeCount {
        case ...1: return "нужен ответ единственного сервиса"
        case 2: return "оба сервиса, один и тот же адрес"
        default: return "два одинаковых ответа из \(activeCount), без расхождений"
        }
    }

    /// Вердикт проверки нового сервиса. Опорный адрес — адрес выхода, если он известен.
    public static func verdict(of answer: IPServiceAnswer, reference: String?) -> IPServiceVerdict {
        switch answer {
        case .address(let address):
            guard let reference else { return .noReference(address) }
            return address == reference ? .matchesExit(address) : .differs(address: address, reference: reference)
        case .failure(let failure):
            switch failure {
            case .http(let code): return .http(code)
            case .transport(let text): return .unreachable(text)
            case .missingField(let path): return .missingField(path)
            case .notAnAddress: return .notAnAddress
            case .ipv6: return .ipv6
            }
        }
    }

    /// «geojs, myip» / «ifconfig не ответил» / «ifconfig, whoami не ответили».
    public static func silentText(_ names: [String]) -> String {
        names.joined(separator: ", ") + (names.count == 1 ? " не ответил" : " не ответили")
    }
}

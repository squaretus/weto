import Foundation

/// Заголовок запроса к сервису адреса.
public struct IPServiceHeader: Codable, Equatable, Sendable {
    public var name: String

    /// У секретного заголовка значения в настройках нет: оно лежит в защищённом
    /// хранилище (`IPServiceSecrets`), а настройки и выгрузка читаются любым процессом.
    public var value: String?
    public var secret: Bool

    public init(name: String, value: String? = nil, secret: Bool = false) {
        self.name = name
        self.value = secret ? nil : value
        self.secret = secret
    }
}

/// Сервис адреса: ему задаётся один вопрос — «какой у меня внешний IPv4».
///
/// Сервисов может быть несколько, они равноправны: охрана спрашивает их все
/// параллельно и сверяет ответы (`AddressCheck.agreement`).
public struct IPService: Codable, Equatable, Sendable, Identifiable {

    public static let builtinID = "geojs"

    /// `"geojs"` у встроенного, у добавленных — UUID в нижнем регистре.
    public var id: String
    /// Уникально без учёта регистра.
    public var name: String
    /// Полный адрес, параметры — его часть. В журнал он пишется целиком.
    public var url: String
    /// Путь к полю через точку (`data.ip`, сегмент-число — индекс массива).
    /// Нет или пусто — весь ответ и есть адрес.
    public var jsonField: String?
    public var headers: [IPServiceHeader]
    public var enabled: Bool
    public var builtin: Bool

    public init(
        id: String,
        name: String,
        url: String,
        jsonField: String? = nil,
        headers: [IPServiceHeader] = [],
        enabled: Bool = true,
        builtin: Bool = false
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.jsonField = jsonField
        self.headers = headers
        self.enabled = enabled
        self.builtin = builtin
    }

    /// Новый сервис пользователя: идентификатор — UUID в нижнем регистре.
    public static func custom(
        name: String, url: String, jsonField: String?, headers: [IPServiceHeader]
    ) -> IPService {
        IPService(
            id: UUID().uuidString.lowercased(), name: name, url: url,
            jsonField: jsonField?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
            headers: headers, enabled: true, builtin: false
        )
    }

    public static let geojs = IPService(
        id: builtinID, name: "geojs", url: Constants.geojsIPURL, jsonField: "ip",
        headers: [], enabled: true, builtin: true
    )

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(String.self, forKey: .url)
        jsonField = try container.decodeIfPresent(String.self, forKey: .jsonField)
        headers = try container.decodeIfPresent([IPServiceHeader].self, forKey: .headers) ?? []
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        builtin = try container.decodeIfPresent(Bool.self, forKey: .builtin) ?? false
    }

    /// Поле, по которому извлекается адрес; `nil` — весь ответ.
    public var field: String? {
        jsonField?.trimmingCharacters(in: .whitespaces).nilIfEmpty
    }

    /// Адрес годен для запроса: только https (секретные заголовки не должны идти
    /// открытым текстом) и хост.
    public static func isValidURL(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Значения секретных заголовков: одна запись на установку,
/// `{"<id сервиса>": {"<имя заголовка>": "<значение>"}}`.
public typealias IPServiceSecrets = [String: [String: String]]

public enum IPServiceListError: Error, Equatable, Sendable {
    case lastActive
    case builtinRemoval
    case duplicateName
    case emptyName
    case invalidURL
    case notFound
    /// Защищённое хранилище не приняло значения секретных заголовков.
    case secretsNotSaved(String)

    public var displayText: String {
        switch self {
        case .lastActive: return "Последний активный сервис выключить нельзя"
        case .builtinRemoval:
            return "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
        case .duplicateName: return "Сервис с таким именем уже есть"
        case .emptyName: return "Введите название сервиса"
        case .invalidURL: return "Адрес сервиса должен начинаться с https://"
        case .notFound: return "Такого сервиса нет"
        case .secretsNotSaved(let detail): return "Не удалось сохранить секретные заголовки: \(detail)"
        }
    }
}

/// Список сервисов адреса с инвариантами: хотя бы один активный, встроенный
/// не удаляется, а если после удаления активных не осталось — он включается.
/// Проверяются на входе, в хранилище настроек: внутри охраны список считается годным.
public struct IPServiceList: Equatable, Sendable {

    public private(set) var services: [IPService]

    /// Читаемый список приводится к инвариантам: ключа нет или он испорчен — один встроенный;
    /// встроенный пропал — возвращается; активных нет — включается встроенный.
    public init(stored: [IPService]?) {
        var list = (stored ?? []).filter { !$0.name.isEmpty }
        if let index = list.firstIndex(where: { $0.id == IPService.builtinID }) {
            list[index].builtin = true
        } else {
            list.insert(IPService.geojs, at: 0)
        }
        for index in list.indices where list[index].id != IPService.builtinID { list[index].builtin = false }
        if !list.contains(where: \.enabled), let index = list.firstIndex(where: \.builtin) {
            list[index].enabled = true
        }
        services = list
    }

    public var active: [IPService] { services.filter(\.enabled) }

    public func service(named name: String) -> IPService? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        return services.first { $0.name.lowercased() == wanted }
    }

    public mutating func add(_ service: IPService) -> Result<Void, IPServiceListError> {
        let name = service.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .failure(.emptyName) }
        guard IPService.isValidURL(service.url) else { return .failure(.invalidURL) }
        guard self.service(named: name) == nil else { return .failure(.duplicateName) }
        var added = service
        added.name = name
        added.builtin = false
        services.append(added)
        return .success(())
    }

    public mutating func setEnabled(_ enabled: Bool, id: String) -> Result<Void, IPServiceListError> {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return .failure(.notFound) }
        if !enabled, services[index].enabled, active.count == 1 { return .failure(.lastActive) }
        services[index].enabled = enabled
        return .success(())
    }

    public mutating func remove(id: String) -> Result<Void, IPServiceListError> {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return .failure(.notFound) }
        guard !services[index].builtin else { return .failure(.builtinRemoval) }
        services.remove(at: index)
        if active.isEmpty, let builtin = services.firstIndex(where: \.builtin) {
            services[builtin].enabled = true
        }
        return .success(())
    }
}

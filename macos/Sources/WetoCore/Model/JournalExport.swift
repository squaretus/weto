import Foundation

/// Журнал, выгруженный для разбора.
///
/// Не голый массив записей, а конверт: по одним событиям не понять, что было
/// настроено в тот момент, а именно этот вопрос и задают, разбирая «почему цели
/// завершились». Токен ipinfo сюда не попадает — ни в настройках, ни в трассах,
/// где он и не появляется, потому что уходит заголовком.
public struct JournalExport: Codable, Equatable, Sendable {

    /// Версия формата. Меняется, когда старый разбор перестаёт понимать новый файл.
    /// Версия 2: рядом с завершениями появились проверки.
    /// Версия 3: записи паузы, происхождение показаний, фазы запроса, matchedBy.
    /// Версия 4: matchBases пополнился shell — записи шелла в плане паузы.
    /// Версия 5: сервисы адреса — `settings.ipServices` и повод проверки `addressChanged`.
    public static let currentSchemaVersion = 5

    public let schemaVersion: Int
    public let exportedAt: Date
    public let app: App
    public let settings: Settings
    public let events: [KillEvent]

    /// Попытки проверки подключения — включая те, где запрос так и не ушёл.
    /// Журнал завершений про них молчит: проверка, не породившая завершения,
    /// следа не оставляет, а «нажал и ничего не произошло» разбирают именно тут.
    public let checks: [CheckEvent]

    public struct App: Codable, Equatable, Sendable {
        public let version: String
        public let platform: String
        public let osVersion: String

        public init(version: String, platform: String, osVersion: String) {
            self.version = version
            self.platform = platform
            self.osVersion = osVersion
        }
    }

    /// Снимок настроек без единого секрета.
    public struct Settings: Codable, Equatable, Sendable {
        public let isEnabled: Bool
        public let vpnAppRule: String?
        public let targets: [String]
        public let blockedCountries: [String]
        public let blockedIPRanges: [String]
        public let allowedCountries: [String]
        public let allowedIPRanges: [String]

        /// Токена нет и быть не может: он не поле настроек, а отдельное хранилище.
        /// Признак «задан ли» при этом полезен — без него отказ ipinfo не объяснить.
        public let hasIPInfoToken: Bool

        /// Сервисы адреса. Имя заголовка законно в выгрузке, значение секретного —
        /// нет: там всегда `IPServiceExport.Header.maskedValue`.
        public let ipServices: [IPServiceExport]

        public init(
            isEnabled: Bool,
            vpnAppRule: String?,
            targets: [String],
            blockedCountries: [String],
            blockedIPRanges: [String],
            allowedCountries: [String],
            allowedIPRanges: [String],
            hasIPInfoToken: Bool,
            ipServices: [IPServiceExport] = []
        ) {
            self.ipServices = ipServices
            self.isEnabled = isEnabled
            self.vpnAppRule = vpnAppRule
            self.targets = targets
            self.blockedCountries = blockedCountries.sorted()
            self.blockedIPRanges = blockedIPRanges
            self.allowedCountries = allowedCountries.sorted()
            self.allowedIPRanges = allowedIPRanges
            self.hasIPInfoToken = hasIPInfoToken
        }
    }

    public struct IPServiceExport: Codable, Equatable, Sendable {

        public struct Header: Codable, Equatable, Sendable {
            /// Вместо значения секретного заголовка.
            public static let maskedValue = "••••"

            public let name: String
            public let value: String
            public let secret: Bool

            public init(_ header: IPServiceHeader) {
                name = header.name
                secret = header.secret
                value = header.secret ? Self.maskedValue : (header.value ?? "")
            }
        }

        public let name: String
        public let url: String
        public let jsonField: String?
        public let enabled: Bool
        public let builtin: Bool
        public let headers: [Header]

        /// `jsonField` без значения — `null`, а не пропущенный ключ: так печатает serde,
        /// и набор ключей у платформ обязан совпадать (общая фикстура).
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(url, forKey: .url)
            try container.encode(jsonField, forKey: .jsonField)
            try container.encode(enabled, forKey: .enabled)
            try container.encode(builtin, forKey: .builtin)
            try container.encode(headers, forKey: .headers)
        }

        private enum CodingKeys: String, CodingKey {
            case name, url, jsonField, enabled, builtin, headers
        }

        public init(_ service: IPService) {
            name = service.name
            url = service.url
            jsonField = service.field
            enabled = service.enabled
            builtin = service.builtin
            headers = service.headers.map(Header.init)
        }
    }

    public init(
        exportedAt: Date,
        app: App,
        settings: Settings,
        events: [KillEvent],
        checks: [CheckEvent],
        schemaVersion: Int = JournalExport.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.app = app
        self.settings = settings
        self.events = events
        self.checks = checks
    }

    /// Файл читают и человек, и агент, поэтому он отсортирован по ключам,
    /// с отступами и датами по ISO 8601: разница двух выгрузок должна быть
    /// разницей событий, а не порядка ключей.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> JournalExport {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(JournalExport.self, from: data)
    }

    /// Имя файла по умолчанию: с точностью до минуты и без пробелов, чтобы его
    /// можно было приложить куда угодно, не переименовывая.
    public static func fileName(at moment: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "weto-journal-\(formatter.string(from: moment)).json"
    }
}

import Foundation

/// Имена служебных ассетов релиза: общие для всех платформ и проектов.
public enum ReleaseSignatureAssets {
    public static let checksums = "SHA256SUMS"
    public static let signature = "SHA256SUMS.sig"
}

/// Разбор `SHA256SUMS` в формате `sha256sum`: «сумма, пробел, пробел или `*`, имя».
///
/// Имя сверяется по точному равенству: `Sample-1.0.0.pkg.sig` и `./Sample-1.0.0.pkg`
/// не являются `Sample-1.0.0.pkg`. Звёздочка вместо второго пробела (двоичный режим) допустима;
/// строка с одним пробелом не принимается. Имя с двумя разными суммами — отсутствующее.
public struct ChecksumList: Equatable, Sendable {

    private let entries: [(sha256: String, name: String)]

    public init(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else {
            entries = []
            return
        }

        var parsed: [(sha256: String, name: String)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            // Ровно формат `sha256sum`: 64 hex, пробел, пробел или `*`, имя. Всё остальное
            // (один пробел, табуляция) строкой списка не является. Имя — остаток строки
            // как есть, с пробелами внутри.
            let characters = Array(line)
            guard characters.count > 66,
                  characters[64] == " ",
                  characters[65] == " " || characters[65] == "*"
            else { continue }
            let sum = String(characters[0..<64]).lowercased()
            let name = String(characters[66...])
            guard sum.allSatisfy(\.isHexDigit) else { continue }
            parsed.append((sum, name))
        }
        entries = parsed
    }

    /// Сумма ассета либо `nil`: имени нет в списке или под ним две разные суммы.
    public func sha256(forAsset name: String) -> String? {
        let sums = Set(entries.filter { $0.name == name }.map(\.sha256))
        return sums.count == 1 ? sums.first : nil
    }

    public static func == (lhs: ChecksumList, rhs: ChecksumList) -> Bool {
        lhs.entries.map { "\($0.sha256) \($0.name)" } == rhs.entries.map { "\($0.sha256) \($0.name)" }
    }
}

/// Почему обновление не поставлено. Тексты одинаковы на всех платформах.
public enum ReleaseVerificationFailure: LocalizedError, Equatable, Sendable {
    /// Нет `SHA256SUMS` или `SHA256SUMS.sig`.
    case notSigned
    case badSignature
    case assetNotListed(String)
    case checksumMismatch(String)

    public var reason: String {
        switch self {
        case .notSigned: return "релиз не подписан"
        case .badSignature: return "подпись не совпала"
        case .assetNotListed(let name): return "файла \(name) нет в списке контрольных сумм"
        case .checksumMismatch(let name): return "контрольная сумма \(name) не совпала"
        }
    }

    public var errorDescription: String? {
        "Обновление не прошло проверку подписи: \(reason)"
    }
}

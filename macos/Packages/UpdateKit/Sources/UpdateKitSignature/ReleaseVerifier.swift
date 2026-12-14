import CryptoKit
import Foundation
import UpdateKitCore

/// Проверка подписи релиза. Живёт отдельным таргетом: `UpdateKitCore` не знает
/// системных фреймворков, а Ed25519 — это `CryptoKit`.
///
/// Алгоритм общий для всех платформ: подпись Ed25519 поверх **точных байтов**
/// `SHA256SUMS` → строка, чьё имя точно равно имени ассета → сумма скачанного
/// файла. Любой провал — не ставить ничего. Имя ассета вызывающий строит из версии
/// тега (`UpdateFeedConfiguration.assetName(forVersion:)`), а не берёт из ответа.
public struct ReleaseVerifier: Sendable {

    /// Ключ, не читающийся как 32 байта Ed25519, не даёт ни одной проверке пройти.
    private let publicKey: Curve25519.Signing.PublicKey?

    /// `publicKeyBase64` — base64 сырых 32 байт ключа.
    public init(publicKeyBase64: String) {
        let trimmed = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        publicKey = Data(base64Encoded: trimmed)
            .flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
    }

    /// Ожидаемая сумма sha256 (строчный hex) для `asset`.
    ///
    /// `sums` и `signature` — содержимое `SHA256SUMS` и `SHA256SUMS.sig`; `nil` — такого
    /// ассета в релизе нет. Подпись — 64 сырых байта.
    public func expectedSHA256(
        forAsset asset: String,
        sums: Data?,
        signature: Data?
    ) -> Result<String, ReleaseVerificationFailure> {
        guard let sums, let signature else { return .failure(.notSigned) }

        guard let publicKey, publicKey.isValidSignature(signature, for: sums) else {
            return .failure(.badSignature)
        }

        guard let sum = ChecksumList(sums).sha256(forAsset: asset) else {
            return .failure(.assetNotListed(asset))
        }
        return .success(sum)
    }

    /// Сумма файла читается кусками: пакет весит десятки мегабайт, а держать
    /// его в памяти демону под root незачем.
    public static func sha256Hex(ofFileAt path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }

        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Бросает `ReleaseVerificationFailure.checksumMismatch`, если сумма файла
    /// не совпала с ожидаемой; ошибка чтения тоже бросается — молчаливого «прошло» нет.
    public static func verifyFile(
        atPath path: String,
        asset: String,
        expectedSHA256: String
    ) throws {
        let actual = try sha256Hex(ofFileAt: path)
        guard actual == expectedSHA256.lowercased() else {
            throw ReleaseVerificationFailure.checksumMismatch(asset)
        }
    }
}

import XCTest
import UpdateKitCore
@testable import UpdateKitSignature

/// Прогон голден-фикстуры `shared/fixtures/release-signature.json`.
///
/// Тот же файл читает раннер `weto-update` на Rust: подпись релиза проверяют все платформы,
/// и разъехаться в том, что считать подписанным, они не вправе.
final class ReleaseSignatureFixtureTests: XCTestCase {

    private struct Fixture: Decodable {
        let testPublicKey: String
        let otherPublicKey: String
        let sums: String
        let signature: String
        let cases: [Case]
    }

    private struct Case: Decodable {
        let name: String
        let key: String
        let tamper: String?
        let asset: String
        /// Свои `sums` и `signature` случая заменяют общие поля фикстуры.
        let sums: String?
        let signature: String?
        let expect: Expect

        struct Expect: Decodable {
            let kind: String
            let sha256: String?
        }
    }

    private func load() throws -> Fixture {
        // Путь берётся от исходника теста: фикстура лежит вне macos/,
        // и копировать её в ресурсы значило бы завести вторую копию контракта.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // UpdateKitSignatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // UpdateKit
            .deletingLastPathComponent()   // Packages
            .deletingLastPathComponent()   // macos
            .deletingLastPathComponent()   // корень репозитория
        let url = repoRoot.appendingPathComponent("shared/fixtures/release-signature.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func test_every_fixture_case_matches_the_verifier() throws {
        let fixture = try load()
        XCTAssertFalse(fixture.cases.isEmpty, "фикстура пуста — файл не найден или испорчен")

        for item in fixture.cases {
            var sums = try XCTUnwrap(Data(base64Encoded: item.sums ?? fixture.sums), "случай «\(item.name)»")
            var signature = try XCTUnwrap(
                Data(base64Encoded: item.signature ?? fixture.signature), "случай «\(item.name)»"
            )

            switch item.tamper {
            case nil: break
            case "flipFirstByteOfSums": sums[0] ^= 0xff
            case "flipFirstByteOfSignature": signature[0] ^= 0xff
            case "emptySignature": signature = Data()
            case let other?: return XCTFail("неизвестное искажение «\(other)» в случае «\(item.name)»")
            }

            let key = item.key == "test" ? fixture.testPublicKey : fixture.otherPublicKey
            let result = ReleaseVerifier(publicKeyBase64: key).expectedSHA256(
                forAsset: item.asset, sums: sums, signature: signature
            )

            switch item.expect.kind {
            case "ok":
                XCTAssertEqual(try? result.get(), item.expect.sha256, "случай «\(item.name)»")
            case "assetMissing":
                XCTAssertEqual(result, .failure(.assetNotListed(item.asset)), "случай «\(item.name)»")
            case "badSignature":
                XCTAssertEqual(result, .failure(.badSignature), "случай «\(item.name)»")
            default:
                XCTFail("неизвестный исход «\(item.expect.kind)» в случае «\(item.name)»")
            }
        }
    }
}

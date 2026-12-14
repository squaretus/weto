import XCTest
@testable import WetoCore

/// Конфигурация обновления сверяется с тем, что обязано совпадать у всех платформ
/// и у CI: ключ подписи релизов, имя ассета, пути закрепления и права.
final class WetoUpdateConfigurationTests: XCTestCase {

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // WetoCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // macos
            .deletingLastPathComponent()   // корень репозитория
    }

    /// Открытый ключ в коде — константа, и CI подписывает ровно под него: файл
    /// `shared/release/signing-public-key.txt` читают и CI, и остальные платформы.
    /// Разошлись — приложение отвергало бы каждый настоящий релиз (или, хуже, принимало бы
    /// чужой), и заметить это можно было бы только на живом обновлении.
    func test_signing_key_matches_the_shared_release_key() throws {
        let url = repositoryRoot().appendingPathComponent("shared/release/signing-public-key.txt")
        let shared = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertFalse(shared.isEmpty, "файл ключа пуст — путь изменился?")
        XCTAssertEqual(WetoUpdate.configuration.releaseSigningPublicKey, shared)
        XCTAssertEqual(Data(base64Encoded: shared)?.count, 32, "ключ Ed25519 — 32 сырых байта в base64")
    }

    func test_package_name_is_built_from_the_tag_version() {
        let expected = MacArchitecture.current == .arm64 ? "Weto-1.4.0.pkg" : "Weto-Intel-1.4.0.pkg"
        XCTAssertEqual(WetoUpdate.configuration.assetName(forVersion: "1.4.0"), expected)
    }

    /// Закрепление cdhash лежит там же, где и рабочий каталог демона: каталог под root
    /// 0700, который postinstall создаёт и закрывает.
    func test_pin_and_working_directory_share_the_private_directory() {
        let configuration = WetoUpdate.configuration

        XCTAssertEqual(configuration.clientPinPath, "/var/db/weto/client-cdhash")
        XCTAssertTrue(configuration.workingDirectory.hasPrefix("/var/db/weto/"))
    }

    func test_the_uninstall_right_and_the_helper_log_are_named() {
        let configuration = WetoUpdate.configuration

        XCTAssertEqual(configuration.uninstallRightName, "com.weto.helper.uninstall")
        XCTAssertEqual(configuration.logFilePath, "/Library/Logs/weto-helper.log")
    }

    /// Журнал демона и его прежний файл ротации лежат вне receipt пакета и снимаются
    /// при удалении явно: иначе остались бы под root.
    func test_the_uninstall_removes_the_helper_log_and_its_rotated_file() {
        let configuration = WetoUpdate.configuration

        let log = configuration.logFilePath ?? ""
        XCTAssertFalse(log.isEmpty)
        XCTAssertTrue(configuration.additionalUninstallPaths.contains(log))
        XCTAssertTrue(configuration.additionalUninstallPaths.contains(log + ".1"))
        XCTAssertTrue(configuration.additionalUninstallPaths.contains("/var/db/weto"))
    }
}

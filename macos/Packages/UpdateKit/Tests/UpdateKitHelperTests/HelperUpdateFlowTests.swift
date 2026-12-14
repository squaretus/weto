import CryptoKit
import XCTest
import UpdateKitCore
import UpdateKitSignature
@testable import UpdateKitHelper

/// Порядок действий демона с проверкой подписи релиза. Границы — сеть, скачивание
/// и установка — подменены; подпись, суммы и файлы настоящие.
final class HelperUpdateFlowTests: XCTestCase {

    private struct Boom: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    private let signer = Curve25519.Signing.PrivateKey()
    private let packageBytes = Data("содержимое пакета".utf8)
    private let sumsURL = "https://github.com/example/sample/releases/download/v0.4.2/SHA256SUMS"
    private let signatureURL = "https://github.com/example/sample/releases/download/v0.4.2/SHA256SUMS.sig"
    private let packageURL = "https://github.com/example/sample/releases/download/v0.4.2/Sample-0.4.2.pkg"

    private var configuration: UpdateFeedConfiguration {
        .testing(
            installedAppPath: "/Applications/Sample.app",
            workingDirectory: "/var/db/sample/updates",
            daemonPlistPath: "/x.plist",
            daemonBinaryPath: "/x",
            releaseSigningPublicKey: signer.publicKey.rawRepresentation.base64EncodedString()
        )
    }

    /// Что сделал демон, по порядку: так проверяется, что ответ клиенту уходит
    /// до скачивания, а установка — только после проверки.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var all: [String] { lock.lock(); defer { lock.unlock() }; return storage }
        func add(_ event: String) { lock.lock(); storage.append(event); lock.unlock() }
        func contains(_ prefix: String) -> Bool { all.contains { $0.hasPrefix(prefix) } }
    }

    private func info(
        latest: String = "0.4.2",
        isNewer: Bool = true,
        downloadURL: String? = nil,
        checksumsURL: String? = nil,
        signatureURL: String? = nil
    ) -> UpdateInfo {
        UpdateInfo(
            currentVersion: "0.4.0",
            latestVersion: latest,
            releaseURL: "https://github.com/example/sample/releases/tag/v\(latest)",
            downloadURL: downloadURL ?? packageURL,
            checksumsURL: checksumsURL ?? sumsURL,
            signatureURL: signatureURL ?? self.signatureURL,
            releaseNotes: nil,
            isNewer: isNewer
        )
    }

    private func sums(listing name: String, bytes: Data) -> Data {
        let sum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return Data("\(sum)  \(name)\n".utf8)
    }

    private struct Scenario {
        var release: Result<UpdateInfo, Error>
        var sums: Data?
        var signature: Data?
        var fetchError: Error?
        var downloaded: Data
        var downloadError: Error?
        var installError: Error?
        var pinError: Error?
    }

    private func scenario(_ release: Result<UpdateInfo, Error>? = nil) -> Scenario {
        let listed = sums(listing: "Sample-0.4.2.pkg", bytes: packageBytes)
        return Scenario(
            release: release ?? .success(info()),
            sums: listed,
            signature: try? signer.signature(for: listed),
            fetchError: nil,
            downloaded: packageBytes,
            downloadError: nil,
            installError: nil,
            pinError: nil
        )
    }

    private func makeFlow(
        _ scenario: Scenario,
        state: HelperInstallState,
        events: Events,
        packagePath: String
    ) -> HelperUpdateFlow {
        HelperUpdateFlow(
            configuration: configuration,
            state: state,
            checkRelease: { _, completion in completion(scenario.release) },
            fetch: { url, completion in
                events.add("fetch \((url as NSString).lastPathComponent)")
                if let error = scenario.fetchError { return completion(.failure(error)) }
                completion(.success(url.hasSuffix(".sig") ? scenario.signature ?? Data() : scenario.sums ?? Data()))
            },
            download: { _, onProgress, completion in
                events.add("download")
                onProgress(0.5)
                if let error = scenario.downloadError { return completion(.failure(error)) }
                try? scenario.downloaded.write(to: URL(fileURLWithPath: packagePath))
                completion(.success(packagePath))
            },
            install: { path in
                events.add("install \(path)")
                if let error = scenario.installError { throw error }
            },
            pinInstalledApp: {
                events.add("pin")
                if let error = scenario.pinError { throw error }
            },
            log: { events.add("log \($0)") }
        )
    }

    private var packagePath: String!

    override func setUp() {
        packagePath = NSTemporaryDirectory() + "flow-\(UUID().uuidString).pkg"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: packagePath)
    }

    private func run(
        _ scenario: Scenario,
        currentVersion: String? = "0.4.0"
    ) -> (reply: String?, replied: Bool, state: HelperInstallState, events: Events) {
        let state = HelperInstallState()
        let events = Events()
        let flow = makeFlow(scenario, state: state, events: events, packagePath: packagePath)

        let answer = Answer()
        flow.start(currentVersion: currentVersion) {
            events.add("reply")
            answer.set($0)
        }
        return (answer.text, answer.isSet, state, events)
    }

    /// Ответ клиенту; ставится из `@Sendable`-замыкания, поэтому под замком.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        private var given = false

        func set(_ text: String?) { lock.lock(); value = text; given = true; lock.unlock() }
        var text: String? { lock.lock(); defer { lock.unlock() }; return value }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return given }
    }

    // MARK: - Прежнее поведение

    func test_missing_installed_version_refuses_to_install() {
        let outcome = run(scenario(), currentVersion: nil)

        XCTAssertEqual(outcome.reply, "Не удалось прочитать версию установленного приложения")
        XCTAssertFalse(outcome.events.contains("install"), "подставлять 0.0.0 нельзя: любой релиз оказался бы новее")
        XCTAssertEqual(outcome.state.current, .idle)
    }

    func test_release_without_a_package_is_refused_before_anything_is_fetched() {
        let outcome = run(scenario(.success(info(downloadURL: ""))))

        XCTAssertEqual(outcome.reply, "В релизе нет файла .pkg")
        XCTAssertFalse(outcome.events.contains("fetch"))
        XCTAssertEqual(outcome.state.current, .idle)
    }

    func test_no_newer_release_is_refused() {
        let outcome = run(scenario(.success(info(latest: "0.4.0", isNewer: false))))

        XCTAssertEqual(outcome.reply, "Обновления нет: установлена 0.4.0")
    }

    func test_download_failure_is_remembered_for_the_client() {
        var failing = scenario()
        failing.downloadError = Boom(text: "нет сети")

        let outcome = run(failing)

        XCTAssertEqual(outcome.state.current.phase, .failed)
        XCTAssertEqual(outcome.state.current.failure, "Не удалось скачать пакет: нет сети")
        XCTAssertFalse(outcome.events.contains("install"))
    }

    func test_install_failure_is_remembered_for_the_client() {
        var failing = scenario()
        failing.installError = Boom(text: "код 1")

        let outcome = run(failing)

        XCTAssertEqual(outcome.state.current.phase, .failed)
        XCTAssertEqual(outcome.state.current.failure, "Установка не удалась: код 1")
    }

    // MARK: - Подписанный релиз

    func test_signed_release_is_checked_then_answered_then_downloaded_then_installed() {
        let outcome = run(scenario())

        XCTAssertTrue(outcome.replied)
        XCTAssertNil(outcome.reply, "ответ «установка начата» уходит до скачивания")
        XCTAssertEqual(
            outcome.events.all.filter { !$0.hasPrefix("log") },
            ["fetch SHA256SUMS", "fetch SHA256SUMS.sig", "reply", "download", "install \(packagePath!)", "pin"]
        )
        XCTAssertEqual(outcome.state.current, .idle)
    }

    // MARK: - Закрепление приложения после установки

    /// Закрепление постинсталла пишется в конце скрипта: упади он раньше, а payload уже
    /// лёг, закрепление осталось бы от прежнего приложения, и демон отверг бы новое навсегда.
    /// Поэтому закрепляет и сам демон — при любом исходе установщика.
    func test_installed_app_is_pinned_again_when_the_installer_failed() {
        var failing = scenario()
        failing.installError = Boom(text: "postinstall упал")

        let outcome = run(failing)

        XCTAssertEqual(outcome.state.current.failure, "Установка не удалась: postinstall упал")
        XCTAssertTrue(outcome.events.contains("pin"), "payload мог лечь, даже если скрипты упали")
        let order = outcome.events.all.filter { $0.hasPrefix("install") || $0 == "pin" }
        XCTAssertEqual(order, ["install \(packagePath!)", "pin"], "закрепление — только после установщика")
    }

    func test_pin_failure_is_logged_and_does_not_replace_the_install_result() {
        var failing = scenario()
        failing.pinError = Boom(text: "нет подписи")

        let outcome = run(failing)

        XCTAssertEqual(outcome.state.current, .idle)
        XCTAssertTrue(outcome.events.all.contains { $0.hasPrefix("log") && $0.contains("нет подписи") })
    }

    func test_nothing_is_pinned_when_nothing_was_installed() {
        var failing = scenario()
        failing.downloadError = Boom(text: "нет сети")

        XCTAssertFalse(run(failing).events.contains("pin"))
        XCTAssertFalse(run(scenario(.success(info(signatureURL: "")))).events.contains("pin"))
    }

    func test_release_without_the_signature_asset_is_not_installed() {
        let result = run(scenario(.success(info(signatureURL: ""))))

        XCTAssertEqual(result.reply, "Обновление не прошло проверку подписи: релиз не подписан")
        XCTAssertFalse(result.events.contains("download"))
        XCTAssertFalse(result.events.contains("install"))
        XCTAssertEqual(result.state.current, .idle)
    }

    func test_release_without_the_checksums_asset_is_not_installed() {
        let result = run(scenario(.success(info(checksumsURL: ""))))

        XCTAssertEqual(result.reply, "Обновление не прошло проверку подписи: релиз не подписан")
        XCTAssertFalse(result.events.contains("download"))
    }

    func test_signature_by_another_key_is_not_installed() throws {
        var forged = scenario()
        forged.signature = try Curve25519.Signing.PrivateKey().signature(for: forged.sums ?? Data())

        let result = run(forged)

        XCTAssertEqual(result.reply, "Обновление не прошло проверку подписи: подпись не совпала")
        XCTAssertFalse(result.events.contains("download"))
        XCTAssertFalse(result.events.contains("install"))
    }

    func test_checksums_changed_after_signing_are_not_installed() {
        var tampered = scenario()
        tampered.sums = sums(listing: "Sample-0.4.2.pkg", bytes: Data("подмена".utf8))

        let result = run(tampered)

        XCTAssertEqual(result.reply, "Обновление не прошло проверку подписи: подпись не совпала")
        XCTAssertFalse(result.events.contains("install"))
    }

    /// Подписан только старый ассет: он не должен выдавать себя за новый.
    func test_signed_list_that_names_only_an_older_asset_is_not_installed() throws {
        var old = scenario()
        old.sums = sums(listing: "Sample-0.4.1.pkg", bytes: packageBytes)
        old.signature = try signer.signature(for: old.sums ?? Data())

        let result = run(old)

        XCTAssertEqual(
            result.reply,
            "Обновление не прошло проверку подписи: файла Sample-0.4.2.pkg нет в списке контрольных сумм"
        )
        XCTAssertFalse(result.events.contains("download"))
    }

    func test_checksums_download_failure_is_reported_and_nothing_is_installed() {
        var offline = scenario()
        offline.fetchError = Boom(text: "нет сети")

        let result = run(offline)

        XCTAssertEqual(result.reply, "Не удалось скачать контрольные суммы: нет сети")
        XCTAssertFalse(result.events.contains("download"))
        XCTAssertEqual(result.state.current, .idle)
    }

    func test_downloaded_file_with_another_sum_is_not_installed_and_is_removed() {
        var swapped = scenario()
        swapped.downloaded = Data("подменённый пакет".utf8)

        let result = run(swapped)

        XCTAssertNil(result.reply, "суммы подписаны верно — отказ приходит после скачивания, через состояние")
        XCTAssertEqual(result.state.current.phase, .failed)
        XCTAssertEqual(
            result.state.current.failure,
            "Обновление не прошло проверку подписи: контрольная сумма Sample-0.4.2.pkg не совпала"
        )
        XCTAssertFalse(result.events.contains("install"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: packagePath), "непроверенный пакет не должен лежать под root")
    }

    func test_every_refusal_goes_to_the_journal() {
        var forged = scenario()
        forged.signature = Data(count: 64)

        let result = run(forged)

        XCTAssertTrue(
            result.events.all.contains("log Обновление не прошло проверку подписи: подпись не совпала")
        )
    }
}

import Darwin
import Security
import XCTest
import UpdateKitCore
@testable import UpdateKitHelper

/// Клиентом демона считается только приложение с закреплённым cdhash. Закрепляет его
/// postinstall и сам демон после своей успешной установки; пока закрепления нет,
/// соединения не принимаются.
final class ClientPinTests: XCTestCase {

    private var root: String!
    private let me = getuid()
    private let pinned = "3d8d2e5be50d86f53ed0ed5d054a4506361c3220"

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "pin-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        chmod(root, 0o700)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(atPath: root!) }
    }

    private var pinPath: String { root + "/client-cdhash" }

    private func pin(app: String = "/nonexistent/Sample.app") -> ClientPin {
        ClientPin(pinPath: pinPath, appPath: app, owner: me)
    }

    private func writePin(_ text: String, mode: mode_t = 0o600) {
        FileManager.default.createFile(atPath: pinPath, contents: Data(text.utf8))
        chmod(pinPath, mode)
    }

    // MARK: - Чтение

    func test_valid_pin_is_read() {
        writePin(pinned + "\n")

        XCTAssertEqual(try? pin().read().get(), pinned)
    }

    func test_missing_pin_is_reported_as_missing() {
        XCTAssertEqual(pin().read(), .failure(.missing))
    }

    func test_pin_readable_by_others_is_not_trusted() {
        writePin(pinned, mode: 0o644)

        guard case .failure(.untrusted(let text)) = pin().read() else {
            return XCTFail("файл с правами шире 0600 доверия не заслуживает")
        }
        XCTAssertTrue(text.contains(pinPath))
    }

    func test_pin_in_a_wide_directory_is_not_trusted() throws {
        writePin(pinned)
        chmod(root, 0o755)

        guard case .failure(.untrusted) = pin().read() else {
            return XCTFail("подменить файл в каталоге с широкими правами может любой")
        }
    }

    func test_symlinked_pin_is_not_trusted() throws {
        let target = root + "/real"
        FileManager.default.createFile(atPath: target, contents: Data(pinned.utf8))
        chmod(target, 0o600)
        try FileManager.default.createSymbolicLink(atPath: pinPath, withDestinationPath: target)

        guard case .failure(.untrusted) = pin().read() else { return XCTFail() }
    }

    func test_pin_of_another_owner_is_not_trusted() {
        writePin(pinned)

        guard case .failure(.untrusted) = ClientPin(
            pinPath: pinPath, appPath: "/x", owner: me &+ 1
        ).read() else { return XCTFail() }
    }

    /// В файле не cdhash — в требование его подставлять нельзя: строка уходит
    /// в язык требований подписи.
    func test_malformed_contents_are_rejected() {
        for bad in ["", "zz", String(repeating: "a", count: 39), String(repeating: "a", count: 41),
                    pinned + "\" or anchor apple", "H\"\(pinned)\"", pinned.uppercased()] {
            writePin(bad)
            guard case .failure(.untrusted) = pin().read() else {
                return XCTFail("«\(bad)» принято за cdhash")
            }
        }
    }

    // MARK: - Запись

    func test_written_pin_is_private_and_readable_back() throws {
        try pin().write(cdhash: pinned)

        var info = stat()
        XCTAssertEqual(lstat(pinPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(try pin().read().get(), pinned)
    }

    func test_writing_replaces_the_old_pin_and_leaves_no_temporary_files() throws {
        try pin().write(cdhash: String(repeating: "1", count: 40))
        try pin().write(cdhash: pinned)

        XCTAssertEqual(try pin().read().get(), pinned)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), ["client-cdhash"])
    }

    func test_writing_creates_the_private_directory() throws {
        let nested = root + "/weto"
        let target = ClientPin(pinPath: nested + "/client-cdhash", appPath: "/x", owner: me)

        try target.write(cdhash: pinned)

        var info = stat()
        XCTAssertEqual(lstat(nested, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func test_pin_is_not_written_into_a_wide_directory() throws {
        chmod(root, 0o755)

        XCTAssertThrowsError(try pin().write(cdhash: pinned))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinPath))
    }

    func test_garbage_is_not_written_as_a_pin() {
        XCTAssertThrowsError(try pin().write(cdhash: "не хэш"))
    }

    // MARK: - cdhash настоящего кода

    /// Подписанная копия системного бинарника: у теста нет приложения, но cdhash,
    /// выданный `SecStaticCode`, обязан совпасть с тем, что печатает `codesign`.
    private func signedCopy() throws -> String {
        let copy = root + "/signed"
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: copy)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", "--options", "runtime", copy]
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try XCTSkipUnless(process.terminationStatus == 0, "codesign недоступен")
        return copy
    }

    private func codesignCDHash(_ path: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-d", "--verbose=4", path]
        let output = Pipe()
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n")
            .first { $0.hasPrefix("CDHash=") }
            .map { String($0.dropFirst("CDHash=".count)) } ?? ""
    }

    func test_cdhash_of_a_signed_binary_matches_codesign() throws {
        let path = try signedCopy()

        XCTAssertEqual(try ClientPin.cdhash(ofCodeAt: path), try codesignCDHash(path))
    }

    func test_unsigned_or_missing_code_has_no_cdhash() {
        XCTAssertThrowsError(try ClientPin.cdhash(ofCodeAt: "/nonexistent/Sample.app"))
    }

    func test_pinning_the_installed_app_writes_its_cdhash() throws {
        let path = try signedCopy()

        try pin(app: path).pinInstalledApp()

        XCTAssertEqual(try pin().read().get(), try codesignCDHash(path))
    }

    /// Требование, построенное из закрепления, принимает ровно этот код.
    func test_requirement_accepts_the_pinned_code_and_rejects_another() throws {
        let path = try signedCopy()
        let requirementText = ClientAuthorization.requirement(forCDHash: try ClientPin.cdhash(ofCodeAt: path))

        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(requirementText as CFString, [], &requirement), errSecSuccess)

        func check(_ file: String) -> OSStatus {
            var code: SecStaticCode?
            SecStaticCodeCreateWithPath(URL(fileURLWithPath: file) as CFURL, [], &code)
            return SecStaticCodeCheckValidity(code!, [], requirement)
        }
        XCTAssertEqual(check(path), errSecSuccess)
        XCTAssertNotEqual(check("/usr/bin/false"), errSecSuccess)
    }
}

/// Решение о соединении по закреплению.
final class ClientAuthorizationTests: XCTestCase {

    private let pinned = "3d8d2e5be50d86f53ed0ed5d054a4506361c3220"

    private func decide(_ pin: Result<String, ClientPin.Problem>, debug: Bool) -> ClientAuthorization.Decision {
        ClientAuthorization.decide(pin: pin, debugBuild: debug)
    }

    func test_pinned_hash_becomes_a_cdhash_requirement() {
        XCTAssertEqual(decide(.success(pinned), debug: false), .requirement("cdhash H\"\(pinned)\""))
    }

    func test_the_pin_wins_in_debug_builds_too() {
        XCTAssertEqual(decide(.success(pinned), debug: true), .requirement("cdhash H\"\(pinned)\""))
    }

    func test_release_build_refuses_without_a_pin() {
        guard case .refused = decide(.failure(.missing), debug: false) else {
            return XCTFail("без закрепления соединения не принимаются")
        }
    }

    func test_release_build_refuses_an_untrusted_pin_and_says_why() {
        guard case .refused(let text) = decide(.failure(.untrusted("права шире 0600")), debug: false) else {
            return XCTFail()
        }
        XCTAssertTrue(text.contains("права шире 0600"))
    }

    func test_debug_build_without_a_pin_falls_back_to_the_path_check() {
        XCTAssertEqual(decide(.failure(.missing), debug: true), .legacyPath)
    }

    /// Закрепление, которому нельзя доверять, — не «закрепления нет»: даже dev-сборка
    /// не должна молча падать на проверку по пути.
    func test_debug_build_does_not_fall_back_when_the_pin_is_untrusted() {
        guard case .refused = decide(.failure(.untrusted("x")), debug: true) else {
            return XCTFail()
        }
    }
}

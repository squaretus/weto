import Darwin
import XCTest
@testable import UpdateKitHelper

/// Каталоги и файлы демона лежат под root, и пока он ими пользуется, подменить их
/// из пользовательского процесса нельзя. Владельца в тестах подставляет текущий
/// пользователь: настоящего root у теста нет.
final class TrustedPathTests: XCTestCase {

    private var root: String!
    private let me = getuid()

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "trusted-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(atPath: root!) }
    }

    private func directory(_ name: String, mode: mode_t) throws -> String {
        let path = root + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        chmod(path, mode)
        return path
    }

    private func file(_ name: String, mode: mode_t) -> String {
        let path = root + "/" + name
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        chmod(path, mode)
        return path
    }

    // MARK: - Каталог

    func test_private_directory_of_the_expected_owner_is_trusted() throws {
        XCTAssertNil(TrustedPath.problem(withDirectory: try directory("ok", mode: 0o700), owner: me))
    }

    func test_stricter_modes_are_fine() throws {
        XCTAssertNil(TrustedPath.problem(withDirectory: try directory("strict", mode: 0o500), owner: me))
    }

    func test_directory_open_to_group_or_others_is_refused() throws {
        for mode: mode_t in [0o755, 0o750, 0o701, 0o770, 0o777] {
            let path = try directory("m\(mode)", mode: mode)
            let problem = TrustedPath.problem(withDirectory: path, owner: me)

            XCTAssertNotNil(problem, "права \(String(mode, radix: 8)) шире 0700")
            XCTAssertTrue(problem?.contains(path) == true, "в тексте должен быть путь")
        }
    }

    func test_symlink_to_a_directory_is_refused() throws {
        let target = try directory("real", mode: 0o700)
        let link = root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        let problem = TrustedPath.problem(withDirectory: link, owner: me)

        XCTAssertNotNil(problem)
        XCTAssertTrue(problem?.contains("ссылк") == true)
    }

    func test_directory_of_another_owner_is_refused() throws {
        let path = try directory("foreign", mode: 0o700)

        let problem = TrustedPath.problem(withDirectory: path, owner: me &+ 1)

        XCTAssertNotNil(problem)
    }

    func test_a_regular_file_is_not_a_directory() {
        XCTAssertNotNil(TrustedPath.problem(withDirectory: file("plain", mode: 0o600), owner: me))
    }

    func test_missing_directory_is_a_problem_for_the_check() {
        XCTAssertNotNil(TrustedPath.problem(withDirectory: root + "/nope", owner: me))
    }

    // MARK: - Создание

    func test_missing_directory_is_created_private_whatever_the_umask() throws {
        let previous = umask(0)
        defer { umask(previous) }
        let path = root + "/created"

        try TrustedPath.ensureDirectory(path, owner: me)

        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func test_existing_wide_directory_is_not_silently_fixed() throws {
        let path = try directory("wide", mode: 0o755)

        XCTAssertThrowsError(try TrustedPath.ensureDirectory(path, owner: me))

        var info = stat()
        lstat(path, &info)
        XCTAssertEqual(info.st_mode & 0o777, 0o755, "права не правим молча: кто их расширил, должен быть виден")
    }

    func test_existing_private_directory_passes() throws {
        XCTAssertNoThrow(try TrustedPath.ensureDirectory(try directory("fine", mode: 0o700), owner: me))
    }

    // MARK: - Файл

    func test_private_file_is_trusted() {
        XCTAssertNil(TrustedPath.problem(withFile: file("pin", mode: 0o600), owner: me))
    }

    func test_file_readable_by_others_is_refused() {
        for mode: mode_t in [0o644, 0o640, 0o602, 0o666] {
            XCTAssertNotNil(
                TrustedPath.problem(withFile: file("f\(mode)", mode: mode), owner: me),
                "права \(String(mode, radix: 8)) шире 0600"
            )
        }
    }

    func test_symlink_to_a_file_is_refused() throws {
        let target = file("target", mode: 0o600)
        let link = root + "/pin-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        XCTAssertNotNil(TrustedPath.problem(withFile: link, owner: me))
    }

    func test_file_of_another_owner_is_refused() {
        XCTAssertNotNil(TrustedPath.problem(withFile: file("alien", mode: 0o600), owner: me &+ 1))
    }

    func test_missing_file_is_a_problem() {
        XCTAssertNotNil(TrustedPath.problem(withFile: root + "/absent", owner: me))
    }
}

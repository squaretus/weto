import Darwin
import XCTest
@testable import UpdateKitHelper

/// Журнал демона в файле: ротация по размеру, один прежний файл.
final class RotatingLogFileTests: XCTestCase {

    private var directory: String!
    private var path: String { directory + "/helper.log" }
    private var previousPath: String { path + ".1" }

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "log-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        addTeardownBlock { [directory] in try? FileManager.default.removeItem(atPath: directory!) }
    }

    private func read(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    func test_a_line_is_appended_with_a_level_and_a_newline() {
        let log = RotatingLogFile(path: path, maxBytes: 1024)

        log.append(level: "info", "слушаю com.example.helper")
        log.append(level: "error", "соединение отклонено")

        let lines = read(path).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("info слушаю com.example.helper"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix("error соединение отклонено"), lines[1])
    }

    func test_the_file_is_created_readable_by_everyone_and_writable_by_owner_only() {
        let log = RotatingLogFile(path: path, maxBytes: 1024)

        log.append(level: "info", "x")

        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o644)
    }

    func test_appending_continues_an_existing_file() {
        RotatingLogFile(path: path, maxBytes: 4096).append(level: "info", "первая")
        RotatingLogFile(path: path, maxBytes: 4096).append(level: "info", "вторая")

        XCTAssertEqual(read(path).split(separator: "\n").count, 2)
    }

    func test_a_full_file_becomes_the_previous_one() throws {
        let log = RotatingLogFile(path: path, maxBytes: 200)
        for index in 0..<6 { log.append(level: "info", "запись номер \(index) " + String(repeating: "я", count: 20)) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: previousPath))
        XCTAssertFalse(read(previousPath).isEmpty)
        XCTAssertLessThanOrEqual(try fileSize(path), 200)
        XCTAssertTrue(read(path).contains("запись номер 5"), "последняя запись — в текущем файле")
    }

    func test_only_one_previous_file_is_kept() throws {
        let log = RotatingLogFile(path: path, maxBytes: 120)
        for index in 0..<40 { log.append(level: "info", "запись \(index)") }

        let names = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
        XCTAssertEqual(names, ["helper.log", "helper.log.1"])
        XCTAssertFalse(read(previousPath).contains("запись 0\n"), "самый старый файл вытеснен")
    }

    func test_size_limit_is_checked_against_what_is_already_on_disk() throws {
        try String(repeating: "x", count: 190).write(toFile: path, atomically: true, encoding: .utf8)
        let log = RotatingLogFile(path: path, maxBytes: 200)

        log.append(level: "info", "ещё строка, которая не влезает")

        XCTAssertTrue(FileManager.default.fileExists(atPath: previousPath))
        XCTAssertFalse(read(path).contains("xxxx"))
    }

    func test_a_single_line_longer_than_the_limit_is_still_written() {
        let log = RotatingLogFile(path: path, maxBytes: 20)

        log.append(level: "info", String(repeating: "я", count: 100))

        XCTAssertTrue(read(path).contains("яяяя"))
    }

    /// Журнал пишет root: по подставленной ссылке он не должен писать в чужой файл.
    func test_a_symlink_in_place_of_the_log_is_not_followed() throws {
        let victim = directory + "/victim"
        try "нетронуто".write(toFile: victim, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: victim)

        RotatingLogFile(path: path, maxBytes: 4096).append(level: "info", "запись")

        XCTAssertEqual(read(victim), "нетронуто")
    }

    /// Жёсткую ссылку O_NOFOLLOW не ловит: файл с двумя именами считается подставленным.
    func test_a_hard_link_in_place_of_the_log_is_not_written() throws {
        let victim = directory + "/victim"
        try "нетронуто".write(toFile: victim, atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(atPath: victim, toPath: path)

        RotatingLogFile(path: path, maxBytes: 4096).append(level: "info", "запись")

        XCTAssertEqual(read(victim), "нетронуто")
    }

    func test_a_missing_directory_does_not_crash_the_daemon() {
        let log = RotatingLogFile(path: directory + "/нет/такого/helper.log", maxBytes: 100)

        log.append(level: "info", "некуда писать")
    }

    private func fileSize(_ path: String) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    }
}

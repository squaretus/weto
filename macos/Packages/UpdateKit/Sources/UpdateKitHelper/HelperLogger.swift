import Darwin
import Foundation
import os

/// Журнал демона. У root-процесса нет пользовательского интерфейса, поэтому понять,
/// что произошло при установке, можно только по логу: системному и, если задан путь,
/// по файлу с ротацией — его читают и без `log show`.
public struct HelperLogger: Sendable {

    private let logger: Logger
    private let file: RotatingLogFile?

    public init(subsystem: String, filePath: String? = nil) {
        self.logger = Logger(subsystem: subsystem, category: "Helper")
        self.file = filePath.map { RotatingLogFile(path: $0) }
    }

    public func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
        file?.append(level: "info", message)
    }

    public func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        file?.append(level: "error", message)
    }
}

/// Файл журнала: root, 0644, по достижении предела текущий файл становится прежним
/// (`<путь>.1`, прежний прежнего удаляется), и запись продолжается в новом.
///
/// Запись не должна ронять демон: нет каталога или места — строка пропадает,
/// системный журнал остаётся.
final class RotatingLogFile: @unchecked Sendable {

    private let path: String
    private let maxBytes: Int
    private let lock = NSLock()
    private let formatter = ISO8601DateFormatter()

    init(path: String, maxBytes: Int = 1_048_576) {
        self.path = path
        self.maxBytes = maxBytes
    }

    func append(level: String, _ message: String) {
        let line = Array("\(formatter.string(from: Date())) \(level) \(message)\n".utf8)

        lock.lock()
        defer { lock.unlock() }

        rotateIfNeeded(adding: line.count)

        // O_NOFOLLOW: журнал пишет root, и подставленная на место файла ссылка
        // не должна уводить запись в чужой файл.
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }

        // Жёсткую ссылку O_NOFOLLOW не ловит: файл, у которого больше одного имени,
        // чужой владелец или не обычный тип, — подставлен, и root в него не пишет.
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == getuid()
        else { return }

        fchmod(descriptor, 0o644)
        _ = line.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
    }

    private func rotateIfNeeded(adding bytes: Int) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_size > 0 else { return }
        guard Int(info.st_size) + bytes > maxBytes else { return }

        // rename заменяет прежний файл атомарно: двух прежних не бывает.
        rename(path, path + ".1")
    }
}

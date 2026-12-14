import Darwin
import Foundation

/// Проверки каталогов и файлов, которым демон под root доверяет.
///
/// Каталог `/var/db/weto` и всё, что в нём, должно принадлежать root и быть закрыто
/// от остальных: иначе пользовательский процесс подменил бы скачанный пакет между
/// проверкой суммы и `installer`, а закреплённый cdhash — собой. Проверяется через
/// `lstat`: ссылку по пути не разворачиваем, а отказываем.
enum TrustedPath {

    /// Текст проблемы либо `nil`, если каталог годится: не ссылка, свой владелец,
    /// права не шире 0700.
    static func problem(withDirectory path: String, owner: uid_t) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "каталога \(path) нет или он недоступен" }

        if (info.st_mode & S_IFMT) == S_IFLNK {
            return "\(path) — символическая ссылка, а не каталог"
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return "\(path) не каталог" }
        guard info.st_uid == owner else {
            return "каталог \(path) принадлежит пользователю \(info.st_uid), а не \(owner)"
        }
        guard (info.st_mode & 0o077) == 0 else {
            return "права каталога \(path) — \(octal(info.st_mode)), шире 0700"
        }
        return nil
    }

    /// То же для файла: не ссылка, свой владелец, права не шире 0600.
    static func problem(withFile path: String, owner: uid_t) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "файла \(path) нет или он недоступен" }

        if (info.st_mode & S_IFMT) == S_IFLNK {
            return "\(path) — символическая ссылка, а не файл"
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return "\(path) не обычный файл" }
        guard info.st_uid == owner else {
            return "файл \(path) принадлежит пользователю \(info.st_uid), а не \(owner)"
        }
        guard (info.st_mode & 0o177) == 0 else {
            return "права файла \(path) — \(octal(info.st_mode)), шире 0600"
        }
        return nil
    }

    /// Создаёт каталог с правами 0700, если его нет, и проверяет его. Уже существующий
    /// с широкими правами не правится молча: кто и когда их расширил, должно быть видно
    /// в журнале, а не исчезнуть вместе с вызовом `chmod`.
    static func ensureDirectory(_ path: String, owner: uid_t) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw HelperError.untrustedPath("каталог \(path) недоступен") }
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
                throw HelperError.untrustedPath("не удалось создать каталог \(path): \(String(cString: strerror(errno)))")
            }
            // `mkdir` уважает umask: права выставляем явно.
            chmod(path, 0o700)
        }
        if let problem = problem(withDirectory: path, owner: owner) {
            throw HelperError.untrustedPath(problem)
        }
    }

    private static func octal(_ mode: mode_t) -> String {
        "0" + String(mode & 0o777, radix: 8)
    }
}

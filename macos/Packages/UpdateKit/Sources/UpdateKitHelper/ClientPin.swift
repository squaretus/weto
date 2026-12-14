import Darwin
import Foundation
import Security

/// Закреплённый cdhash приложения-клиента: файл root (0600) в каталоге root (0700).
///
/// Пишет его postinstall после установки и демон после своей успешной установки,
/// вычисляя cdhash из установленного приложения. Читает демон при каждом соединении
/// и превращает в требование подписи (`ClientAuthorization`). Пока файла нет,
/// соединения не принимаются: без Developer ID сверять клиента больше не с чем,
/// кроме хэша самого кода.
public struct ClientPin: Sendable {

    public enum Problem: Error, Equatable, Sendable {
        /// Файла нет: приложение ещё не закреплено.
        case missing
        /// Файл или каталог не прошли проверку владельца и прав, либо содержимое не cdhash.
        case untrusted(String)
    }

    private let pinPath: String
    private let appPath: String
    private let owner: uid_t

    /// `owner` — кому обязаны принадлежать файл и каталог; в бою root, тест подставляет себя.
    public init(pinPath: String, appPath: String, owner: uid_t = 0) {
        self.pinPath = pinPath
        self.appPath = appPath
        self.owner = owner
    }

    private var directory: String { (pinPath as NSString).deletingLastPathComponent }

    // MARK: - Чтение

    public func read() -> Result<String, Problem> {
        var info = stat()
        guard lstat(pinPath, &info) == 0 else {
            return errno == ENOENT ? .failure(.missing) : .failure(.untrusted("файл \(pinPath) недоступен"))
        }
        if let problem = TrustedPath.problem(withDirectory: directory, owner: owner)
            ?? TrustedPath.problem(withFile: pinPath, owner: owner) {
            return .failure(.untrusted(problem))
        }

        let descriptor = open(pinPath, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return .failure(.untrusted("файл \(pinPath) не открылся")) }
        defer { close(descriptor) }

        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count > 0 else { return .failure(.untrusted("файл \(pinPath) пуст")) }

        let text = String(decoding: buffer[0..<count], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isCDHash(text) else {
            return .failure(.untrusted("в файле \(pinPath) не cdhash"))
        }
        return .success(text)
    }

    // MARK: - Запись

    /// Атомарно: временный файл 0600 рядом (`O_EXCL`, без ссылок) и `rename`.
    public func write(cdhash: String) throws {
        guard Self.isCDHash(cdhash) else {
            throw HelperError.codeSignature("«\(cdhash)» не похоже на cdhash")
        }
        try TrustedPath.ensureDirectory(directory, owner: owner)

        let temporary = "\(directory)/.client-cdhash.\(UUID().uuidString)"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw HelperError.untrustedPath("не удалось создать \(temporary): \(String(cString: strerror(errno)))")
        }

        let bytes = Array((cdhash + "\n").utf8)
        let written = bytes.withUnsafeBufferPointer { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)

        guard written == bytes.count, rename(temporary, pinPath) == 0 else {
            unlink(temporary)
            throw HelperError.untrustedPath("не удалось записать \(pinPath): \(String(cString: strerror(errno)))")
        }
    }

    /// Закрепляет приложение, установленное сейчас.
    public func pinInstalledApp() throws {
        try write(cdhash: Self.cdhash(ofCodeAt: appPath))
    }

    // MARK: - cdhash

    /// cdhash из подписи кода: тот же, что печатает `codesign -d --verbose=4` (`CDHash=`).
    /// Целостность кода здесь не проверяется: закрепляется то, что установлено, а при
    /// каждом соединении ядро сверяет хэш с живым процессом.
    public static func cdhash(ofCodeAt path: String) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code
        else { throw HelperError.codeSignature("не удалось открыть код \(path)") }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data,
              !unique.isEmpty
        else { throw HelperError.codeSignature("у \(path) нет подписи с cdhash") }

        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// 20 байт строчным hex. Строка уходит в язык требований подписи, поэтому
    /// любое отклонение — отказ, а не «почти cdhash».
    static func isCDHash(_ text: String) -> Bool {
        text.count == 40 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}

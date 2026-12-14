import Foundation
import Darwin
import UpdateKitCore

/// Кто имеет право говорить с демоном.
///
/// **Контекст:** Developer ID у проекта нет, и requirement по team-id неприменим.
/// Сверять клиента можно только по хэшу его кода: демон берёт закреплённый cdhash
/// установленного приложения (`ClientPin`) и просит систему проверить соединение
/// требованием `cdhash H"…"` — `NSXPCConnection.setCodeSigningRequirement`. Проверка
/// идёт по audit token соединения, а не по pid и не по пути файла: путь можно
/// подменить, pid — переиспользовать.
///
/// **Модель угроз:** отсекает всё, что не является ровно установленной сборкой
/// приложения. Приложение подписано с hardened runtime — иначе `DYLD_INSERT_LIBRARIES`
/// внедрял бы код в разрешённый бинарник. НЕ защищает от root: root может переписать
/// и закрепление. Пока закрепления нет, соединения не принимаются.
///
/// Единственное исключение — сборка DEBUG демона: до закрепления она узнаёт dev-сборки
/// по пути, как раньше. В релизном пакете этого кода нет.
public struct ClientAuthorization: Sendable {

    public enum Decision: Equatable, Sendable {
        /// Принять, потребовав от клиента этот код подписи.
        case requirement(String)
        /// Только DEBUG: решает путь исполняемого файла клиента.
        case legacyPath
        case refused(String)
    }

    private let configuration: UpdateFeedConfiguration
    private let pin: ClientPin

    public init(configuration: UpdateFeedConfiguration, owner: uid_t = 0) {
        self.configuration = configuration
        self.pin = ClientPin(
            pinPath: configuration.clientPinPath,
            appPath: configuration.installedAppPath,
            owner: owner
        )
    }

    #if DEBUG
    static let isDebugBuild = true
    #else
    static let isDebugBuild = false
    #endif

    public var clientPin: ClientPin { pin }

    public func decide() -> Decision {
        Self.decide(pin: pin.read(), debugBuild: Self.isDebugBuild)
    }

    static func decide(pin: Result<String, ClientPin.Problem>, debugBuild: Bool) -> Decision {
        switch pin {
        case .success(let hash):
            return .requirement(requirement(forCDHash: hash))
        case .failure(.missing):
            // Закрепления нет: релизный демон молчит, dev-сборка узнаёт своих по пути.
            return debugBuild
                ? .legacyPath
                : .refused("закрепление приложения (cdhash) не найдено — соединения не принимаются")
        case .failure(.untrusted(let text)):
            return .refused("закреплению приложения нельзя доверять: \(text)")
        }
    }

    /// Строка уходит в язык требований подписи; `cdhash` проверен `ClientPin` как 40 hex.
    static func requirement(forCDHash hash: String) -> String {
        "cdhash H\"\(hash)\""
    }

    // MARK: - Только DEBUG

    /// `PROC_PIDPATHINFO_MAXSIZE` не экспортируется в Swift, поэтому размер буфера
    /// задан литералом — это то же зафиксированное значение 4 * MAXPATHLEN.
    public static func executablePath(forPID pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// В релизной сборке всегда `false`: проверка по пути — не защита.
    public func isLegacyPathAuthorized(pid: pid_t) -> Bool {
        #if DEBUG
        guard let path = Self.executablePath(forPID: pid) else { return false }
        if configuration.clientExecutablePaths.contains(path) { return true }
        return configuration.debugClientExecutableSuffixes.contains { path.hasSuffix($0) }
        #else
        return false
        #endif
    }
}

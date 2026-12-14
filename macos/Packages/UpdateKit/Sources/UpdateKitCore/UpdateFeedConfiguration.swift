import Foundation

/// Всё, чем один проект отличается от другого в механизме обновления.
///
/// Пакет не знает ни одной константы конкретного приложения: адреса, пути,
/// имя mach-сервиса и интервалы приходят сюда снаружи. Перенос механизма
/// в новый проект — это новое значение этой структуры и адаптер темы,
/// а не правка кода пакета.
public struct UpdateFeedConfiguration: Equatable, Sendable {

    public let owner: String
    public let repository: String
    public let appDisplayName: String

    /// Расширение ассета релиза, который умеет ставить демон.
    public let assetSuffix: String

    /// Имя ассета, которое строится из версии тега: `{version}` заменяется версией
    /// без `v`. Ставится только ассет с ровно таким именем — иначе подписанный
    /// старый ассет выдавался бы за новый.
    public let assetNameTemplate: String

    /// Открытый ключ подписи релизов: base64 сырых 32 байт Ed25519. Подпись стоит
    /// на `SHA256SUMS`, а уже суммы удостоверяют каждый ассет.
    public let releaseSigningPublicKey: String

    public let machServiceName: String

    /// Путь установленного приложения: демон читает оттуда версию, с которой
    /// сравнивает релиз. Свою собственную сборку он сравнивать не должен.
    public let installedAppPath: String

    /// Кому позволено говорить с демоном — полные пути исполняемых файлов.
    public let clientExecutablePaths: [String]

    /// Пути отладочных сборок; проверяются только в DEBUG-сборке демона.
    public let debugClientExecutableSuffixes: [String]

    /// Каталог под скачанный пакет: создаётся под root с правами 0700.
    public let workingDirectory: String

    /// Файл root (0600) с закреплённым cdhash приложения: клиентом демона
    /// считается только процесс с этим cdhash. Пока файла нет, соединения
    /// не принимаются.
    public let clientPinPath: String

    /// Право, которым защищено самоудаление: правило «администратор»,
    /// запрос пароля идёт на стороне клиента.
    public let uninstallRightName: String

    /// Файл журнала демона (root, 0644, ротация по 1 МБ). `nil` — только системный журнал.
    public let logFilePath: String?

    public let daemonPlistPath: String
    public let daemonBinaryPath: String
    public let logSubsystem: String

    /// Сюит `UserDefaults`, в котором живут пропуск версии, отсрочка и тумблер.
    public let defaultsSuite: String

    /// Что ещё снести при удалении, кроме своих файлов: пути принадлежат
    /// приложению-хозяину, а права на них есть только у демона.
    public let additionalUninstallPaths: [String]

    /// Идентификатор установочного пакета. Задан — при удалении демон забудет
    /// чек установки, иначе система продолжает считать пакет установленным,
    /// хотя файлов уже нет.
    public let packageIdentifier: String?

    public let checkInterval: TimeInterval
    public let progressPollInterval: TimeInterval

    public init(
        owner: String,
        repository: String,
        appDisplayName: String,
        assetSuffix: String,
        assetNameTemplate: String,
        releaseSigningPublicKey: String,
        machServiceName: String,
        installedAppPath: String,
        clientExecutablePaths: [String],
        debugClientExecutableSuffixes: [String],
        workingDirectory: String,
        clientPinPath: String,
        uninstallRightName: String,
        logFilePath: String? = nil,
        daemonPlistPath: String,
        daemonBinaryPath: String,
        logSubsystem: String,
        defaultsSuite: String,
        additionalUninstallPaths: [String] = [],
        packageIdentifier: String? = nil,
        checkInterval: TimeInterval = 3600,
        progressPollInterval: TimeInterval = 0.4
    ) {
        self.owner = owner
        self.repository = repository
        self.appDisplayName = appDisplayName
        self.assetSuffix = assetSuffix
        self.assetNameTemplate = assetNameTemplate
        self.releaseSigningPublicKey = releaseSigningPublicKey
        self.machServiceName = machServiceName
        self.installedAppPath = installedAppPath
        self.clientExecutablePaths = clientExecutablePaths
        self.debugClientExecutableSuffixes = debugClientExecutableSuffixes
        self.workingDirectory = workingDirectory
        self.clientPinPath = clientPinPath
        self.uninstallRightName = uninstallRightName
        self.logFilePath = logFilePath
        self.daemonPlistPath = daemonPlistPath
        self.daemonBinaryPath = daemonBinaryPath
        self.logSubsystem = logSubsystem
        self.defaultsSuite = defaultsSuite
        self.additionalUninstallPaths = additionalUninstallPaths
        self.packageIdentifier = packageIdentifier
        self.checkInterval = checkInterval
        self.progressPollInterval = progressPollInterval
    }

    public var latestReleaseURL: String {
        "https://api.github.com/repos/\(owner)/\(repository)/releases/latest"
    }

    public var releasesPageURL: String {
        "https://github.com/\(owner)/\(repository)/releases/latest"
    }

    public var repositoryURL: String {
        "https://github.com/\(owner)/\(repository)"
    }

    /// Имя ассета релиза для версии тега (без `v`).
    public func assetName(forVersion version: String) -> String {
        assetNameTemplate.replacingOccurrences(of: "{version}", with: version)
    }

    public var packagePath: String {
        "\(workingDirectory)/update.pkg"
    }

    /// Версия установленного приложения читается из его `Info.plist`.
    public var installedAppInfoPlistPath: String {
        "\(installedAppPath)/Contents/Info.plist"
    }
}

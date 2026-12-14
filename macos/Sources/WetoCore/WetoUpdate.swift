import Foundation
import UpdateKitCore

/// Весь weto-специфичный клей механизма обновления: адреса, пути, имя сервиса.
/// Пакет `UpdateKit` не знает об этих значениях ничего — они приходят сюда.
public enum WetoUpdate {

    public static let configuration = UpdateFeedConfiguration(
        owner: "squaretus",
        repository: "weto",
        appDisplayName: "Weto",
        assetSuffix: ".pkg",
        // Имя строится из версии тега: ровно так же его называет релизный workflow.
        assetNameTemplate: "Weto-{version}.pkg",
        // Открытый ключ подписи релизов (Ed25519, base64 сырых 32 байт). Должен совпадать
        // с `shared/release/signing-public-key.txt` — это проверяет тест.
        releaseSigningPublicKey: "XMZJPDhC8V8d2h8aSPuLwUYRDpi5Ij8MozlT3hszEmg=",
        machServiceName: "com.weto.helper",
        installedAppPath: "/Applications/Weto.app",
        // Пути используются только DEBUG-сборкой демона: релизный проверяет клиента
        // по закреплённому cdhash.
        clientExecutablePaths: ["/Applications/Weto.app/Contents/MacOS/WetoMenuBar"],
        debugClientExecutableSuffixes: [
            "/.build/debug/WetoMenuBar",
            "/.build/release/WetoMenuBar",
            "/.build/app/Weto.app/Contents/MacOS/WetoMenuBar",
        ],
        workingDirectory: "/var/db/weto/updates",
        // Файл root 0600 в `/var/db/weto` (root 0700): пишет postinstall и демон.
        clientPinPath: "/var/db/weto/client-cdhash",
        // Правило «администратор» для права регистрирует postinstall.
        uninstallRightName: "com.weto.helper.uninstall",
        logFilePath: "/Library/Logs/weto-helper.log",
        daemonPlistPath: "/Library/LaunchDaemons/com.weto.helper.plist",
        daemonBinaryPath: "/Library/PrivilegedHelperTools/com.weto.helper",
        logSubsystem: "com.weto.helper",
        defaultsSuite: Constants.userDefaultsSuite,
        // Рабочий каталог демона лежит внутри /var/db/weto: без родителя
        // после удаления остаётся пустой каталог под root. Журнал демона и его прежний
        // файл ротации (`.1`) в receipt пакета не входят — без этого остались бы под root.
        additionalUninstallPaths: [
            "/var/db/weto",
            "/Library/Logs/weto-helper.log",
            "/Library/Logs/weto-helper.log.1",
        ],
        packageIdentifier: "com.weto.pkg"
    )
}

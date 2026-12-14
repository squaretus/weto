import Foundation

/// Проверка адресов, по которым демон под root пойдёт качать ассеты релиза.
///
/// Адрес приходит из сети (ответ GitHub API), поэтому подставлять его в загрузчик
/// без проверки нельзя: подменённый ответ увёл бы установку на чужой файл.
/// Первый запрос — только `https://github.com/<владелец>/<репозиторий>/releases/download/…`;
/// хосты доставки GitHub допустимы лишь как цель перенаправления.
public enum ReleasePackageURL {

    public static let allowedHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    /// Адрес ассета, с которого начинается скачивание.
    public static func isTrusted(_ string: String, owner: String, repository: String) -> Bool {
        guard let url = URL(string: string),
              url.scheme == "https",
              url.host == "github.com",
              url.user == nil, url.password == nil,
              url.port == nil
        else { return false }

        let prefix = "/\(owner)/\(repository)/releases/download/"
        let path = url.path
        guard path.hasPrefix(prefix), path.count > prefix.count else { return false }

        // `..` вывел бы из каталога релизов своего репозитория на чужой.
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains { $0 == "." || $0 == ".." }
    }

    /// Куда GitHub вправе перенаправить скачивание ассета.
    public static func isTrustedRedirect(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host else { return false }
        return allowedHosts.contains(host) && url.user == nil && url.password == nil
    }
}

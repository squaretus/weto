import XCTest
@testable import WetoCLI
import WetoCore
import WetoSystem

/// Обновление терминальной версии против подделки GitHub: сеть, распаковка
/// и замена бинарника — границы, разбор и решение — свои.
@MainActor
final class UpdateTests: XCTestCase {

    private var h: CLIHarness!
    private let binary = Data("новый weto".utf8)

    override func setUp() async throws {
        h = CLIHarness()
    }

    override func tearDown() async throws {
        h.tearDown()
    }

    private func sums(for archive: Data, version: String = "0.3.0") -> String {
        "\(CLIUpdate.sha256Hex(Data("чужое".utf8)))  Weto-\(version).pkg\n"
            + "\(CLIUpdate.sha256Hex(archive))  \(CLIUpdate.assetName(version: version))\n"
    }

    // MARK: - Разбор

    func test_the_asset_is_named_exactly() {
        XCTAssertEqual(CLIUpdate.assetName(version: "0.3.0", architecture: .arm64),
                       "weto-cli-0.3.0-macos-arm64.tar.gz")
        XCTAssertEqual(CLIUpdate.assetName(version: "0.3.0", architecture: .x86_64),
                       "weto-cli-0.3.0-macos-x86_64.tar.gz")
        XCTAssertEqual(CLIUpdate.assetName(version: "0.3.0"),
                       CLIUpdate.assetName(version: "0.3.0", architecture: .current),
                       "по умолчанию — архитектура этой сборки")
        XCTAssertEqual(CLIUpdate.latestReleaseURL.absoluteString,
                       "https://api.github.com/repos/squaretus/weto/releases/latest")
    }

    func test_sha256_is_lowercase_hex() {
        XCTAssertEqual(CLIUpdate.sha256Hex(Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    /// Только https и только релизы своего репозитория на github.com; имя файла в конце — то, что просят.
    func test_only_links_to_our_release_assets_are_trusted() {
        let base = "https://github.com/squaretus/weto/releases/download/v0.3.0"
        XCTAssertTrue(CLIUpdate.isTrustedAssetURL("\(base)/x.tar.gz", file: "x.tar.gz"))
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("\(base)/y.tar.gz", file: "x.tar.gz"), "чужое имя файла")
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("\(base)/x.tar.gz?f=x.tar.gz", file: "x.tar.gz"), "запрос")
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("https://objects.githubusercontent.com/x", file: "x"),
                       "хосты доставки — только цель перенаправления")
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("http://github.com/squaretus/weto/releases/download/v1/x", file: "x"))
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("https://github.com/evil/weto/releases/download/v1/x", file: "x"))
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("https://evil.example/x.tar.gz", file: "x.tar.gz"))
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("https://github.com.evil.example/x.tar.gz", file: "x.tar.gz"))
        XCTAssertFalse(CLIUpdate.isTrustedAssetURL("https://github.com@evil.example/squaretus/weto/releases/download/v1/x", file: "x"))
    }

    /// Скачивание идёт только за перенаправлением на хосты доставки GitHub — тем же правилом,
    /// что у демона приложения. Иначе исполняемый файл мог бы прийти с любого хоста из `Location`.
    func test_the_update_download_follows_redirects_only_to_github_delivery_hosts() {
        let policy = UpdateSource.redirectPolicy
        XCTAssertTrue(policy.allows(URL(string: "https://objects.githubusercontent.com/x")))
        XCTAssertTrue(policy.allows(URL(string: "https://release-assets.githubusercontent.com/x")))
        XCTAssertTrue(policy.allows(URL(string: "https://github.com/squaretus/weto/x")))
        XCTAssertFalse(policy.allows(URL(string: "https://evil.example/x")))
        XCTAssertFalse(policy.allows(URL(string: "http://objects.githubusercontent.com/x")), "только https")
        XCTAssertFalse(policy.allows(URL(string: "https://objects.githubusercontent.com.evil.example/x")))
        XCTAssertFalse(policy.allows(URL(string: "https://user@objects.githubusercontent.com/x")))
        XCTAssertFalse(policy.allows(nil))
    }

    /// Ключ по умолчанию — ключ релизов из конфигурации обновления.
    func test_the_default_key_is_the_release_key() {
        XCTAssertEqual(UpdateSource(fetcher: h.releases, currentVersion: "0.2.0").publicKey,
                       WetoUpdate.configuration.releaseSigningPublicKey)
    }

    /// Сравнение семантическое; сборка без версии сравнивать не берётся.
    func test_versions_compare_semantically_and_unknown_builds_refuse() {
        let release = CLIRelease(version: "0.10.0", assets: [
            CLIUpdate.assetName(version: "0.10.0"): "https://github.com/x", "SHA256SUMS": "https://github.com/y",
        ])
        XCTAssertEqual(try CLIUpdate.verdict(current: "0.9.0", release: release).get(),
                       .available(current: "0.9.0", release: release))
        XCTAssertEqual(try CLIUpdate.verdict(current: "0.10.0", release: release).get(), .upToDate(current: "0.10.0"))
        XCTAssertEqual(try CLIUpdate.verdict(current: "0.11.0", release: release).get(), .upToDate(current: "0.11.0"))
        for unknown in ["dev", "0.0.0"] {
            guard case .failure(.unknownBuildVersion) = CLIUpdate.verdict(current: unknown, release: release) else {
                return XCTFail(unknown)
            }
        }
    }

    // MARK: - update check

    func test_update_check_names_both_versions() {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        XCTAssertEqual(h.run("update check"), ExitCode.success)
        XCTAssertEqual(h.output.lines, ["установлена 0.2.0, доступна 0.3.0: sudo weto update"])

        // GitHub отвечает 403 на запрос без User-Agent.
        XCTAssertEqual(h.releases.requests.first?.headers["User-Agent"], "weto/0.2.0")
        XCTAssertTrue(h.replacer.replaced.isEmpty, "check ничего не ставит")
    }

    /// Последний релиз — одно приложение (1.15.0 без CLI): новее, но ставить нечего.
    func test_a_release_without_this_platform_is_not_an_update() {
        h.releases.publish(version: "1.15.0", archive: nil, sums: nil)
        XCTAssertEqual(h.run("update check"), ExitCode.success)
        XCTAssertEqual(h.output.lines, ["в последнем релизе 1.15.0 нет терминальной версии для этой системы"])

        XCTAssertEqual(h.run("update"), ExitCode.failure)
        XCTAssertEqual(h.output.errors.last,
                       "в релизе 1.15.0 нет файла \(CLIUpdate.assetName(version: "1.15.0")) — ничего не заменено")
        XCTAssertTrue(h.replacer.replaced.isEmpty)

        var watch = UpdateWatch(startedAt: h.now)
        XCTAssertEqual(watch.record(.success(.noBuildForPlatform(current: "0.2.0", version: "1.15.0")), at: h.now), [])
        XCTAssertNil(watch.available, "работающая охрана такой релиз доступным не считает")
    }

    func test_a_repository_without_releases_says_so() {
        h.releases.noReleases = true
        XCTAssertEqual(h.run("update check"), ExitCode.failure)
        XCTAssertEqual(h.output.errors, ["не удалось проверить обновления: релизов пока нет"])
    }

    func test_update_check_on_the_latest_version() {
        h.releases.publish(version: "0.2.0", archive: binary, sums: nil)
        XCTAssertEqual(h.run("update check"), ExitCode.success)
        XCTAssertEqual(h.output.lines, ["установлена последняя версия 0.2.0"])
    }

    func test_update_check_of_an_unknown_build_goes_nowhere() {
        h.version = "dev"
        XCTAssertEqual(h.run("update check"), ExitCode.failure)
        XCTAssertEqual(h.output.errors, ["версия этой сборки неизвестна — сравнивать не с чем"])
        XCTAssertTrue(h.releases.requests.isEmpty)
    }

    func test_update_check_without_network_fails() {
        XCTAssertEqual(h.run("update check"), ExitCode.failure)
        XCTAssertTrue(h.output.errors.last?.hasPrefix("не удалось проверить обновления: ") ?? false)
    }

    // MARK: - update install

    func test_update_replaces_the_binary_and_restarts_a_running_service() {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        h.launchctl.answers["print"] = (0, "state = running\npid = 4100")

        XCTAssertEqual(h.run("update"), ExitCode.success)
        XCTAssertEqual(h.replacer.replaced.map(\.path), ["/usr/local/bin/weto"])
        XCTAssertEqual(h.replacer.replaced.first?.contents, binary)
        XCTAssertEqual(h.output.lines, ["обновлено: 0.2.0 → 0.3.0", "сервис перезапущен: com.weto.cli"])
        XCTAssertEqual(h.launchctl.calls.last, ["kickstart", "-k", "gui/501/com.weto.cli"])
    }

    func test_root_update_restarts_the_system_daemon() {
        h.isRoot = true
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        h.launchctl.answers["print"] = (0, "state = running\npid = 4100")

        XCTAssertEqual(h.run("update install"), ExitCode.success)
        XCTAssertEqual(h.launchctl.calls.last, ["kickstart", "-k", "system/com.weto.cli"])
    }

    /// `sudo weto update` у пользовательской установки: LaunchDaemon нет, перезапускается
    /// LaunchAgent того, кто позвал sudo.
    func test_sudo_update_restarts_the_callers_agent_when_there_is_no_daemon() {
        h.isRoot = true
        h.sudoUID = 501
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        h.launchctl.answers["print"] = (113, "Could not find service")

        XCTAssertEqual(h.run("update"), ExitCode.success)
        XCTAssertEqual(h.launchctl.calls, [["print", "system/com.weto.cli"], ["print", "gui/501/com.weto.cli"]])
        XCTAssertEqual(h.output.lines, ["обновлено: 0.2.0 → 0.3.0"])
    }

    func test_update_without_a_service_only_replaces_the_binary() {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        XCTAssertEqual(h.run("update install"), ExitCode.success)
        XCTAssertEqual(h.output.lines, ["обновлено: 0.2.0 → 0.3.0"])
        XCTAssertFalse(h.launchctl.calls.contains { $0.first == "kickstart" })
    }

    func test_update_on_the_latest_version_replaces_nothing() {
        h.releases.publish(version: "0.2.0", archive: binary, sums: sums(for: binary, version: "0.2.0"))
        XCTAssertEqual(h.run("update"), ExitCode.success)
        XCTAssertEqual(h.output.lines, ["установлена последняя версия 0.2.0"])
        XCTAssertTrue(h.replacer.replaced.isEmpty)
    }

    func test_update_without_write_access_asks_for_sudo() {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        h.replacer.writable = false
        XCTAssertEqual(h.run("update"), ExitCode.failure)
        XCTAssertEqual(h.output.errors, ["нужны права: sudo weto update"])
        XCTAssertTrue(h.replacer.replaced.isEmpty)
    }

    private static let name = CLIUpdate.assetName(version: "0.3.0")
    private static let signaturePrefix = "Обновление не прошло проверку подписи: "

    /// Нет подписи, подпись не та, сумма не сошлась, ассета нет — отказ, ничего не заменено,
    /// и от root, и от пользователя.
    func test_every_integrity_failure_replaces_nothing() {
        typealias Case = (archive: Data?, sums: String?, signature: FakeReleaseServer.Signature,
                          host: String, error: String)
        let cases: [Case] = [
            (binary, sums(for: Data("другое".utf8)), .valid, "github.com",
             Self.signaturePrefix + "контрольная сумма \(Self.name) не совпала — ничего не заменено"),
            (binary, nil, .valid, "github.com",
             Self.signaturePrefix + "релиз не подписан — ничего не заменено"),
            (binary, sums(for: binary), .missing, "github.com",
             Self.signaturePrefix + "релиз не подписан — ничего не заменено"),
            (binary, sums(for: binary), .otherKey, "github.com",
             Self.signaturePrefix + "подпись не совпала — ничего не заменено"),
            (binary, sums(for: binary), .ofOtherSums, "github.com",
             Self.signaturePrefix + "подпись не совпала — ничего не заменено"),
            (binary, "\(CLIUpdate.sha256Hex(binary))  weto-cli-0.3.0-linux-x86_64.tar.gz\n", .valid, "github.com",
             Self.signaturePrefix + "файла \(Self.name) нет в списке контрольных сумм — ничего не заменено"),
            (nil, sums(for: binary), .valid, "github.com",
             "в релизе 0.3.0 нет файла \(Self.name) — ничего не заменено"),
            (binary, sums(for: binary), .valid, "evil.example",
             "ссылка на \(Self.name) ведёт не на GitHub — ничего не заменено"),
        ]
        for asRoot in [false, true] {
            for (index, item) in cases.enumerated() {
                let harness = CLIHarness()
                defer { harness.tearDown() }
                harness.isRoot = asRoot
                harness.releases.publish(version: "0.3.0", archive: item.archive, sums: item.sums,
                                         signature: item.signature, assetHost: item.host)
                XCTAssertEqual(harness.run("update"), ExitCode.failure, "случай \(index), root \(asRoot)")
                XCTAssertEqual(harness.output.errors, [item.error], "случай \(index), root \(asRoot)")
                XCTAssertTrue(harness.replacer.replaced.isEmpty, "случай \(index), root \(asRoot)")
                XCTAssertTrue(harness.output.lines.isEmpty, "случай \(index), root \(asRoot)")
            }
        }
    }

    /// Подпись проверяется до того, как скачан архив: неподписанное тянуть незачем.
    func test_the_archive_is_not_downloaded_before_the_signature_is_checked() {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary), signature: .otherKey)
        XCTAssertEqual(h.run("update"), ExitCode.failure)
        XCTAssertFalse(h.releases.requests.contains { $0.url.hasSuffix(Self.name) }, "архив скачан")
    }

    /// Подписанный список старого релиза не годится для нового: имя ассета строится из версии тега.
    func test_a_signed_asset_of_another_version_is_not_accepted() {
        let signed = "\(CLIUpdate.sha256Hex(binary))  \(CLIUpdate.assetName(version: "0.2.5"))\n"
        h.releases.publish(version: "0.3.0", archive: binary, sums: signed)
        XCTAssertEqual(h.run("update"), ExitCode.failure)
        XCTAssertEqual(h.output.errors, [
            Self.signaturePrefix + "файла \(Self.name) нет в списке контрольных сумм — ничего не заменено",
        ])
        XCTAssertTrue(h.replacer.replaced.isEmpty)
    }

    /// Ключ не читается как Ed25519 — ни одна проверка не проходит.
    func test_a_broken_release_key_accepts_nothing() async {
        h.releases.publish(version: "0.3.0", archive: binary, sums: sums(for: binary))
        let source = UpdateSource(fetcher: h.releases, currentVersion: "0.2.0", publicKey: "не ключ")
        let base = "https://github.com/squaretus/weto/releases/download/v0.3.0"
        let release = CLIRelease(version: "0.3.0", assets: [
            Self.name: "\(base)/\(Self.name)",
            "SHA256SUMS": "\(base)/SHA256SUMS",
            "SHA256SUMS.sig": "\(base)/SHA256SUMS.sig",
        ])

        let result = await source.fetchExecutable(of: release, unpacker: PassthroughUnpacker())

        XCTAssertEqual(result, .failure(.signature(.badSignature)))
    }

    // MARK: - Границы на настоящем диске

    /// Замена — запись рядом и переименование: права `0755` даже под umask root.
    func test_the_replacer_swaps_the_file_atomically_with_0755() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("weto-replace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("weto").path
        try Data("старый".utf8).write(to: URL(fileURLWithPath: path))

        let previous = umask(0o077)
        defer { umask(previous) }
        let replacer = FileExecutableReplacer()
        XCTAssertTrue(replacer.canReplace(path))
        XCTAssertNoThrow(try replacer.replace(path, with: binary).get())

        XCTAssertEqual(FileManager.default.contents(atPath: path), binary)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".weto.new").path))
        XCTAssertFalse(replacer.canReplace("/usr/bin/weto"), "в системный каталог без root не пишут")
    }

    /// Временный файл — всегда новый: чужой `.weto.new` (в том числе ссылка) убирается,
    /// а запись не идёт по ссылке в чужой файл. Каталог бинарника под root может быть чьим угодно.
    func test_the_replacer_never_writes_through_a_planted_staging_file() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("weto-plant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("weto").path
        try Data("старый".utf8).write(to: URL(fileURLWithPath: path))
        let victim = directory.appendingPathComponent("victim")
        try Data("чужое".utf8).write(to: victim)
        let staged = directory.appendingPathComponent(".weto.new").path

        XCTAssertEqual(symlink(victim.path, staged), 0)
        XCTAssertNoThrow(try FileExecutableReplacer().replace(path, with: binary).get())
        XCTAssertEqual(FileManager.default.contents(atPath: victim.path), Data("чужое".utf8), "запись ушла по ссылке")
        XCTAssertEqual(FileManager.default.contents(atPath: path), binary)

        // Оборванная прошлая попытка: обычный файл на месте временного.
        try Data("обрывок".utf8).write(to: URL(fileURLWithPath: staged))
        XCTAssertNoThrow(try FileExecutableReplacer().replace(path, with: binary).get())
        XCTAssertEqual(FileManager.default.contents(atPath: path), binary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged))
    }

    /// В архиве обязан быть ровно один файл `weto`.
    func test_the_unpacker_takes_exactly_one_file() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("weto-tar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try binary.write(to: directory.appendingPathComponent("weto"))
        try Data("лишнее".utf8).write(to: directory.appendingPathComponent("extra"))

        func archive(_ files: [String]) throws -> Data {
            let out = directory.appendingPathComponent("a-\(files.count).tar.gz")
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-czf", out.path, "-C", directory.path] + files
            try tar.run()
            tar.waitUntilExit()
            return try Data(contentsOf: out)
        }

        XCTAssertEqual(try TarUnpacker().singleFile(named: "weto", inTarGz: archive(["weto"])).get(), binary)
        guard case .failure = TarUnpacker().singleFile(named: "weto", inTarGz: try archive(["weto", "extra"])) else {
            return XCTFail("архив с лишним файлом не годится")
        }
        guard case .failure = TarUnpacker().singleFile(named: "weto", inTarGz: Data("не архив".utf8)) else {
            return XCTFail("не архив — не годится")
        }

        try Data().write(to: directory.appendingPathComponent("weto"))
        XCTAssertEqual(TarUnpacker().singleFile(named: "weto", inTarGz: try archive(["weto"])),
                       .failure(BoundaryFailure("файл weto пустой")))
    }

    // MARK: - Работающая охрана

    /// Через минуту после старта, потом раз в сутки; о версии — одна строка на версию,
    /// об отказах подряд — не чаще раза в сутки.
    func test_the_running_guard_announces_each_version_once() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var watch = UpdateWatch(startedAt: start)
        XCTAssertFalse(watch.isDue(at: start.addingTimeInterval(59)))
        XCTAssertTrue(watch.isDue(at: start.addingTimeInterval(60)))

        let now = start.addingTimeInterval(60)
        watch.begin(at: now)
        XCTAssertFalse(watch.isDue(at: now.addingTimeInterval(3600)))
        XCTAssertTrue(watch.isDue(at: now.addingTimeInterval(24 * 3600)))

        let release = CLIRelease(version: "0.3.0", assets: [:])
        XCTAssertEqual(watch.record(.success(.available(current: "0.2.0", release: release)), at: now),
                       ["доступна версия 0.3.0: sudo weto update"])
        XCTAssertEqual(watch.available, "0.3.0")
        XCTAssertEqual(watch.record(.success(.available(current: "0.2.0", release: release)), at: now), [])

        XCTAssertEqual(watch.record(.failure(.network("offline")), at: now),
                       ["не удалось проверить обновления: offline"])
        XCTAssertEqual(watch.record(.failure(.network("offline")), at: now.addingTimeInterval(3600)), [])
        XCTAssertEqual(watch.record(.failure(.network("offline")), at: now.addingTimeInterval(24 * 3600)).count, 1)
        XCTAssertEqual(watch.available, "0.3.0", "отказ сети не отменяет найденную версию")

        XCTAssertEqual(watch.record(.success(.upToDate(current: "0.3.0")), at: now), [])
        XCTAssertNil(watch.available)
    }
}

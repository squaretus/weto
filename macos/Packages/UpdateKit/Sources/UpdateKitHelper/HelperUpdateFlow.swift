import Foundation
import UpdateKitCore
import UpdateKitSignature

/// Порядок действий демона: перепроверить релиз → проверить подпись → ответить клиенту →
/// скачать → сверить сумму → поставить → запомнить провал. Проверка релиза, сеть,
/// скачивание и установка приходят границами: настоящие ходят в сеть и запускают
/// installer, тестовые — нет. Подпись и суммы проверяются настоящим кодом.
///
/// Любой провал проверки — не ставить ничего: пакет под root без подписи релиза
/// не доверен, откуда бы он ни пришёл.
public struct HelperUpdateFlow: Sendable {

    public typealias ReleaseChecking =
        @Sendable (String, @escaping @Sendable (Result<UpdateInfo, Error>) -> Void) -> Void
    /// Небольшой служебный ассет целиком в памяти (`SHA256SUMS` и подпись).
    public typealias Fetching =
        @Sendable (String, @escaping @Sendable (Result<Data, Error>) -> Void) -> Void
    public typealias Downloading = @Sendable (
        String,
        @escaping @Sendable (Double) -> Void,
        @escaping @Sendable (Result<String, Error>) -> Void
    ) -> Void
    public typealias Installing = @Sendable (String) throws -> Void
    /// Закрепление cdhash установленного приложения (`ClientPin.pinInstalledApp`).
    public typealias Pinning = @Sendable () throws -> Void
    public typealias Logging = @Sendable (String) -> Void

    private let configuration: UpdateFeedConfiguration
    private let state: HelperInstallState
    private let checkRelease: ReleaseChecking
    private let fetch: Fetching
    private let download: Downloading
    private let install: Installing
    private let pinInstalledApp: Pinning
    private let log: Logging

    public init(
        configuration: UpdateFeedConfiguration,
        state: HelperInstallState,
        checkRelease: @escaping ReleaseChecking,
        fetch: @escaping Fetching,
        download: @escaping Downloading,
        install: @escaping Installing,
        pinInstalledApp: @escaping Pinning = {},
        log: @escaping Logging = { _ in }
    ) {
        self.configuration = configuration
        self.state = state
        self.checkRelease = checkRelease
        self.fetch = fetch
        self.download = download
        self.install = install
        self.pinInstalledApp = pinInstalledApp
        self.log = log
    }

    public func start(
        currentVersion: String?,
        reply: @escaping @Sendable (String?) -> Void
    ) {
        guard state.begin() else {
            reply("Установка уже идёт")
            return
        }

        // Подставлять «0.0.0» нельзя: тогда любой релиз оказывается новее
        // и демон под root ставит пакет на пустом основании.
        guard let currentVersion else {
            refuse("Не удалось прочитать версию установленного приложения", reply)
            return
        }

        checkRelease(currentVersion) { result in
            switch result {
            case .failure(let error):
                refuse(error.localizedDescription, reply)

            case .success(let info):
                guard info.isNewer else {
                    refuse("Обновления нет: установлена \(info.currentVersion)", reply)
                    return
                }
                guard !info.downloadURL.isEmpty else {
                    refuse("В релизе нет файла \(configuration.assetSuffix)", reply)
                    return
                }
                verifyRelease(info, reply: reply)
            }
        }
    }

    /// Отказ до ответа клиенту: тот видит его сразу, в ответе на `performUpdate`.
    private func refuse(_ text: String, _ reply: @Sendable (String?) -> Void) {
        log(text)
        state.finish(failure: nil)
        reply(text)
    }

    // MARK: - Подпись

    /// Имя ассета строится из версии тега, а не берётся из ответа: иначе старый
    /// подписанный ассет выдавался бы за новый.
    private func verifyRelease(_ info: UpdateInfo, reply: @escaping @Sendable (String?) -> Void) {
        let asset = configuration.assetName(forVersion: info.latestVersion)

        guard !info.checksumsURL.isEmpty, !info.signatureURL.isEmpty else {
            refuse(ReleaseVerificationFailure.notSigned.errorDescription ?? "", reply)
            return
        }

        fetchSmallAsset(info.checksumsURL) { sums in
            switch sums {
            case .failure(let failure): refuse(failure.text, reply)
            case .success(let sumsData):
                fetchSmallAsset(info.signatureURL) { signature in
                    switch signature {
                    case .failure(let failure): refuse(failure.text, reply)
                    case .success(let signatureData):
                        let verifier = ReleaseVerifier(publicKeyBase64: configuration.releaseSigningPublicKey)
                        switch verifier.expectedSHA256(
                            forAsset: asset, sums: sumsData, signature: signatureData
                        ) {
                        case .failure(let failure):
                            refuse(failure.errorDescription ?? "", reply)
                        case .success(let expected):
                            // Клиенту отвечаем сразу: скачивание и установка идут дальше сами,
                            // а установщик по ходу перезапустит и этот демон.
                            reply(nil)
                            downloadAndInstall(info, asset: asset, expectedSHA256: expected)
                        }
                    }
                }
            }
        }
    }

    private func fetchSmallAsset(
        _ url: String,
        completion: @escaping @Sendable (Result<Data, FetchFailure>) -> Void
    ) {
        fetch(url) { result in
            switch result {
            case .success(let data):
                completion(.success(data))
            case .failure(let error):
                completion(.failure(FetchFailure(
                    "Не удалось скачать контрольные суммы: \(error.localizedDescription)"
                )))
            }
        }
    }

    // MARK: - Скачивание и установка

    private func downloadAndInstall(_ info: UpdateInfo, asset: String, expectedSHA256: String) {
        download(
            info.downloadURL,
            { fraction in state.report(fraction: fraction) },
            { result in
                switch result {
                case .failure(let error):
                    fail("Не удалось скачать пакет: \(error.localizedDescription)")

                case .success(let path):
                    do {
                        try ReleaseVerifier.verifyFile(
                            atPath: path, asset: asset, expectedSHA256: expectedSHA256
                        )
                    } catch let failure as ReleaseVerificationFailure {
                        // Непроверенный пакет под root не оставляем.
                        try? FileManager.default.removeItem(atPath: path)
                        fail(failure.errorDescription ?? "")
                        return
                    } catch {
                        try? FileManager.default.removeItem(atPath: path)
                        fail("Не удалось проверить пакет: \(error.localizedDescription)")
                        return
                    }

                    state.beginInstalling()
                    let installFailure: Error?
                    do {
                        try install(path)
                        installFailure = nil
                    } catch {
                        installFailure = error
                    }

                    // Закрепление при любом исходе установщика: скрипты пакета могли упасть
                    // уже после того, как payload лёг, и тогда закрепление осталось бы
                    // от прежнего приложения — демон отверг бы новое навсегда.
                    repin()

                    if let installFailure {
                        fail("Установка не удалась: \(installFailure.localizedDescription)")
                    } else {
                        state.finish(failure: nil)
                    }
                }
            }
        )
    }

    /// Сбой закрепления не подменяет исход установки: он только в журнале демона.
    private func repin() {
        do {
            try pinInstalledApp()
            log("cdhash установленного приложения закреплён")
        } catch {
            log("cdhash приложения не закреплён: \(error.localizedDescription)")
        }
    }

    /// Провал после ответа клиенту: он узнаёт о нём опросом, а в журнал демона
    /// попадает здесь же.
    private func fail(_ text: String) {
        log(text)
        state.finish(failure: text)
    }
}

/// Причина, по которой служебный ассет не получен, — готовой строкой.
private struct FetchFailure: Error, Sendable {
    let text: String
    init(_ text: String) { self.text = text }
}

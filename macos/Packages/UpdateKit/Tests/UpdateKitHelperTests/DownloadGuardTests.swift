import Darwin
import XCTest
import UpdateKitCore
@testable import UpdateKitHelper

/// Что демон проверяет до первого байта из сети: куда ходить и где хранить скачанное.
/// Сам обмен по сети автотестом не проверяется — он ходит на github.com.
final class DownloadGuardTests: XCTestCase {

    private var root: String!
    private let me = getuid()
    private let trustedURL = "https://github.com/example/sample/releases/download/v1.0.0/Sample-1.0.0.pkg"

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "download-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(atPath: root!) }
    }

    private func configuration(parentMode: mode_t, updatesMode: mode_t? = nil) throws -> UpdateFeedConfiguration {
        let parent = root + "/sample"
        let updates = parent + "/updates"
        try FileManager.default.createDirectory(atPath: updates, withIntermediateDirectories: true)
        chmod(parent, parentMode)
        chmod(updates, updatesMode ?? 0o700)
        return .testing(
            installedAppPath: root + "/Sample.app",
            workingDirectory: updates,
            daemonPlistPath: root + "/x.plist",
            daemonBinaryPath: root + "/x"
        )
    }

    private func downloadResult(
        _ downloader: PackageDownloader, from url: String
    ) -> Result<String, Error> {
        let done = expectation(description: "ответ")
        var result: Result<String, Error>?
        downloader.download(from: url, onProgress: { _ in }) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return result!
    }

    // MARK: - Каталоги

    func test_wide_parent_directory_refuses_the_download() throws {
        let downloader = PackageDownloader(configuration: try configuration(parentMode: 0o755), trustedOwner: me)

        guard case .failure(let error) = downloadResult(downloader, from: trustedURL) else {
            return XCTFail("в каталог с широкими правами пакет класть нельзя")
        }
        XCTAssertTrue(error.localizedDescription.contains("шире 0700"), error.localizedDescription)
        XCTAssertTrue(error.localizedDescription.contains("/sample"), error.localizedDescription)
    }

    func test_wide_updates_directory_refuses_the_download() throws {
        let downloader = PackageDownloader(
            configuration: try configuration(parentMode: 0o700, updatesMode: 0o777), trustedOwner: me
        )

        guard case .failure(let error) = downloadResult(downloader, from: trustedURL) else {
            return XCTFail()
        }
        XCTAssertTrue(error.localizedDescription.contains("/updates"), error.localizedDescription)
    }

    func test_symlinked_updates_directory_refuses_the_download() throws {
        let config = try configuration(parentMode: 0o700)
        let elsewhere = root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        chmod(elsewhere, 0o700)
        try FileManager.default.removeItem(atPath: config.workingDirectory)
        try FileManager.default.createSymbolicLink(atPath: config.workingDirectory, withDestinationPath: elsewhere)

        guard case .failure(let error) = downloadResult(
            PackageDownloader(configuration: config, trustedOwner: me), from: trustedURL
        ) else { return XCTFail() }
        XCTAssertTrue(error.localizedDescription.contains("ссылк"), error.localizedDescription)
    }

    // MARK: - Адреса

    func test_foreign_url_is_refused_before_anything_else() throws {
        let downloader = PackageDownloader(configuration: try configuration(parentMode: 0o700), trustedOwner: me)

        for url in [
            "https://evil.example.com/Sample-1.0.0.pkg",
            "https://github.com/evil/sample/releases/download/v1/Sample-1.0.0.pkg",
            "https://objects.githubusercontent.com/x/Sample-1.0.0.pkg",
            "http://github.com/example/sample/releases/download/v1.0.0/Sample-1.0.0.pkg",
        ] {
            guard case .failure(let error) = downloadResult(downloader, from: url) else {
                return XCTFail("\(url) принят")
            }
            XCTAssertEqual(error as? HelperError, .invalidURL)
        }
    }

    func test_small_asset_fetcher_refuses_foreign_urls() {
        let fetcher = ReleaseAssetFetcher(configuration: .testing)

        for url in [
            "https://evil.example.com/SHA256SUMS",
            "https://github.com/evil/sample/releases/download/v1/SHA256SUMS",
            "http://github.com/example/sample/releases/download/v1/SHA256SUMS",
        ] {
            let done = expectation(description: url)
            var result: Result<Data, Error>?
            fetcher.fetch(url) { result = $0; done.fulfill() }
            wait(for: [done], timeout: 5)

            guard case .failure(let error) = result else { return XCTFail("\(url) принят") }
            XCTAssertEqual(error as? HelperError, .invalidURL)
        }
    }
}

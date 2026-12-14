import XCTest
@testable import UpdateKitCore

/// Адрес ассета приходит из сети, а качает по нему процесс с правами root.
/// Первый запрос — только в каталог релизов своего репозитория на github.com;
/// хосты доставки GitHub допустимы лишь как цель перенаправления.
final class ReleasePackageURLTests: XCTestCase {

    private func trusted(_ string: String) -> Bool {
        ReleasePackageURL.isTrusted(string, owner: "squaretus", repository: "weto")
    }

    func test_release_asset_of_the_own_repository_is_trusted() {
        XCTAssertTrue(trusted(
            "https://github.com/squaretus/weto/releases/download/v1.1.0/Weto-1.1.0.pkg"
        ))
        XCTAssertTrue(trusted(
            "https://github.com/squaretus/weto/releases/download/v1.1.0/SHA256SUMS.sig"
        ))
    }

    func test_any_other_path_on_github_is_rejected() {
        XCTAssertFalse(trusted("https://github.com/evil/repo/releases/download/v1.1.0/Weto-1.1.0.pkg"))
        XCTAssertFalse(trusted("https://github.com/squaretus/weto-fork/releases/download/v1/a.pkg"))
        XCTAssertFalse(trusted("https://github.com/squaretus/weto/raw/main/Weto-1.1.0.pkg"))
        XCTAssertFalse(trusted("https://github.com/squaretus/weto/releases/download"))
    }

    func test_path_traversal_out_of_the_release_directory_is_rejected() {
        XCTAssertFalse(trusted(
            "https://github.com/squaretus/weto/releases/download/../../../evil/repo/a.pkg"
        ))
    }

    func test_delivery_hosts_are_not_valid_first_urls() {
        XCTAssertFalse(trusted(
            "https://objects.githubusercontent.com/github-production-release-asset/1/Weto-1.1.0.pkg"
        ))
    }

    func test_delivery_hosts_are_valid_redirect_targets() {
        XCTAssertTrue(ReleasePackageURL.isTrustedRedirect(
            URL(string: "https://objects.githubusercontent.com/github-production-release-asset/1/a")!
        ))
        XCTAssertTrue(ReleasePackageURL.isTrustedRedirect(
            URL(string: "https://release-assets.githubusercontent.com/x")!
        ))
        XCTAssertTrue(ReleasePackageURL.isTrustedRedirect(URL(string: "https://github.com/x")!))
    }

    func test_plain_http_is_rejected_everywhere() {
        XCTAssertFalse(trusted(
            "http://github.com/squaretus/weto/releases/download/v1.1.0/Weto-1.1.0.pkg"
        ))
        XCTAssertFalse(ReleasePackageURL.isTrustedRedirect(
            URL(string: "http://objects.githubusercontent.com/x")!
        ))
    }

    func test_foreign_host_is_rejected() {
        XCTAssertFalse(trusted("https://evil.example.com/squaretus/weto/releases/download/v1/a.pkg"))
        XCTAssertFalse(trusted("https://github.com.evil.example.com/squaretus/weto/releases/download/v1/a"))
        XCTAssertFalse(ReleasePackageURL.isTrustedRedirect(URL(string: "https://evil.example.com/x")!))
    }

    func test_credentials_and_odd_ports_are_rejected() {
        XCTAssertFalse(trusted(
            "https://user:pass@github.com/squaretus/weto/releases/download/v1/a.pkg"
        ))
        XCTAssertFalse(trusted(
            "https://github.com:8443/squaretus/weto/releases/download/v1/a.pkg"
        ))
    }

    func test_garbage_is_rejected() {
        XCTAssertFalse(trusted(""))
        XCTAssertFalse(trusted("не адрес"))
        XCTAssertFalse(trusted("file:///tmp/weto.pkg"))
    }
}

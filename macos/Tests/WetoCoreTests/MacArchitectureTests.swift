import XCTest
@testable import WetoCore

/// Имя пакета обновления зависит от архитектуры сборки. Для Apple Silicon оно обязано
/// остаться прежним, а для Intel — сортироваться после него: уже выпущенные версии
/// (1.21.x) берут из релиза первый ассет с суффиксом `.pkg`, а GitHub отдаёт ассеты
/// по имени. Intel-пакет, вставший первым, был бы скачан и поставлен на Apple Silicon.
final class MacArchitectureTests: XCTestCase {

    func test_arm64_package_keeps_the_name_old_releases_look_for() {
        XCTAssertEqual(WetoUpdate.assetNameTemplate(for: .arm64), "Weto-{version}.pkg")
    }

    func test_intel_package_has_its_own_name() {
        XCTAssertEqual(WetoUpdate.assetNameTemplate(for: .x86_64), "Weto-Intel-{version}.pkg")
    }

    /// Инвариант совместимости: при любом порядке сортировки Intel-ассет идёт после arm64.
    func test_intel_package_sorts_after_the_arm64_one_in_every_order() {
        for version in ["1.22.0", "1.9.0", "10.0.0", "2.0.0-rc.1", "0.0.1"] {
            let arm = WetoUpdate.assetNameTemplate(for: .arm64).replacingOccurrences(of: "{version}", with: version)
            let intel = WetoUpdate.assetNameTemplate(for: .x86_64).replacingOccurrences(of: "{version}", with: version)

            XCTAssertTrue(Array(arm.utf8).lexicographicallyPrecedes(Array(intel.utf8)), "побайтово: \(arm) / \(intel)")
            XCTAssertEqual(arm.caseInsensitiveCompare(intel), .orderedAscending, "без учёта регистра")
            XCTAssertEqual(arm.localizedCaseInsensitiveCompare(intel), .orderedAscending, "в локали")
            XCTAssertEqual(
                arm.compare(intel, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                            locale: Locale(identifier: "en_US")),
                .orderedAscending, "в локали, игнорирующей пунктуацию")
        }
    }

    /// Имя `Weto-<версия>-x86_64.pkg` сортировалось бы раньше (`-` меньше `.`):
    /// это и есть причина выбора имени, поэтому она закреплена тестом.
    func test_a_name_with_the_architecture_after_the_version_would_break_old_clients() {
        let arm = "Weto-1.22.0.pkg"
        let rejected = "Weto-1.22.0-x86_64.pkg"
        XCTAssertTrue(Array(rejected.utf8).lexicographicallyPrecedes(Array(arm.utf8)))
    }

    func test_the_configuration_uses_the_template_of_the_current_architecture() {
        XCTAssertEqual(WetoUpdate.configuration.assetNameTemplate,
                       WetoUpdate.assetNameTemplate(for: MacArchitecture.current))
    }

    func test_current_architecture_matches_the_build() {
        #if arch(x86_64)
        XCTAssertEqual(MacArchitecture.current, .x86_64)
        #else
        XCTAssertEqual(MacArchitecture.current, .arm64)
        #endif
    }

    /// Строки совпадают с именами в `uname -m` и в именах архивов терминальной версии.
    func test_raw_values_are_the_uname_names() {
        XCTAssertEqual(MacArchitecture.arm64.rawValue, "arm64")
        XCTAssertEqual(MacArchitecture.x86_64.rawValue, "x86_64")
    }
}

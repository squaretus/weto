import XCTest
@testable import UpdateKitCore

/// Разбор `SHA256SUMS` в формате `sha256sum`: «сумма, два пробела, имя, перевод строки».
final class ChecksumListTests: XCTestCase {

    private let one = String(repeating: "1", count: 64)
    private let two = String(repeating: "2", count: 64)

    private func list(_ text: String) -> ChecksumList {
        ChecksumList(Data(text.utf8))
    }

    func test_finds_the_sum_by_the_exact_name() {
        let sums = list("\(one)  Sample-1.0.0.pkg\n\(two)  sample-cli-1.0.0.tar.gz\n")

        XCTAssertEqual(sums.sha256(forAsset: "Sample-1.0.0.pkg"), one)
        XCTAssertEqual(sums.sha256(forAsset: "sample-cli-1.0.0.tar.gz"), two)
    }

    func test_a_name_that_is_only_a_prefix_or_a_suffix_does_not_match() {
        let sums = list("\(one)  Sample-1.0.0.pkg.sig\n\(two)  old-Sample-1.0.0.pkg\n")

        XCTAssertNil(sums.sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_a_name_with_a_path_does_not_match_the_bare_name() {
        XCTAssertNil(list("\(one)  ./Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
        XCTAssertNil(list("\(one)  dir/Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_binary_mode_marker_is_accepted() {
        XCTAssertEqual(list("\(one) *Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"), one)
    }

    /// Строка — ровно формат `sha256sum`: сумма, пробел, пробел или `*`, имя.
    /// Один пробел форматом не является, и такая строка не принимается.
    func test_a_single_space_between_sum_and_name_is_not_accepted() {
        XCTAssertNil(list("\(one) Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_extra_spaces_do_not_leave_a_matching_name() {
        // Третий пробел — часть имени: « Sample-1.0.0.pkg» не равно «Sample-1.0.0.pkg».
        XCTAssertNil(list("\(one)   Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_a_tab_instead_of_the_space_is_not_accepted() {
        XCTAssertNil(list("\(one)\t Sample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
        XCTAssertNil(list("\(one) \tSample-1.0.0.pkg\n").sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_a_line_with_nothing_after_the_marker_is_not_accepted() {
        XCTAssertNil(list("\(one)  \n").sha256(forAsset: ""))
        XCTAssertNil(list("\(one) *\n").sha256(forAsset: ""))
    }

    func test_sum_is_lowercased() {
        let upper = String(repeating: "AB", count: 32)
        let sums = list("\(upper)  Sample-1.0.0.pkg\n")

        XCTAssertEqual(sums.sha256(forAsset: "Sample-1.0.0.pkg"), String(repeating: "ab", count: 32))
    }

    func test_malformed_lines_are_ignored() {
        let sums = list("""
        короткая  Sample-1.0.0.pkg
        \(String(repeating: "z", count: 64))  Sample-1.0.0.pkg
        без_имени
        \(two)  other.pkg
        """)

        XCTAssertNil(sums.sha256(forAsset: "Sample-1.0.0.pkg"))
        XCTAssertEqual(sums.sha256(forAsset: "other.pkg"), two)
    }

    /// Две разные суммы под одним именем — список неоднозначен, и верить ни одной нельзя.
    func test_conflicting_duplicates_give_no_answer() {
        let sums = list("\(one)  Sample-1.0.0.pkg\n\(two)  Sample-1.0.0.pkg\n")

        XCTAssertNil(sums.sha256(forAsset: "Sample-1.0.0.pkg"))
    }

    func test_repeated_identical_line_is_harmless() {
        let sums = list("\(one)  Sample-1.0.0.pkg\n\(one)  Sample-1.0.0.pkg\n")

        XCTAssertEqual(sums.sha256(forAsset: "Sample-1.0.0.pkg"), one)
    }

    func test_empty_and_non_utf8_input_give_an_empty_list() {
        XCTAssertNil(ChecksumList(Data()).sha256(forAsset: "x"))
        XCTAssertNil(ChecksumList(Data([0xff, 0xfe, 0x00])).sha256(forAsset: "x"))
    }
}

final class ReleaseVerificationFailureTests: XCTestCase {

    /// Тексты общие для всех платформ, правятся только вместе.
    func test_texts_are_the_agreed_ones() {
        let prefix = "Обновление не прошло проверку подписи: "

        XCTAssertEqual(ReleaseVerificationFailure.notSigned.errorDescription, prefix + "релиз не подписан")
        XCTAssertEqual(ReleaseVerificationFailure.badSignature.errorDescription, prefix + "подпись не совпала")
        XCTAssertEqual(
            ReleaseVerificationFailure.assetNotListed("Weto-1.0.0.pkg").errorDescription,
            prefix + "файла Weto-1.0.0.pkg нет в списке контрольных сумм"
        )
        XCTAssertEqual(
            ReleaseVerificationFailure.checksumMismatch("Weto-1.0.0.pkg").errorDescription,
            prefix + "контрольная сумма Weto-1.0.0.pkg не совпала"
        )
    }
}

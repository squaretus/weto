import CryptoKit
import XCTest
import UpdateKitCore
@testable import UpdateKitSignature

/// Подпись релиза: Ed25519 поверх точных байтов `SHA256SUMS`, а уже суммы удостоверяют ассеты.
final class ReleaseVerifierTests: XCTestCase {

    private let key = Curve25519.Signing.PrivateKey()

    private var verifier: ReleaseVerifier {
        ReleaseVerifier(publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString())
    }

    private let sum = String(repeating: "a", count: 64)

    private func signedSums(
        _ text: String? = nil,
        with signer: Curve25519.Signing.PrivateKey? = nil
    ) throws -> (sums: Data, signature: Data) {
        let sums = Data((text ?? "\(sum)  Sample-1.0.0.pkg\n").utf8)
        return (sums, try (signer ?? key).signature(for: sums))
    }

    func test_valid_signature_gives_the_sum_of_the_asset() throws {
        let signed = try signedSums()

        let result = verifier.expectedSHA256(
            forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: signed.signature
        )

        XCTAssertEqual(try result.get(), sum)
    }

    func test_missing_sums_or_signature_means_not_signed() throws {
        let signed = try signedSums()

        XCTAssertEqual(
            verifier.expectedSHA256(forAsset: "Sample-1.0.0.pkg", sums: nil, signature: signed.signature),
            .failure(.notSigned)
        )
        XCTAssertEqual(
            verifier.expectedSHA256(forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: nil),
            .failure(.notSigned)
        )
    }

    func test_signature_by_another_key_is_rejected() throws {
        let signed = try signedSums(with: Curve25519.Signing.PrivateKey())

        XCTAssertEqual(
            verifier.expectedSHA256(forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: signed.signature),
            .failure(.badSignature)
        )
    }

    func test_changed_sums_are_rejected_even_when_the_asset_is_still_listed() throws {
        let signed = try signedSums()
        let forged = Data("\(String(repeating: "b", count: 64))  Sample-1.0.0.pkg\n".utf8)

        XCTAssertEqual(
            verifier.expectedSHA256(forAsset: "Sample-1.0.0.pkg", sums: forged, signature: signed.signature),
            .failure(.badSignature)
        )
    }

    /// Подписанный список валиден, но нужного имени в нём нет: старый подписанный
    /// ассет не выдаётся за новый.
    func test_signed_list_without_the_asset_is_rejected() throws {
        let signed = try signedSums()

        XCTAssertEqual(
            verifier.expectedSHA256(forAsset: "Sample-1.1.0.pkg", sums: signed.sums, signature: signed.signature),
            .failure(.assetNotListed("Sample-1.1.0.pkg"))
        )
    }

    func test_signature_of_the_wrong_length_is_a_bad_signature() throws {
        let signed = try signedSums()

        for bad in [Data(), signed.signature.dropLast(), signed.signature + [0]] {
            XCTAssertEqual(
                verifier.expectedSHA256(forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: Data(bad)),
                .failure(.badSignature)
            )
        }
    }

    /// Ключ, не читающийся как 32 байта, не должен превращаться в «подпись верна».
    func test_unreadable_public_key_rejects_everything() throws {
        let signed = try signedSums()

        for bad in ["", "не base64", Data(repeating: 1, count: 31).base64EncodedString()] {
            XCTAssertEqual(
                ReleaseVerifier(publicKeyBase64: bad).expectedSHA256(
                    forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: signed.signature
                ),
                .failure(.badSignature)
            )
        }
    }

    func test_key_with_surrounding_whitespace_is_accepted() throws {
        let signed = try signedSums()
        let padded = " \(key.publicKey.rawRepresentation.base64EncodedString())\n"

        XCTAssertEqual(
            try ReleaseVerifier(publicKeyBase64: padded).expectedSHA256(
                forAsset: "Sample-1.0.0.pkg", sums: signed.sums, signature: signed.signature
            ).get(),
            sum
        )
    }

    // MARK: - Файл

    private func temporaryFile(_ bytes: Data) throws -> String {
        let path = NSTemporaryDirectory() + "verifier-\(UUID().uuidString)"
        try bytes.write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    func test_sha256_of_a_file_matches_the_known_value() throws {
        let path = try temporaryFile(Data("abc".utf8))

        XCTAssertEqual(
            try ReleaseVerifier.sha256Hex(ofFileAt: path),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func test_sha256_of_a_file_larger_than_one_read_chunk() throws {
        let bytes = Data(repeating: 0x5a, count: 3 * 1024 * 1024 + 17)
        let path = try temporaryFile(bytes)

        XCTAssertEqual(
            try ReleaseVerifier.sha256Hex(ofFileAt: path),
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        )
    }

    func test_file_with_the_listed_sum_passes() throws {
        let path = try temporaryFile(Data("abc".utf8))

        XCTAssertNoThrow(try ReleaseVerifier.verifyFile(
            atPath: path,
            asset: "Sample-1.0.0.pkg",
            expectedSHA256: "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
        ))
    }

    func test_file_with_another_sum_is_rejected() throws {
        let path = try temporaryFile(Data("abd".utf8))

        XCTAssertThrowsError(try ReleaseVerifier.verifyFile(
            atPath: path,
            asset: "Sample-1.0.0.pkg",
            expectedSHA256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )) { error in
            XCTAssertEqual(error as? ReleaseVerificationFailure, .checksumMismatch("Sample-1.0.0.pkg"))
        }
    }

    func test_missing_file_is_an_error_not_a_pass() {
        XCTAssertThrowsError(try ReleaseVerifier.verifyFile(
            atPath: "/nonexistent/\(UUID().uuidString)",
            asset: "Sample-1.0.0.pkg",
            expectedSHA256: sum
        ))
    }
}

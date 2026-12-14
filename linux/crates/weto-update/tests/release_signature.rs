//! Подпись релиза: голден-фикстура `shared/fixtures/release-signature.json`
//! и ключ релизов из `shared/release/signing-public-key.txt`.
//!
//! Тот же файл прогоняют раннеры macOS: подпись и поиск ассета обязаны
//! вести себя одинаково на всех платформах.

use std::path::PathBuf;

use serde::Deserialize;
use weto_update::signature::{
    decode_base64, linux_archive_name, release_public_key, verified_checksum, windows_setup_name,
    SignatureFailure, RELEASE_PUBLIC_KEY,
};
use weto_update::version::Version;

fn shared(relative: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../shared")
        .join(relative)
}

/// Ключ в коде совпадает с файлом, который читает CI при проверке подписи.
#[test]
fn the_release_key_in_code_is_the_key_of_the_shared_file() {
    let text = std::fs::read_to_string(shared("release/signing-public-key.txt")).unwrap();

    assert_eq!(RELEASE_PUBLIC_KEY, text.trim());
    assert_eq!(release_public_key().len(), 32);
}

#[test]
fn every_fixture_case_matches_the_verification() {
    let text = std::fs::read_to_string(shared("fixtures/release-signature.json")).unwrap();
    let suite: Suite = serde_json::from_str(&text).expect("фикстура не разбирается");
    assert!(!suite.cases.is_empty(), "фикстура пуста");

    let sums = decode_base64(&suite.sums).unwrap();
    let signature = decode_base64(&suite.signature).unwrap();

    for case in &suite.cases {
        let key = decode_base64(match case.key.as_str() {
            "test" => &suite.test_public_key,
            "other" => &suite.other_public_key,
            other => panic!("неизвестный ключ «{other}»"),
        })
        .unwrap();
        let (mut sums, mut signature) = (
            case.sums
                .as_deref()
                .map_or_else(|| sums.clone(), |own| decode_base64(own).unwrap()),
            case.signature
                .as_deref()
                .map_or_else(|| signature.clone(), |own| decode_base64(own).unwrap()),
        );
        match case.tamper.as_deref() {
            None => {}
            Some("flipFirstByteOfSums") => sums[0] ^= 0xff,
            Some("flipFirstByteOfSignature") => signature[0] ^= 0xff,
            Some("emptySignature") => signature.clear(),
            Some(other) => panic!("неизвестная порча «{other}»"),
        }

        let outcome = verified_checksum(&key, &sums, &signature, &case.asset);

        match (case.expect.kind.as_str(), outcome) {
            ("ok", Ok(sha256)) => {
                assert_eq!(
                    Some(&sha256),
                    case.expect.sha256.as_ref(),
                    "«{}»",
                    case.name
                )
            }
            ("assetMissing", Err(SignatureFailure::AssetMissing(name))) => {
                assert_eq!(name, case.asset, "«{}»", case.name)
            }
            ("badSignature", Err(SignatureFailure::BadSignature)) => {}
            (expected, got) => panic!("«{}»: ждали {expected}, получили {got:?}", case.name),
        }
    }
}

#[test]
fn refusals_speak_the_shared_words() {
    assert_eq!(
        SignatureFailure::Unsigned.text(),
        "Обновление не прошло проверку подписи: релиз не подписан"
    );
    assert_eq!(
        SignatureFailure::BadSignature.text(),
        "Обновление не прошло проверку подписи: подпись не совпала"
    );
    assert_eq!(
        SignatureFailure::AssetMissing("Weto-1.0.0.pkg".into()).text(),
        "Обновление не прошло проверку подписи: файла Weto-1.0.0.pkg нет в списке контрольных сумм"
    );
    assert_eq!(
        SignatureFailure::ChecksumMismatch("Weto-1.0.0.pkg".into()).text(),
        "Обновление не прошло проверку подписи: контрольная сумма Weto-1.0.0.pkg не совпала"
    );
}

/// Имя ассета строится из версии тега: старый подписанный файл не выдают за новый.
#[test]
fn asset_names_are_built_from_the_version() {
    let version = Version::parse("v1.2.3").unwrap();

    assert_eq!(
        linux_archive_name(&version, "aarch64"),
        "weto-1.2.3-aarch64-linux.tar.zst"
    );
    assert_eq!(
        windows_setup_name(&version, "x86_64"),
        "weto-1.2.3-x86_64-windows-setup.exe"
    );
}

/// Имя в списке сверяется целиком: `Weto-9.1.0.pkg.sig` и `xWeto-9.1.0.pkg` — не он.
#[test]
fn a_name_must_match_the_whole_line() {
    use weto_update::signature::checksum_for;
    let hash = "a".repeat(64);
    let sums = format!(
        "{hash}  Weto-9.1.0.pkg.sig\n{hash}  xWeto-9.1.0.pkg\n{} *bin.tar.gz\n",
        "b".repeat(64)
    );

    assert_eq!(checksum_for(&sums, "Weto-9.1.0.pkg"), None);
    assert_eq!(checksum_for(&sums, "bin.tar.gz"), Some("b".repeat(64)));
    assert_eq!(checksum_for("abc  name\n", "name"), None, "не sha256");
}

/// Формат `sha256sum` строго: один пробел — не строка; две разные суммы
/// одного имени — имени нет; повтор той же суммы — не конфликт.
#[test]
fn only_the_sha256sum_line_format_is_accepted() {
    use weto_update::signature::checksum_for;
    let (a, b) = ("a".repeat(64), "b".repeat(64));

    assert_eq!(checksum_for(&format!("{a} name\n"), "name"), None);
    assert_eq!(
        checksum_for(&format!("{a}  name\n"), "name"),
        Some(a.clone())
    );
    assert_eq!(
        checksum_for(&format!("{a} *name\n"), "name"),
        Some(a.clone())
    );
    assert_eq!(checksum_for(&format!("{a}   name\n"), "name"), None);
    assert_eq!(
        checksum_for(&format!("{a}  name\n{b}  name\n"), "name"),
        None
    );
    assert_eq!(
        checksum_for(&format!("{a}  name\n{a} *name\n"), "name"),
        Some(a)
    );
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Suite {
    test_public_key: String,
    other_public_key: String,
    sums: String,
    signature: String,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    key: String,
    tamper: Option<String>,
    asset: String,
    /// Свой список и своя подпись вместо общих.
    sums: Option<String>,
    signature: Option<String>,
    expect: Expect,
}

#[derive(Deserialize)]
struct Expect {
    kind: String,
    sha256: Option<String>,
}

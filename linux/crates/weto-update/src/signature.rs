//! Подпись релиза: Ed25519 поверх точных байтов `SHA256SUMS`.
//!
//! Контракт общий для всех платформ: релиз несёт `SHA256SUMS` (формат `sha256sum`)
//! и `SHA256SUMS.sig` — 64 сырых байта подписи. Обновление ставится, только если
//! подпись сходится с ключом релизов, а в списке есть ассет, имя которого
//! построено из версии тега, и сумма скачанного файла совпала. Любой провал —
//! не ставить ничего. Тексты отказов одинаковы везде.

use ring::digest;
use ring::signature::{UnparsedPublicKey, ED25519};

use crate::version::Version;

/// Открытый ключ релизов — base64 сырых 32 байт. Копия
/// `shared/release/signing-public-key.txt`; тест держит их равными.
pub const RELEASE_PUBLIC_KEY: &str = "XMZJPDhC8V8d2h8aSPuLwUYRDpi5Ij8MozlT3hszEmg=";

/// Имя файла сумм в релизе — как его печатает `sha256sum`.
pub const SUMS_ASSET: &str = "SHA256SUMS";

/// Имя подписи файла сумм.
pub const SIGNATURE_ASSET: &str = "SHA256SUMS.sig";

/// Чем кончилась проверка подписи. `Display` — причина, `text` — фраза целиком.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SignatureFailure {
    /// Нет `SHA256SUMS` или `SHA256SUMS.sig`.
    Unsigned,
    BadSignature,
    AssetMissing(String),
    ChecksumMismatch(String),
}

impl std::fmt::Display for SignatureFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SignatureFailure::Unsigned => write!(f, "релиз не подписан"),
            SignatureFailure::BadSignature => write!(f, "подпись не совпала"),
            SignatureFailure::AssetMissing(name) => {
                write!(f, "файла {name} нет в списке контрольных сумм")
            }
            SignatureFailure::ChecksumMismatch(name) => {
                write!(f, "контрольная сумма {name} не совпала")
            }
        }
    }
}

impl SignatureFailure {
    /// «Обновление не прошло проверку подписи: <причина>» — то, что видит пользователь.
    pub fn text(&self) -> String {
        format!("Обновление не прошло проверку подписи: {self}")
    }
}

/// Имя архива приложения Linux. Архитектура — `x86_64` или `aarch64`.
pub fn linux_archive_name(version: &Version, arch: &str) -> String {
    format!("weto-{version}-{arch}-linux.tar.zst")
}

/// Имя установщика Windows.
pub fn windows_setup_name(version: &Version, arch: &str) -> String {
    format!("weto-{version}-{arch}-windows-setup.exe")
}

/// Ключ релизов в сырых байтах.
pub fn release_public_key() -> Vec<u8> {
    decode_base64(RELEASE_PUBLIC_KEY).expect("ключ релизов в коде — не base64")
}

/// Подпись `signature` поверх `sums` сходится с ключом.
pub fn verify_signature(
    public_key: &[u8],
    sums: &[u8],
    signature: &[u8],
) -> Result<(), SignatureFailure> {
    UnparsedPublicKey::new(&ED25519, public_key)
        .verify(sums, signature)
        .map_err(|_| SignatureFailure::BadSignature)
}

/// Сумма ассета из `SHA256SUMS`. Строка — ровно формат `sha256sum`: 64 hex,
/// пробел, затем пробел (текстовый режим) или `*` (двоичный), затем имя; остальное
/// не строка. Имя сверяется целиком. Если у имени две разные суммы, его нет:
/// выбирать между ними нечем, и это тот же отказ, что и «ассета нет».
pub fn checksum_for(sums: &str, name: &str) -> Option<String> {
    let mut found: Option<String> = None;
    for line in sums.lines() {
        let Some(hash) = line.get(..64) else { continue };
        let Some(file) = line.get(65..) else { continue };
        if !hash.chars().all(|c| c.is_ascii_hexdigit()) || line.as_bytes()[64] != b' ' {
            continue;
        }
        let Some(file) = file.strip_prefix(' ').or_else(|| file.strip_prefix('*')) else {
            continue;
        };
        if file != name {
            continue;
        }
        let hash = hash.to_ascii_lowercase();
        match &found {
            Some(other) if *other != hash => return None,
            _ => found = Some(hash),
        }
    }
    found
}

/// Подпись сошлась и ассет назван в подписанном списке: возвращает его сумму.
pub fn verified_checksum(
    public_key: &[u8],
    sums: &[u8],
    signature: &[u8],
    name: &str,
) -> Result<String, SignatureFailure> {
    verify_signature(public_key, sums, signature)?;
    checksum_for(&String::from_utf8_lossy(sums), name)
        .ok_or_else(|| SignatureFailure::AssetMissing(name.to_string()))
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex(digest::digest(&digest::SHA256, bytes).as_ref())
}

/// Сумма файла: читается потоком, архив не держится в памяти целиком.
pub fn sha256_file_hex(path: &std::path::Path) -> std::io::Result<String> {
    use std::io::Read;
    let mut file = std::fs::File::open(path)?;
    let mut context = digest::Context::new(&digest::SHA256);
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        context.update(&buffer[..read]);
    }
    Ok(hex(context.finish().as_ref()))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// base64 со стандартным алфавитом и добивкой `=`. Свой разбор — потому что
/// единственное, что читается так, это ключ в семь десятков байт и фикстура.
pub fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let text = text.trim().as_bytes();
    if text.len() % 4 != 0 {
        return None;
    }
    let value = |c: u8| -> Option<u32> {
        match c {
            b'A'..=b'Z' => Some((c - b'A') as u32),
            b'a'..=b'z' => Some((c - b'a') as u32 + 26),
            b'0'..=b'9' => Some((c - b'0') as u32 + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    for (index, chunk) in text.chunks(4).enumerate() {
        let last = (index + 1) * 4 == text.len();
        let padding = chunk.iter().rev().take_while(|c| **c == b'=').count();
        if padding > 2 || (padding > 0 && !last) {
            return None;
        }
        let mut accumulator = 0u32;
        for c in &chunk[..4 - padding] {
            accumulator = accumulator << 6 | value(*c)?;
        }
        accumulator <<= 6 * padding as u32;
        let bytes = accumulator.to_be_bytes();
        out.extend_from_slice(&bytes[1..4 - padding]);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_decodes_with_and_without_padding_and_rejects_garbage() {
        assert_eq!(decode_base64("aGVsbG8=").unwrap(), b"hello");
        assert_eq!(decode_base64("aGVsbA==").unwrap(), b"hell");
        assert_eq!(decode_base64("aGVs").unwrap(), b"hel");
        assert_eq!(decode_base64("").unwrap(), b"");
        assert_eq!(decode_base64("aGVs$G8="), None);
        assert_eq!(decode_base64("aGV"), None);
        assert_eq!(decode_base64("a=Vs"), None);
    }

    #[test]
    fn sha256_of_a_known_string() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }
}

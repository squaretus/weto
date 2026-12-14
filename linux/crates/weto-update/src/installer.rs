//! Скачивание, проверка и установка обновления.
//!
//! Порядок: проверить адрес → скачать → распаковать рядом → переставить
//! симлинк. Адрес проверяется до всякого запроса — он приходит из сети,
//! и подставить туда чужой хост первым делом попробует подменивший ответ.

use std::io::Read;
use std::path::Path;
#[cfg(target_os = "linux")]
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
#[cfg(target_os = "linux")]
use std::sync::Arc;
use std::time::Duration;

#[cfg(target_os = "linux")]
use crate::layout::{staging_dir, Layout};
#[cfg(target_os = "linux")]
use crate::signature::{linux_archive_name, release_public_key};
use crate::signature::{
    sha256_file_hex, verified_checksum, SignatureFailure, SIGNATURE_ASSET, SUMS_ASSET,
};
#[cfg(target_os = "linux")]
use crate::version::Version;

/// Фаза установки. Незнакомый код на macOS читается как «идёт установка»,
/// а не как «простой»; здесь фаза своя и типизирована, но правило то же:
/// молчание не выдаётся за успех.
#[derive(Debug, Clone, PartialEq)]
pub enum Phase {
    Idle,
    Downloading { fraction: f32 },
    Unpacking,
    Restarting,
    Failed(String),
}

#[derive(Debug, thiserror::Error)]
pub enum InstallError {
    #[error("недоверенный источник: {0}")]
    UntrustedHost(String),
    #[error("скачивание не удалось: {0}")]
    Download(String),
    #[error("распаковка не удалась: {0}")]
    Unpack(String),
    #[error("не переключить версию: {0}")]
    Activate(String),
    /// Подпись релиза не сошлась или её нет: текст общий для всех платформ.
    #[error("{}", .0.text())]
    Signature(SignatureFailure),
}

/// Имя ассета в адресе — последний сегмент пути, и оно обязано быть ровно
/// тем, что построено из версии тега: иначе старый подписанный ассет
/// выдавался бы за новый.
pub fn names_the_asset(url: &str, name: &str) -> bool {
    url.rsplit_once('/').is_some_and(|(_, last)| last == name)
}

/// Потолок файлов подписи: `SHA256SUMS` — килобайты, а поток мусора — не наш релиз.
const SIGNATURE_FILE_LIMIT: u64 = 1024 * 1024;

/// Ожидаемая сумма ассета — только по подписанному `SHA256SUMS` того же релиза.
///
/// `SHA256SUMS` и `SHA256SUMS.sig` лежат рядом с ассетом, на тех же доверенных
/// хостах. Нет любого из них — релиз не подписан; подпись не сошлась с ключом
/// или имени нет в списке — отказ. Вызывается до загрузки самого ассета.
pub fn signed_checksum(
    asset_url: &str,
    asset_name: &str,
    public_key: &[u8],
) -> Result<String, InstallError> {
    let (directory, _) = asset_url
        .rsplit_once('/')
        .ok_or_else(|| InstallError::UntrustedHost(asset_url.to_string()))?;
    let fetch = |file: &str| {
        fetch_small(&format!("{directory}/{file}"))
            .map_err(InstallError::Download)?
            .ok_or(InstallError::Signature(SignatureFailure::Unsigned))
    };
    let sums = fetch(SUMS_ASSET)?;
    let signature = fetch(SIGNATURE_ASSET)?;
    verified_checksum(public_key, &sums, &signature, asset_name).map_err(InstallError::Signature)
}

/// Сумма скачанного файла совпала с подписанной. Не совпала — файл удаляет вызывающий.
pub fn verify_downloaded(file: &Path, name: &str, expected: &str) -> Result<(), InstallError> {
    let actual = sha256_file_hex(file).map_err(|e| InstallError::Download(e.to_string()))?;
    if actual == expected {
        Ok(())
    } else {
        Err(InstallError::Signature(SignatureFailure::ChecksumMismatch(
            name.to_string(),
        )))
    }
}

/// Небольшой файл целиком. `None` — сервер ответил 404: файла в релизе нет.
fn fetch_small(url: &str) -> Result<Option<Vec<u8>>, String> {
    let response = match download_agent().get(url).call() {
        Ok(response) => response,
        Err(ureq::Error::Status(404, _)) => return Ok(None),
        Err(error) => return Err(error.to_string()),
    };
    let mut body = Vec::new();
    response
        .into_reader()
        .take(SIGNATURE_FILE_LIMIT)
        .read_to_end(&mut body)
        .map_err(|e| e.to_string())?;
    Ok(Some(body))
}

/// Хосты доставки релизов GitHub. Список тот же, что в `ReleasePackageURL`
/// на macOS, и расходиться они не имеют права: `release-assets.githubusercontent.com` —
/// это то, куда GitHub редиректит скачивание, и без него не работает загрузка вовсе.
pub const ALLOWED_HOSTS: [&str; 3] = [
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
];

/// Проверка адреса, по которому пойдёт загрузка.
///
/// Адрес приходит из сети (ответ GitHub API), поэтому подставлять его
/// в загрузчик без проверки нельзя: подменённый ответ увёл бы установку
/// на чужой файл. Пускаем только https, только хосты доставки релизов GitHub
/// и только ожидаемое расширение — как на macOS.
///
/// Хост сверяется целиком, а не префиксом строки: `https://github.com@evil.com/`
/// начинается не с чужого хоста, но ведёт именно на него. Запрос и фрагмент
/// не пускаются вовсе: ожидаемое окончание в них (`…/x.sh?f=weto.tar.zst`)
/// выдавало бы чужой файл за свой, а у адреса ассета релиза их не бывает.
pub fn is_trusted_url(url: &str, expected_suffix: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    let (authority, path) = match rest.split_once('/') {
        Some((authority, path)) => (authority, path),
        None => return false,
    };

    ALLOWED_HOSTS.contains(&authority)
        && !path.contains(['?', '#'])
        && path.ends_with(expected_suffix)
}

#[cfg(target_os = "linux")]
pub struct Installer {
    layout: Layout,
    cache_dir: PathBuf,
    progress: Arc<AtomicU64>,
    /// Ключ, которым проверяется подпись релиза. У приложения он один — ключ
    /// релизов; подменяется только в тестах.
    release_key: Vec<u8>,
    any_host: bool,
}

#[cfg(target_os = "linux")]
impl Installer {
    pub fn new(layout: Layout, cache_dir: PathBuf) -> Installer {
        Installer {
            layout,
            cache_dir,
            progress: Arc::new(AtomicU64::new(0)),
            release_key: release_public_key(),
            any_host: false,
        }
    }

    /// Только для тестов: сервер тестов — localhost и подписывает своим ключом.
    /// У приложения этого пути нет — оно доверяет хостам GitHub и ключу релизов.
    pub fn trusting_any_host_with_key_for_tests(mut self, key: Vec<u8>) -> Installer {
        self.release_key = key;
        self.any_host = true;
        self
    }

    /// Доля скачанного в тысячных. Честная только на загрузке: распаковка
    /// у нас быстрая, а притворяться, что мы знаем её ход, незачем.
    pub fn progress(&self) -> f32 {
        self.progress.load(Ordering::Relaxed) as f32 / 1000.0
    }

    pub fn install(&self, version: &Version, archive_url: &str) -> Result<(), InstallError> {
        let name = linux_archive_name(version, std::env::consts::ARCH);
        let trusted = self.any_host || is_trusted_url(archive_url, ".tar.zst");
        if !trusted || !names_the_asset(archive_url, &name) {
            return Err(InstallError::UntrustedHost(archive_url.to_string()));
        }

        // Каталог загрузки закрыт от чужих глаз: между скачиванием и распаковкой
        // файл не должен быть доступен на запись никому, кроме нас.
        std::fs::create_dir_all(&self.cache_dir)
            .map_err(|e| InstallError::Download(e.to_string()))?;
        harden(&self.cache_dir);

        let archive = self.cache_dir.join(format!("weto-{version}.tar.zst"));
        let result = self.run(version, archive_url, &name, &archive);

        // Скачанное не остаётся на диске ни при успехе, ни при провале.
        let _ = std::fs::remove_file(&archive);
        result
    }

    fn run(
        &self,
        version: &Version,
        archive_url: &str,
        name: &str,
        archive: &Path,
    ) -> Result<(), InstallError> {
        self.progress.store(0, Ordering::Relaxed);
        // Подпись — до загрузки: у неподписанного релиза архив не качается вовсе.
        let expected = signed_checksum(archive_url, name, &self.release_key)?;
        download(archive_url, archive, Some(&self.progress))
            .map_err(|e| InstallError::Download(e.to_string()))?;
        verify_downloaded(archive, name, &expected)?;

        let target = self.layout.install_dir(version);
        let staging = staging_dir(&target);
        let _ = std::fs::remove_dir_all(&staging);
        std::fs::create_dir_all(&staging).map_err(|e| InstallError::Unpack(e.to_string()))?;

        unpack(archive, &staging).map_err(|e| InstallError::Unpack(e.to_string()))?;

        // Архив разворачивается в каталог weto-<version>/ — поднимаем его
        // содержимое на уровень версии.
        let inner = staging.join(format!("weto-{version}"));
        let source = if inner.is_dir() {
            inner
        } else {
            staging.clone()
        };

        let _ = std::fs::remove_dir_all(&target);
        std::fs::rename(&source, &target).map_err(|e| InstallError::Unpack(e.to_string()))?;
        let _ = std::fs::remove_dir_all(&staging);

        self.layout
            .activate(version)
            .map_err(|e| InstallError::Activate(e.to_string()))?;
        let _ = self.layout.prune(1);

        Ok(())
    }
}

#[cfg(target_os = "linux")]
fn harden(directory: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700));
}

/// Сколько ждать соединения с сервером загрузки.
pub const DOWNLOAD_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

/// Сколько ждать очередной порции байтов. Предел — на молчание, а не на всю
/// загрузку: архив весит мегабайты, и общий предел обрывал бы честную загрузку
/// на медленном канале. А без предела вовсе повисшее соединение держало бы
/// установку «Загрузка…» навсегда, и повторить её было бы нечем.
pub const DOWNLOAD_READ_TIMEOUT: Duration = Duration::from_secs(60);

fn download_agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(DOWNLOAD_CONNECT_TIMEOUT)
        .timeout_read(DOWNLOAD_READ_TIMEOUT)
        .build()
}

/// Скачивает файл по уже проверенному адресу. `progress` — доля скачанного
/// в тысячных. Общая для архива Linux и установщика Windows.
pub fn download(url: &str, into: &Path, progress: Option<&AtomicU64>) -> std::io::Result<()> {
    download_with(&download_agent(), url, into, progress)
}

fn download_with(
    agent: &ureq::Agent,
    url: &str,
    into: &Path,
    progress: Option<&AtomicU64>,
) -> std::io::Result<()> {
    let response = agent
        .get(url)
        .call()
        .map_err(|e| std::io::Error::other(e.to_string()))?;

    let total: u64 = response
        .header("Content-Length")
        .and_then(|value| value.parse().ok())
        .unwrap_or(0);

    let mut reader = response.into_reader();
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    // На Windows права наследуются от каталога профиля, закрытого
    // от других пользователей; здесь — явно, только владельцу.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(into)?;

    let mut buffer = [0u8; 64 * 1024];
    let mut written: u64 = 0;
    loop {
        let read = reader.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        std::io::Write::write_all(&mut file, &buffer[..read])?;
        written += read as u64;

        if let (Some(progress), true) = (progress, total > 0) {
            progress.store(written * 1000 / total, Ordering::Relaxed);
        }
    }
    if let Some(progress) = progress {
        progress.store(1000, Ordering::Relaxed);
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn unpack(archive: &Path, into: &Path) -> std::io::Result<()> {
    let file = std::fs::File::open(archive)?;
    let decoder = zstd::Decoder::new(file)?;
    tar::Archive::new(decoder).unpack(into)
}

#[cfg(target_os = "linux")]
impl crate::updates::UpdateInstalling for Installer {
    fn install(&self, version: &Version, url: &str) -> Result<(), String> {
        Installer::install(self, version, url).map_err(|error| error.to_string())
    }

    fn progress(&self) -> f32 {
        Installer::progress(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    /// Сервер отдаёт заголовки с длиной архива и замолкает посреди тела:
    /// так выглядит соединение, повисшее на середине загрузки.
    fn serve_headers_then_silence() -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let mut held = Vec::new();
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).map(|n| n > 0).unwrap_or(false) {
                    if line.trim().is_empty() {
                        break;
                    }
                    line.clear();
                }
                let mut stream = stream;
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\nzst");
                held.push(stream);
            }
        });
        format!("http://127.0.0.1:{port}/weto.tar.zst")
    }

    /// Загрузка, у которой канал замолчал, кончается отказом, а не висит:
    /// иначе окно обновления оставалось бы «Загрузка…» навсегда.
    #[test]
    fn a_download_that_stops_receiving_bytes_fails() {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_millis(300))
            .timeout_read(Duration::from_millis(300))
            .build();
        let url = serve_headers_then_silence();
        let tmp = std::env::temp_dir().join(format!("weto-download-{}", std::process::id()));

        let (done, answer) = std::sync::mpsc::channel();
        let into = tmp.clone();
        std::thread::spawn(move || {
            let _ = done.send(download_with(&agent, &url, &into, None).is_err());
        });
        let failed = answer
            .recv_timeout(Duration::from_secs(10))
            .expect("загрузка повисла на замолчавшем сервере");
        let _ = std::fs::remove_file(&tmp);

        assert!(failed, "оборванная загрузка выдана за успех");
    }

    /// Предел у продукта — на соединение и на молчание, а не на всю загрузку.
    #[test]
    fn the_download_agent_bounds_silence_not_the_whole_transfer() {
        assert_eq!(DOWNLOAD_CONNECT_TIMEOUT, Duration::from_secs(30));
        assert_eq!(DOWNLOAD_READ_TIMEOUT, Duration::from_secs(60));
    }
}

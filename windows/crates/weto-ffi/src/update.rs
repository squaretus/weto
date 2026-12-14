//! Обновление Windows-версии: установщик и модель экрана для C#.
//!
//! Механизм — общий с Linux (`weto_update::updates::Updates`): проверка
//! по расписанию, отсрочки, пропуск версии, автоустановка. Своё здесь только
//! то, чем ставится найденное, — установщик Inno Setup из того же релиза
//! (`weto-{версия}-{arch}-windows-setup.exe`), — и модель баннера, окна
//! и плитки подвала: тексты и правила показа приходят из `weto_update`,
//! C# их только рисует.

use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use weto_update::dialog::{release_page, UpdateDialogModel};
use weto_update::installer::{
    download, is_trusted_url, names_the_asset, signed_checksum, verify_downloaded,
};
use weto_update::policy::RemindInterval;
use weto_update::progress::{UpdatePhase, UpdateProgress};
use weto_update::signature::{release_public_key, windows_setup_name};
use weto_update::strings::UpdateStrings;
use weto_update::updates::{footer_hint, footer_shows_update, Progress, UpdateInstalling, Updates};
use weto_update::version::Version;

/// Репозиторий релизов — тот же, что у macOS и Linux.
pub const REPOSITORY: &str = "squaretus/weto";

/// Страница релизов — ручной путь, когда своей страницы у находки нет.
pub const RELEASES_URL: &str = "https://github.com/squaretus/weto/releases";

/// Имя приложения в текстах обновления.
pub const APP_NAME: &str = "Weto";

/// Ключи тихой установки Inno Setup: без окон и вопросов, без перезагрузки;
/// `/CLOSEAPPLICATIONS` — страховка, если Weto не успел выйти сам.
pub const SILENT_ARGUMENTS: [&str; 4] = [
    "/VERYSILENT",
    "/SUPPRESSMSGBOXES",
    "/NORESTART",
    "/CLOSEAPPLICATIONS",
];

/// Версия приходит из окружения сборки (`windows/scripts/build.sh`), как у Linux.
pub fn current_version() -> Version {
    option_env!("WETO_VERSION")
        .and_then(Version::parse)
        .unwrap_or(Version {
            major: 0,
            minor: 0,
            patch: 0,
        })
}

/// Конец имени установщика под архитектуру: `x86_64` или `aarch64`,
/// как у архивов Linux.
pub fn asset_suffix(arch: &str) -> String {
    format!("-{arch}-windows-setup.exe")
}

/// Запуск скачанного установщика — граница системы, подменяется в тестах.
/// Аргументы — сам установщик и файл его журнала.
pub type Launch =
    Box<dyn Fn(&std::path::Path, &std::path::Path) -> std::io::Result<()> + Send + Sync>;

/// Можно ли сейчас выйти ради установки. `true` — нельзя: цели на паузе
/// или запуск запрещён, и штатный выход отпустил бы их на всё время установки.
pub type Hold = Box<dyn Fn() -> bool + Send + Sync>;

/// Как часто переспрашивать охрану, пока установка ждёт конца паузы.
pub const HOLD_POLL: Duration = Duration::from_secs(1);

/// Установщик найденной версии: скачать `setup.exe` и запустить его тихо.
///
/// «Установлено» здесь значит «установщик запущен»: заменить файлы
/// работающего приложения он может только после его выхода. Приложение,
/// увидев `Progress::Installed`, выходит штатно (стоящие цели продолжаются),
/// установщик дожидается освобождения мьютекса экземпляра, ставит новую
/// версию и поднимает её сам.
pub struct SetupInstaller {
    cache_dir: PathBuf,
    arch: String,
    progress: Arc<AtomicU64>,
    launch: Launch,
    hold: Hold,
    hold_poll: Duration,
    /// Ключ проверки подписи релиза; подменяется только в тестах.
    release_key: Vec<u8>,
    any_host: bool,
}

impl SetupInstaller {
    /// `hold` — охрана держит цели (пауза, запрет запуска): установщик тогда
    /// скачивается, но запускается только после конца паузы. На Linux этого
    /// не нужно — перезапуск подменяет образ процесса, и пауза его переживает;
    /// здесь же установка начинается со штатного выхода, а он продолжает цели.
    pub fn new(cache_dir: PathBuf, arch: &str, hold: Hold) -> SetupInstaller {
        SetupInstaller::with_launch(cache_dir, arch, Box::new(launch_silently))
            .holding(hold, HOLD_POLL)
    }

    pub fn with_launch(cache_dir: PathBuf, arch: &str, launch: Launch) -> SetupInstaller {
        SetupInstaller {
            cache_dir,
            arch: arch.to_string(),
            progress: Arc::new(AtomicU64::new(0)),
            launch,
            hold: Box::new(|| false),
            hold_poll: HOLD_POLL,
            release_key: release_public_key(),
            any_host: false,
        }
    }

    /// Только для тестов: сервер тестов — localhost и подписывает своим ключом.
    pub fn trusting_any_host_with_key_for_tests(mut self, key: Vec<u8>) -> SetupInstaller {
        self.release_key = key;
        self.any_host = true;
        self
    }

    pub fn holding(mut self, hold: Hold, poll: Duration) -> SetupInstaller {
        self.hold = hold;
        self.hold_poll = poll;
        self
    }

    /// Ждёт конца паузы. Окно в это время показывает фазу установки:
    /// загрузка позади, а выход и замена файлов — ещё впереди.
    fn wait_while_held(&self) {
        while (self.hold)() {
            std::thread::sleep(self.hold_poll);
        }
    }

    /// Запуск скачанного установщика — после конца паузы.
    fn launch_when_free(&self, setup: &std::path::Path) -> Result<(), String> {
        self.wait_while_held();
        (self.launch)(setup, &self.cache_dir.join("setup.log"))
            .map_err(|e| format!("установщик не запустился: {e}"))
    }
}

impl UpdateInstalling for SetupInstaller {
    fn install(&self, version: &Version, url: &str) -> Result<(), String> {
        // Адрес пришёл из сети: только https, хосты доставки GitHub и свой
        // установщик — до всякого запроса, как у архива Linux. Строже архива:
        // установщик запускается сам, поэтому и только ассет релиза своего
        // репозитория (`browser_download_url` всегда такой), а не любого
        // репозитория на github.com. Имя — ровно то, что строится из версии:
        // старый подписанный установщик за новый не выдать.
        let name = windows_setup_name(version, &self.arch);
        let release_asset = format!("https://github.com/{REPOSITORY}/releases/download/");
        let trusted = self.any_host
            || (url.starts_with(&release_asset) && is_trusted_url(url, &asset_suffix(&self.arch)));
        if !trusted || !names_the_asset(url, &name) {
            return Err(format!("недоверенный источник: {url}"));
        }
        std::fs::create_dir_all(&self.cache_dir)
            .map_err(|e| format!("скачивание не удалось: {e}"))?;
        let setup = self.cache_dir.join(format!("weto-{version}-setup.exe"));
        self.progress.store(0, Ordering::Relaxed);
        // Подпись — до загрузки, а сумма — до запуска: установщик исполняется
        // сразу, и непроверенный файл запускать нельзя.
        let expected = signed_checksum(url, &name, &self.release_key).map_err(|e| e.to_string())?;
        if let Err(error) = download(url, &setup, Some(&self.progress)) {
            let _ = std::fs::remove_file(&setup);
            return Err(format!("скачивание не удалось: {error}"));
        }
        if let Err(error) = verify_downloaded(&setup, &name, &expected) {
            let _ = std::fs::remove_file(&setup);
            return Err(error.to_string());
        }
        // Файл остаётся в кэше: установщик ещё работает с него, когда
        // приложения уже нет. Следующая загрузка перезапишет его.
        self.launch_when_free(&setup)
    }

    fn progress(&self) -> f32 {
        self.progress.load(Ordering::Relaxed) as f32 / 1000.0
    }
}

/// Журнал установщика (`/LOG=`) — в кэше рядом с ним: приложения в момент
/// установки уже нет, и разобрать неудачу потом больше нечем.
fn launch_silently(setup: &std::path::Path, log: &std::path::Path) -> std::io::Result<()> {
    let mut command = std::process::Command::new(setup);
    command.args(SILENT_ARGUMENTS);
    command.arg(format!("/LOG={}", log.display()));
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // Установщик переживает приложение: своя группа, без консоли.
        const DETACHED_PROCESS: u32 = 0x0000_0008;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        command.creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP);
    }
    command.spawn().map(|_| ())
}

/// Пункт «Напомнить позже» в команде.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Remind {
    OneHour,
    ThreeHours,
    SixHours,
}

impl From<Remind> for RemindInterval {
    fn from(remind: Remind) -> RemindInterval {
        match remind {
            Remind::OneHour => RemindInterval::OneHour,
            Remind::ThreeHours => RemindInterval::ThreeHours,
            Remind::SixHours => RemindInterval::SixHours,
        }
    }
}

impl From<RemindInterval> for Remind {
    fn from(interval: RemindInterval) -> Remind {
        match interval {
            RemindInterval::OneHour => Remind::OneHour,
            RemindInterval::ThreeHours => Remind::ThreeHours,
            RemindInterval::SixHours => Remind::SixHours,
        }
    }
}

/// Всё, что интерфейс показывает об обновлении, одним видом.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateView {
    /// Баннер в попапе; `None` — сказать нечего.
    pub banner: Option<BannerView>,
    /// Окно обновления; `None` — находки нет, открытое окно закрывается.
    pub dialog: Option<UpdateDialogView>,
    /// Находка просит окно — открыть один раз (просьба забирается чтением).
    pub window_requested: bool,
    pub auto_install: bool,
    pub footer: FooterView,
    /// Установщик запущен: приложению пора выйти штатно.
    pub installed: bool,
    pub labels: UpdateLabels,
}

/// Порт ветки баннера `StatusPopupView`: текст фазы, тон Warning при отказе,
/// индикатор вместо «Подробнее», пока идёт работа.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BannerView {
    pub text: String,
    pub warning: bool,
    pub in_flight: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateDialogView {
    pub title: String,
    pub detail: String,
    pub fraction: Option<f64>,
    pub shows_progress: bool,
    pub shows_choice_buttons: bool,
    pub shows_release_page_button: bool,
    /// Проверенная страница релиза (https на github.com) или `None`.
    pub release_page: Option<String>,
}

/// Плитка «Проверить обновления» в подвале настроек — как `SettingsFooter`.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FooterView {
    /// Находка известна: нажатие покажет её, а не начнёт проверку.
    pub offers: bool,
    pub hint: String,
    /// Идут проверка или установка: плитка неактивна.
    pub busy: bool,
    /// Имя для диктора.
    pub label: String,
    /// «версия X» рядом с плиткой — версия моста, как у подвала Linux, а не номер
    /// сборки C#: тот обрезал бы суффикс вроде `-rc` и мог разойтись с версией,
    /// которую сравнивает проверка обновлений.
    pub version: String,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateLabels {
    pub window_title: String,
    pub details: String,
    pub skip: String,
    pub remind_later: String,
    pub install: String,
    pub open_release_page: String,
    pub auto_install: String,
    pub remind: Vec<RemindOption>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RemindOption {
    pub interval: Remind,
    pub title: String,
}

pub fn update_view(updates: &Updates, window_requested: bool) -> UpdateView {
    let strings = UpdateStrings::new(APP_NAME);
    let pending = updates.pending();
    let progress = updates.update_progress();
    let state = updates.state();
    let offers = footer_shows_update(&state, pending.is_some());
    UpdateView {
        banner: pending
            .as_ref()
            .map(|info| banner(&strings, &progress, &info.latest_version)),
        dialog: pending.as_ref().map(|info| {
            let model = UpdateDialogModel::make(Some(info), &progress, &strings);
            UpdateDialogView {
                title: model.title,
                detail: model.detail,
                fraction: model.fraction,
                shows_progress: model.shows_progress,
                shows_choice_buttons: model.shows_choice_buttons,
                shows_release_page_button: model.shows_release_page_button,
                release_page: release_page(Some(info), RELEASES_URL),
            }
        }),
        window_requested,
        auto_install: updates.auto_install(),
        footer: FooterView {
            version: format!("версия {}", updates.current()),
            offers,
            hint: footer_hint(&state, progress.is_in_flight()),
            busy: updates.is_busy(),
            label: if offers {
                "Показать обновление"
            } else {
                "Проверить обновления"
            }
            .to_string(),
        },
        installed: updates.progress() == Progress::Installed,
        labels: labels(&strings),
    }
}

/// Образец «найдена 9.9.10» — для скриншотов окна обновления и баннера в CI,
/// где настоящей находки нет. Тексты и правила те же, что у живого вида.
pub fn sample_update() -> UpdateView {
    use weto_update::policy::UpdateInfo;

    let strings = UpdateStrings::new(APP_NAME);
    let info = UpdateInfo {
        current_version: "9.9.9".to_string(),
        latest_version: "9.9.10".to_string(),
        release_url: "https://github.com/squaretus/weto/releases/tag/v9.9.10".to_string(),
        download_url: String::new(),
        is_newer: true,
    };
    let progress = UpdateProgress::idle();
    let model = UpdateDialogModel::make(Some(&info), &progress, &strings);
    UpdateView {
        banner: Some(banner(&strings, &progress, &info.latest_version)),
        dialog: Some(UpdateDialogView {
            title: model.title,
            detail: model.detail,
            fraction: model.fraction,
            shows_progress: model.shows_progress,
            shows_choice_buttons: model.shows_choice_buttons,
            shows_release_page_button: model.shows_release_page_button,
            release_page: release_page(Some(&info), RELEASES_URL),
        }),
        window_requested: false,
        auto_install: false,
        footer: FooterView {
            offers: true,
            hint: footer_hint(
                &weto_update::scheduler::CheckState::Available(info.clone()),
                false,
            ),
            busy: false,
            label: "Показать обновление".to_string(),
            version: format!("версия {}", current_version()),
        },
        installed: false,
        labels: labels(&strings),
    }
}

fn labels(strings: &UpdateStrings) -> UpdateLabels {
    UpdateLabels {
        window_title: strings.progress_title(),
        details: "Подробнее".to_string(),
        skip: strings.skip().to_string(),
        remind_later: strings.remind_later().to_string(),
        install: strings.install().to_string(),
        open_release_page: strings.open_release_page().to_string(),
        auto_install: strings.auto_install_toggle().to_string(),
        remind: RemindInterval::ALL
            .iter()
            .map(|interval| RemindOption {
                interval: Remind::from(*interval),
                title: strings.remind_title(*interval).to_string(),
            })
            .collect(),
    }
}

fn banner(strings: &UpdateStrings, progress: &UpdateProgress, version: &str) -> BannerView {
    BannerView {
        text: strings.banner_progress(progress, version),
        warning: progress.phase == UpdatePhase::Failed,
        in_flight: progress.is_in_flight(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::sync::Mutex;
    use std::time::Duration;

    use weto_update::checker::CheckError;
    use weto_update::policy::UpdateInfo;
    use weto_update::scheduler::{CheckState, Examination, Finding, ReleaseLooking};

    struct Latest(&'static str);

    impl ReleaseLooking for Latest {
        fn latest(&self, current: &Version) -> Result<UpdateInfo, CheckError> {
            Ok(info(self.0, current))
        }
    }

    fn info(latest: &str, current: &Version) -> UpdateInfo {
        UpdateInfo {
            current_version: current.to_string(),
            latest_version: latest.to_string(),
            release_url: format!("https://github.com/squaretus/weto/releases/tag/v{latest}"),
            download_url: format!(
                "https://github.com/squaretus/weto/releases/download/v{latest}/weto-{latest}-x86_64-windows-setup.exe"
            ),
            is_newer: true,
        }
    }

    fn updates(installer: Arc<dyn UpdateInstalling>) -> (Arc<Updates>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let updates = Updates::new(
            dir.path().to_path_buf(),
            installer,
            Arc::new(Latest("1.2.0")),
            Version::parse("1.1.0").unwrap(),
        );
        (updates, dir)
    }

    fn found(updates: &Arc<Updates>) {
        let info = info("1.2.0", &Version::parse("1.1.0").unwrap());
        updates.apply(Examination {
            state: CheckState::Available(info.clone()),
            finding: Some(Finding::Prompt(info)),
        });
    }

    fn wait_until(what: &str, done: impl Fn() -> bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !done() {
            assert!(std::time::Instant::now() < deadline, "не дождались: {what}");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// Чужой хост и чужой файл отвергаются до всякого запроса и запуска.
    #[test]
    fn only_our_setup_from_github_is_installed() {
        let launched = Arc::new(Mutex::new(Vec::new()));
        let seen = launched.clone();
        let dir = tempfile::tempdir().unwrap();
        let installer = SetupInstaller::with_launch(
            dir.path().to_path_buf(),
            "x86_64",
            Box::new(move |path, _log| {
                seen.lock().unwrap().push(path.to_path_buf());
                Ok(())
            }),
        );
        let version = Version::parse("1.2.0").unwrap();

        for url in [
            "https://evil.example/weto-1.2.0-x86_64-windows-setup.exe",
            "http://github.com/x/weto-1.2.0-x86_64-windows-setup.exe",
            "https://github.com@evil.example/weto-1.2.0-x86_64-windows-setup.exe",
            "https://github.com/x/weto-1.2.0-aarch64-windows-setup.exe",
            "https://github.com/x/weto-1.2.0-x86_64-linux.tar.zst",
            "https://github.com/someone/weto/releases/download/v1.2.0/weto-1.2.0-x86_64-windows-setup.exe",
            "https://github.com/squaretus/weto/releases/download/v1.2.0/x.exe?f=weto-1.2.0-x86_64-windows-setup.exe",
        ] {
            let error = installer.install(&version, url).unwrap_err();
            assert!(error.starts_with("недоверенный источник"), "{url}: {error}");
        }
        assert!(launched.lock().unwrap().is_empty(), "запущено чужое");
    }

    /// Пока охрана держит цели, установщик не запускается: штатный выход
    /// ради него продолжил бы цели при неподтверждённом выходе.
    #[test]
    fn the_setup_waits_for_the_pause_to_end() {
        use std::sync::atomic::AtomicBool;

        let paused = Arc::new(AtomicBool::new(true));
        let held = paused.clone();
        let launched = Arc::new(AtomicBool::new(false));
        let seen = launched.clone();
        let dir = tempfile::tempdir().unwrap();
        let installer = Arc::new(
            SetupInstaller::with_launch(
                dir.path().to_path_buf(),
                "x86_64",
                Box::new(move |_, _| {
                    seen.store(true, Ordering::SeqCst);
                    Ok(())
                }),
            )
            .holding(
                Box::new(move || held.load(Ordering::SeqCst)),
                Duration::from_millis(5),
            ),
        );

        let running = installer.clone();
        let done =
            std::thread::spawn(move || running.launch_when_free(std::path::Path::new("setup.exe")));
        std::thread::sleep(Duration::from_millis(60));
        assert!(
            !launched.load(Ordering::SeqCst),
            "установщик запущен посреди паузы"
        );

        paused.store(false, Ordering::SeqCst);
        done.join().unwrap().unwrap();
        assert!(
            launched.load(Ordering::SeqCst),
            "после паузы установщик не запущен"
        );
    }

    // --- подпись релиза: сервер тестов — localhost, ключ — свой ---------------------

    use ring::signature::{Ed25519KeyPair, KeyPair};
    use weto_update::signature::sha256_hex;

    /// Отдаёт файлы каталога по имени; чего нет — 404.
    fn serve(directory: PathBuf) -> u16 {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut request = String::new();
                if reader.read_line(&mut request).is_err() {
                    continue;
                }
                let mut header = String::new();
                while reader
                    .read_line(&mut header)
                    .map(|n| n > 0)
                    .unwrap_or(false)
                {
                    if header.trim().is_empty() {
                        break;
                    }
                    header.clear();
                }
                let path = request.split_whitespace().nth(1).unwrap_or("/").to_string();
                let mut stream = stream;
                match std::fs::read(directory.join(path.trim_start_matches('/'))) {
                    Ok(bytes) => {
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            bytes.len()
                        );
                        let _ = stream.write_all(head.as_bytes());
                        let _ = stream.write_all(&bytes);
                    }
                    Err(_) => {
                        let _ = stream.write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        );
                    }
                }
            }
        });
        port
    }

    fn keys(seed: u8) -> Ed25519KeyPair {
        Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).unwrap()
    }

    const SETUP: &str = "weto-1.2.0-x86_64-windows-setup.exe";

    /// Релиз на «сервере»: установщик, список сумм и подпись. Возвращает адрес установщика.
    fn signed_setup(served: &std::path::Path) -> (String, Vec<u8>) {
        std::fs::write(served.join(SETUP), b"MZ setup").unwrap();
        let sums = format!("{}  {SETUP}\n", sha256_hex(b"MZ setup"));
        std::fs::write(served.join("SHA256SUMS"), &sums).unwrap();
        std::fs::write(
            served.join("SHA256SUMS.sig"),
            keys(7).sign(sums.as_bytes()).as_ref(),
        )
        .unwrap();
        let port = serve(served.to_path_buf());
        (
            format!("http://127.0.0.1:{port}/{SETUP}"),
            keys(7).public_key().as_ref().to_vec(),
        )
    }

    /// Установщик с запуском, который записывает, что его вызвали.
    fn recording_installer(
        cache: &std::path::Path,
        key: Vec<u8>,
    ) -> (SetupInstaller, Arc<Mutex<Vec<PathBuf>>>) {
        let launched = Arc::new(Mutex::new(Vec::new()));
        let seen = launched.clone();
        let installer = SetupInstaller::with_launch(
            cache.to_path_buf(),
            "x86_64",
            Box::new(move |path, _| {
                seen.lock().unwrap().push(path.to_path_buf());
                Ok(())
            }),
        )
        .trusting_any_host_with_key_for_tests(key);
        (installer, launched)
    }

    #[test]
    fn a_signed_setup_is_launched() {
        let (root, served) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (url, key) = signed_setup(served.path());
        let (installer, launched) = recording_installer(root.path(), key);

        installer
            .install(&Version::parse("1.2.0").unwrap(), &url)
            .unwrap();

        assert_eq!(launched.lock().unwrap().len(), 1);
    }

    #[test]
    fn an_unsigned_setup_is_not_downloaded_or_launched() {
        let (root, served) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (url, key) = signed_setup(served.path());
        std::fs::remove_file(served.path().join("SHA256SUMS.sig")).unwrap();
        let (installer, launched) = recording_installer(root.path(), key);

        let error = installer
            .install(&Version::parse("1.2.0").unwrap(), &url)
            .unwrap_err();

        assert_eq!(
            error,
            "Обновление не прошло проверку подписи: релиз не подписан"
        );
        assert!(launched.lock().unwrap().is_empty());
        assert!(!root.path().join("weto-1.2.0-setup.exe").exists());
    }

    #[test]
    fn a_setup_signed_by_another_key_is_not_launched() {
        let (root, served) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (url, _) = signed_setup(served.path());
        let (installer, launched) =
            recording_installer(root.path(), keys(8).public_key().as_ref().to_vec());

        let error = installer
            .install(&Version::parse("1.2.0").unwrap(), &url)
            .unwrap_err();

        assert_eq!(
            error,
            "Обновление не прошло проверку подписи: подпись не совпала"
        );
        assert!(launched.lock().unwrap().is_empty());
    }

    /// Подменённый установщик: подпись верна, а файл — другой. Не запускается и стирается.
    #[test]
    fn a_setup_that_differs_from_the_signed_sum_is_deleted_and_not_launched() {
        let (root, served) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (url, key) = signed_setup(served.path());
        std::fs::write(served.path().join(SETUP), b"MZ evil").unwrap();
        let (installer, launched) = recording_installer(root.path(), key);

        let error = installer
            .install(&Version::parse("1.2.0").unwrap(), &url)
            .unwrap_err();

        assert_eq!(
            error,
            format!("Обновление не прошло проверку подписи: контрольная сумма {SETUP} не совпала")
        );
        assert!(launched.lock().unwrap().is_empty());
        assert!(!root.path().join("weto-1.2.0-setup.exe").exists());
    }

    /// Установщик другой версии, пусть и подписанный, за эту не выдать.
    #[test]
    fn a_setup_named_for_another_version_is_refused() {
        let (root, served) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (url, key) = signed_setup(served.path());
        let (installer, launched) = recording_installer(root.path(), key);

        let error = installer
            .install(&Version::parse("1.3.0").unwrap(), &url)
            .unwrap_err();

        assert!(error.starts_with("недоверенный источник"), "{error}");
        assert!(launched.lock().unwrap().is_empty());
    }

    #[test]
    fn the_asset_is_named_like_the_release_build() {
        assert_eq!(asset_suffix("aarch64"), "-aarch64-windows-setup.exe");
    }

    /// Находка: баннер «доступно», окно с выбором, плитка показывает находку.
    #[test]
    fn a_finding_shows_the_banner_the_choice_and_the_footer_offer() {
        let (updates, _dir) = updates(Arc::new(Refusing));
        found(&updates);

        let view = update_view(&updates, updates.take_window_request().is_some());

        assert!(view.window_requested);
        let banner = view.banner.expect("баннера нет");
        assert!(!banner.in_flight && !banner.warning);
        assert!(banner.text.contains("1.2.0"), "{}", banner.text);
        let dialog = view.dialog.expect("окна нет");
        assert!(dialog.shows_choice_buttons && !dialog.shows_progress);
        assert_eq!(
            dialog.release_page.as_deref(),
            Some("https://github.com/squaretus/weto/releases/tag/v1.2.0")
        );
        assert!(view.footer.offers);
        assert_eq!(view.footer.label, "Показать обновление");
        assert_eq!(view.footer.version, "версия 1.1.0");
        assert!(!view.installed);
        assert_eq!(view.labels.remind.len(), 3);
    }

    /// Отказ установщика: баннер предупреждает, окно оставляет ручной путь.
    #[test]
    fn a_failed_install_warns_and_leaves_the_release_page() {
        let (updates, _dir) = updates(Arc::new(Refusing));
        found(&updates);
        updates.install(&updates.pending().unwrap());
        wait_until("отказ установщика", || {
            matches!(updates.progress(), Progress::Failed(_))
        });

        let view = update_view(&updates, false);

        assert!(view.banner.unwrap().warning);
        let dialog = view.dialog.unwrap();
        assert!(dialog.shows_release_page_button && !dialog.shows_choice_buttons);
        assert!(!view.installed);
    }

    /// Запущенный установщик — сигнал приложению выйти.
    #[test]
    fn a_launched_setup_tells_the_app_to_quit() {
        let (updates, _dir) = updates(Arc::new(Launching));
        found(&updates);
        updates.install(&updates.pending().unwrap());
        wait_until("запуск установщика", || {
            updates.progress() == Progress::Installed
        });

        assert!(update_view(&updates, false).installed);
    }

    /// Пропуск убирает находку: ни баннера, ни окна.
    #[test]
    fn skipping_hides_the_banner_and_closes_the_window() {
        let (updates, _dir) = updates(Arc::new(Refusing));
        found(&updates);

        updates.skip("1.2.0");
        let view = update_view(&updates, false);

        assert_eq!(view.banner, None);
        assert_eq!(view.dialog, None);
    }

    struct Refusing;

    impl UpdateInstalling for Refusing {
        fn install(&self, _: &Version, url: &str) -> Result<(), String> {
            Err(format!("недоверенный источник: {url}"))
        }
        fn progress(&self) -> f32 {
            0.0
        }
    }

    struct Launching;

    impl UpdateInstalling for Launching {
        fn install(&self, _: &Version, _: &str) -> Result<(), String> {
            Ok(())
        }
        fn progress(&self) -> f32 {
            1.0
        }
    }
}

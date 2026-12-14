//! Настройки: то, что пользователь задал, и ничего больше.

use std::path::Path;

use serde::{Deserialize, Serialize};
use weto_core::ip::IpRange;
use weto_core::ip_service::{
    default_ip_services, is_valid_url, new_service_id, normalize_ip_services, IpService,
    BUILTIN_REMOVAL_TEXT, DUPLICATE_NAME_TEXT, EMPTY_NAME_TEXT, INVALID_URL_TEXT, LAST_ACTIVE_TEXT,
};
use weto_core::pause_ceiling::PauseCeiling;
use weto_core::policy::GuardConfig;
use weto_core::process::{TargetKind, TargetRule};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub is_enabled: bool,
    /// Выбранное VPN-приложение — такая же цель по форме. `None` — не выбрано,
    /// и это отдельная причина завершения, а не «любое сойдёт».
    pub vpn_app: Option<Target>,
    /// Выбранный VPN-туннель — имя интерфейса (`wg0`, `tun0`). Задаёт его только
    /// терминальная версия: на сервере VPN поднимает `wg-quick` без приложения.
    /// С приложением взаимоисключающе — выбор одного снимает другое (сеттеры).
    /// `serde(default)` у структуры читает конфиги без ключа как «не выбран».
    pub vpn_tunnel: Option<String>,
    pub blocked_countries: Vec<String>,
    pub blocked_ip_ranges: Vec<String>,
    /// Пустой whitelist — нормальное умолчание: он не сужает ничего.
    /// `serde(default)` держит обратную совместимость конфигов без этих ключей.
    #[serde(default)]
    pub allowed_countries: Vec<String>,
    #[serde(default)]
    pub allowed_ip_ranges: Vec<String>,
    pub targets: Vec<Target>,
    pub theme: Theme,
    /// Потолок паузы в секундах. `serde(default)` у структуры держит конфиги
    /// без этого ключа на прежней минуте; незнакомое число нормализует
    /// `pause_ceiling()`, а не загрузка. Значение не того типа тоже читается
    /// как минута: упавший разбор оставил бы охрану без целей, а следующая
    /// правка затёрла бы их умолчаниями.
    #[serde(deserialize_with = "lenient_pause_ceiling")]
    pub pause_ceiling_seconds: u64,
    /// Сервисы адреса. Ключа в старых настройках нет — тогда умолчание: один
    /// встроенный geojs. Значения секретных заголовков здесь не хранятся.
    pub ip_services: Vec<IpService>,
    /// Ревизия растёт на каждое сохранение: по ней охрана понимает, что прежний
    /// вердикт больше не свеж.
    pub revision: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Theme {
    #[default]
    Dark,
    Light,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Target {
    /// То, что ввёл пользователь.
    pub entry: String,
    pub display_name: String,
    pub kind: TargetKind,
    /// Путь после разворота симлинков.
    pub path: String,
    #[serde(default)]
    pub launch_paths: Vec<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            is_enabled: true,
            vpn_app: None,
            vpn_tunnel: None,
            blocked_countries: Vec::new(),
            blocked_ip_ranges: Vec::new(),
            allowed_countries: Vec::new(),
            allowed_ip_ranges: Vec::new(),
            targets: Vec::new(),
            theme: Theme::Dark,
            pause_ceiling_seconds: PauseCeiling::default().seconds(),
            ip_services: default_ip_services(),
            revision: 0,
        }
    }
}

fn lenient_pause_ceiling<'de, D>(deserializer: D) -> Result<u64, D::Error>
where
    D: serde::Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Raw {
        Seconds(u64),
        Other(serde::de::IgnoredAny),
    }
    Ok(match Raw::deserialize(deserializer)? {
        Raw::Seconds(seconds) => seconds,
        Raw::Other(_) => PauseCeiling::default().seconds(),
    })
}

/// Вид списка геоправил. Разбор записи, проверка дубликата и удаление —
/// один путь на оба списка: два экземпляра одного алгоритма разъезжались бы
/// молча, а расходиться им нельзя.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GeoListKind {
    Blocked,
    Allowed,
}

/// Отказы при вводе записи списка геоправил. Тексты — те же, что на macOS.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum GeoListEntryError {
    #[error("введите код страны, IP-адрес или диапазон")]
    Empty,
    #[error("не похоже ни на код страны, ни на IP-адрес или CIDR")]
    InvalidEntry,
    #[error("такая запись уже есть в списке")]
    Duplicate,
}

/// Отказы при добавлении цели. Окно настроек пустую запись и повтор глушит
/// молча (кнопка неактивна, повтор не добавляется), а терминалу нужен ответ.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum TargetEntryError {
    #[error("введите имя команды или путь")]
    Empty,
    #[error("такая цель уже есть в списке")]
    Duplicate,
    #[error("это выбранное VPN-приложение — охрана следит за ним, а не завершает его")]
    IsVpnApp,
}

/// Отказы при правке списка сервисов адреса. Тексты общие для платформ.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum IpServiceError {
    #[error("{}", EMPTY_NAME_TEXT)]
    EmptyName,
    #[error("{}", INVALID_URL_TEXT)]
    InvalidUrl,
    #[error("{}", DUPLICATE_NAME_TEXT)]
    DuplicateName,
    #[error("{}", LAST_ACTIVE_TEXT)]
    LastActive,
    #[error("{}", BUILTIN_REMOVAL_TEXT)]
    BuiltinRemoval,
    #[error("Такого сервиса нет")]
    Unknown,
}

/// Отказ в имени VPN-туннеля: имя интерфейса Linux — до 15 символов
/// (`IFNAMSIZ` минус ноль), и в настройки уходит только то, что ядро
/// способно назвать.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum TunnelNameError {
    #[error("имя интерфейса — от 1 до 15 символов: латиница, цифры, «_», «.» и «-»")]
    Invalid,
}

/// Проверка имени туннеля: 1–15 символов `[A-Za-z0-9_.-]`.
pub fn validate_tunnel_name(text: &str) -> Result<String, TunnelNameError> {
    let name = text.trim();
    let valid = (1..=15).contains(&name.chars().count())
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'));
    if valid {
        Ok(name.to_string())
    } else {
        Err(TunnelNameError::Invalid)
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SettingsError {
    #[error("не прочитать настройки: {0}")]
    Read(String),
    #[error("не записать настройки: {0}")]
    Write(String),
    #[error("настройки испорчены: {0}")]
    Parse(String),
}

impl Settings {
    pub fn pause_ceiling(&self) -> PauseCeiling {
        PauseCeiling::from_seconds(self.pause_ceiling_seconds)
    }

    /// Отсутствие файла — не ошибка: свежая установка начинает с умолчаний.
    pub fn load(path: &Path) -> Result<Settings, SettingsError> {
        match std::fs::read_to_string(path) {
            Ok(text) => {
                let mut settings: Settings =
                    toml::from_str(&text).map_err(|e| SettingsError::Parse(e.to_string()))?;
                // Список сервисов адреса приводится к инвариантам при чтении: файл
                // могли править руками, а пустая карточка — не состояние.
                settings.ip_services = normalize_ip_services(settings.ip_services);
                Ok(settings)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Settings::default()),
            Err(error) => Err(SettingsError::Read(error.to_string())),
        }
    }

    /// Запись через временный файл и переименование: прерванная запись
    /// не оставит половину настроек вместо целых.
    pub fn save(&self, path: &Path) -> Result<(), SettingsError> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| SettingsError::Write(e.to_string()))?;
        }

        let text = toml::to_string_pretty(self).map_err(|e| SettingsError::Write(e.to_string()))?;
        let temporary = path.with_extension("toml.tmp");

        std::fs::write(&temporary, text).map_err(|e| SettingsError::Write(e.to_string()))?;
        std::fs::rename(&temporary, path).map_err(|e| SettingsError::Write(e.to_string()))
    }

    /// Записи одним списком — так их и показывает экран: пользователь ввёл
    /// одно поле, и разделение на страны и диапазоны его не касается.
    pub fn entries(&self, kind: GeoListKind) -> Vec<String> {
        let (countries, ranges) = self.lists(kind);
        let mut entries = countries.clone();
        entries.extend(ranges.iter().cloned());
        entries
    }

    /// Разбор живёт здесь, а не в окне: иначе мусорная запись молча попадала бы
    /// в настройки и висела там как «не разобрана».
    ///
    /// Путь один на оба списка — различает их только `kind`.
    pub fn add_entry(&mut self, text: &str, kind: GeoListKind) -> Result<(), GeoListEntryError> {
        let entry = text.trim();
        if entry.is_empty() {
            return Err(GeoListEntryError::Empty);
        }

        if entry.chars().count() == 2 && entry.chars().all(|c| c.is_alphabetic()) {
            let code = entry.to_uppercase();
            let (countries, _) = self.lists_mut(kind);
            if countries.contains(&code) {
                return Err(GeoListEntryError::Duplicate);
            }
            countries.push(code);
            return Ok(());
        }

        let Some(range) = IpRange::parse(entry) else {
            return Err(GeoListEntryError::InvalidEntry);
        };
        let (_, ranges) = self.lists_mut(kind);
        if ranges.contains(&range.text) {
            return Err(GeoListEntryError::Duplicate);
        }
        ranges.push(range.text);
        Ok(())
    }

    pub fn remove_entry(&mut self, entry: &str, kind: GeoListKind) {
        let (countries, ranges) = self.lists_mut(kind);
        countries.retain(|c| c != entry);
        ranges.retain(|r| r != entry);
    }

    fn lists(&self, kind: GeoListKind) -> (&Vec<String>, &Vec<String>) {
        match kind {
            GeoListKind::Blocked => (&self.blocked_countries, &self.blocked_ip_ranges),
            GeoListKind::Allowed => (&self.allowed_countries, &self.allowed_ip_ranges),
        }
    }

    fn lists_mut(&mut self, kind: GeoListKind) -> (&mut Vec<String>, &mut Vec<String>) {
        match kind {
            GeoListKind::Blocked => (&mut self.blocked_countries, &mut self.blocked_ip_ranges),
            GeoListKind::Allowed => (&mut self.allowed_countries, &mut self.allowed_ip_ranges),
        }
    }

    // Обёртки для вызовов из окна: ничего, кроме делегирования в общий путь.

    pub fn blocked_entries(&self) -> Vec<String> {
        self.entries(GeoListKind::Blocked)
    }

    pub fn add_blocked_entry(&mut self, text: &str) -> Result<(), GeoListEntryError> {
        self.add_entry(text, GeoListKind::Blocked)
    }

    pub fn remove_blocked_entry(&mut self, entry: &str) {
        self.remove_entry(entry, GeoListKind::Blocked)
    }

    pub fn allowed_entries(&self) -> Vec<String> {
        self.entries(GeoListKind::Allowed)
    }

    pub fn add_allowed_entry(&mut self, text: &str) -> Result<(), GeoListEntryError> {
        self.add_entry(text, GeoListKind::Allowed)
    }

    pub fn remove_allowed_entry(&mut self, entry: &str) {
        self.remove_entry(entry, GeoListKind::Allowed)
    }

    // --- сервисы адреса ---

    /// Сервис по имени (без учёта регистра) или по идентификатору.
    pub fn ip_service(&self, name_or_id: &str) -> Option<&IpService> {
        let lowered = name_or_id.to_lowercase();
        self.ip_services
            .iter()
            .find(|service| service.id == name_or_id || service.name.to_lowercase() == lowered)
    }

    /// Активные сервисы. Список без активных — ручная правка файла: охрана
    /// не может остаться без источника адреса, поэтому в дело идёт встроенный.
    pub fn active_ip_services(&self) -> Vec<IpService> {
        let active: Vec<IpService> = self
            .ip_services
            .iter()
            .filter(|service| service.enabled)
            .cloned()
            .collect();
        if active.is_empty() {
            default_ip_services()
        } else {
            active
        }
    }

    /// Добавляет сервис и возвращает его идентификатор. Встроенным добавленный
    /// не бывает, а значение секретного заголовка в настройки не попадает:
    /// `config.toml` читает любой процесс пользователя.
    pub fn add_ip_service(&mut self, mut service: IpService) -> Result<String, IpServiceError> {
        service.name = service.name.trim().to_string();
        service.url = service.url.trim().to_string();
        if service.name.is_empty() {
            return Err(IpServiceError::EmptyName);
        }
        if !is_valid_url(&service.url) {
            return Err(IpServiceError::InvalidUrl);
        }
        let lowered = service.name.to_lowercase();
        if self
            .ip_services
            .iter()
            .any(|existing| existing.name.to_lowercase() == lowered)
        {
            return Err(IpServiceError::DuplicateName);
        }

        service.builtin = false;
        if service.id.is_empty() || self.ip_services.iter().any(|s| s.id == service.id) {
            service.id = new_service_id();
        }
        for header in &mut service.headers {
            if header.secret {
                header.value = None;
            }
        }
        let id = service.id.clone();
        self.ip_services.push(service);
        Ok(id)
    }

    /// Включить или выключить. Выключить последний активный нельзя.
    pub fn set_ip_service_enabled(
        &mut self,
        name_or_id: &str,
        enabled: bool,
    ) -> Result<(), IpServiceError> {
        let id = self
            .ip_service(name_or_id)
            .map(|service| service.id.clone())
            .ok_or(IpServiceError::Unknown)?;
        if !enabled {
            let others_active = self
                .ip_services
                .iter()
                .any(|service| service.enabled && service.id != id);
            if !others_active {
                return Err(IpServiceError::LastActive);
            }
        }
        if let Some(service) = self.ip_services.iter_mut().find(|s| s.id == id) {
            service.enabled = enabled;
        }
        Ok(())
    }

    /// Удалить. Встроенный не удаляется; удалили так, что активных не осталось, —
    /// встроенный включается.
    pub fn remove_ip_service(&mut self, name_or_id: &str) -> Result<IpService, IpServiceError> {
        let position = self
            .ip_service(name_or_id)
            .and_then(|found| self.ip_services.iter().position(|s| s.id == found.id))
            .ok_or(IpServiceError::Unknown)?;
        if self.ip_services[position].builtin {
            return Err(IpServiceError::BuiltinRemoval);
        }
        let removed = self.ip_services.remove(position);
        if !self.ip_services.iter().any(|service| service.enabled) {
            match self.ip_services.iter_mut().find(|service| service.builtin) {
                Some(builtin) => builtin.enabled = true,
                None => self.ip_services.insert(0, IpService::builtin()),
            }
        }
        Ok(removed)
    }

    /// Правила целей для матчера. Неразбираемые диапазоны отбрасываются молча:
    /// в настройках они уже проверены при вводе, а падать из-за правки файла
    /// руками охрана не должна — она должна продолжать охранять.
    pub fn guard_config(&self) -> GuardConfig {
        GuardConfig {
            vpn_app: self.vpn_app.as_ref().map(|app| app.entry.clone()),
            vpn_tunnel: self.vpn_tunnel.clone(),
            blocked_countries: self.blocked_countries.iter().cloned().collect(),
            blocked_ip_ranges: self
                .blocked_ip_ranges
                .iter()
                .filter_map(|text| IpRange::parse(text))
                .collect(),
            allowed_countries: self.allowed_countries.iter().cloned().collect(),
            allowed_ip_ranges: self
                .allowed_ip_ranges
                .iter()
                .filter_map(|text| IpRange::parse(text))
                .collect(),
            targets: self.targets.iter().map(|t| t.entry.clone()).collect(),
        }
    }

    pub fn target_rules(&self) -> Vec<TargetRule> {
        self.targets.iter().map(rule_of).collect()
    }

    /// Правило выбранного VPN-приложения. В списке целей оно не появляется никогда:
    /// охрана, завершившая свой источник защиты, оставила бы состояние необратимым.
    pub fn vpn_app_rule(&self) -> Option<TargetRule> {
        self.vpn_app.as_ref().map(rule_of)
    }

    /// Выбор VPN-приложения снимает его же из целей — по той же причине.
    /// И снимает туннель: VPN задаётся одним из двух способов, а политика,
    /// получившая оба, проверяла бы два источника защиты вместо одного.
    pub fn set_vpn_app(&mut self, app: Option<Target>) {
        if let Some(app) = &app {
            self.targets.retain(|t| t.entry != app.entry);
            self.vpn_tunnel = None;
        }
        self.vpn_app = app;
    }

    /// Выбор VPN-туннеля снимает приложение — обратная сторона того же
    /// инварианта. Снять туннель (`None`) приложение не возвращает.
    pub fn set_vpn_tunnel(&mut self, tunnel: Option<String>) {
        if tunnel.is_some() {
            self.vpn_app = None;
        }
        self.vpn_tunnel = tunnel;
    }

    /// Цель в настройки. Отказ — тем же текстом, что видит пользователь:
    /// пустая запись, повтор и само VPN-приложение. Последнее — защита
    /// источника защиты: охрана, завершившая свой VPN-клиент, оставила бы
    /// состояние необратимым.
    pub fn add_target(&mut self, target: Target) -> Result<(), TargetEntryError> {
        if target.entry.trim().is_empty() {
            return Err(TargetEntryError::Empty);
        }
        if self.targets.iter().any(|t| t.entry == target.entry) {
            return Err(TargetEntryError::Duplicate);
        }
        if self
            .vpn_app
            .as_ref()
            .is_some_and(|app| app.entry == target.entry)
        {
            return Err(TargetEntryError::IsVpnApp);
        }
        self.targets.push(target);
        Ok(())
    }
}

impl Target {
    /// Правило по тому, что записано в настройках. Охрана берёт его за отправную
    /// точку и разрешает запись заново (`weto_guard::rules`): путь, развёрнутый
    /// при добавлении, у версионных инструментов устаревает с первым обновлением.
    pub fn rule(&self) -> TargetRule {
        rule_of(self)
    }
}

/// Правило матчера из записи настроек: путь запуска помнится вместе с текущим,
/// иначе сеанс, начатый до обновления цели, выпал бы из-под охраны.
fn rule_of(target: &Target) -> TargetRule {
    TargetRule {
        entry: target.entry.clone(),
        display_name: target.display_name.clone(),
        kind: target.kind,
        path: target.path.clone(),
        launch_paths: {
            let mut paths = vec![target.path.clone()];
            for extra in &target.launch_paths {
                if !paths.contains(extra) {
                    paths.push(extra.clone());
                }
            }
            paths
        },
        other_kind_paths: Vec::new(),
    }
}

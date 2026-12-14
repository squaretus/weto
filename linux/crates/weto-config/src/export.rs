//! Журнал, выгруженный для разбора.
//!
//! Не голый массив записей, а конверт: по одним событиям не понять, что было
//! настроено в тот момент, а именно этот вопрос и задают, разбирая «почему цели
//! завершились». Формат общий с macOS — расхождение ловится голден-фикстурой
//! `shared/fixtures/journal-export.json`, которую гоняют оба тест-раннера.
//!
//! Токен ipinfo сюда не попадает: он не поле настроек, а отдельный файл,
//! и в трассах его нет, потому что уходит заголовком.

use std::time::SystemTime;

use serde::{Deserialize, Serialize};

use crate::checks::CheckEvent;
use crate::journal::KillEvent;
use crate::settings::Settings;
use weto_core::ip_service::SECRET_MASK;

/// Версия формата. Меняется, когда старый разбор перестаёт понимать новый файл.
/// Версия 2: рядом с завершениями появились проверки.
/// Версия 3: записи паузы, происхождение показаний, фазы запроса, matchedBy.
/// Версия 4: matchBases пополнился shell — записи шелла в плане паузы.
/// Версия 5: settings.ipServices и повод проверки addressChanged.
pub const SCHEMA_VERSION: u32 = 5;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JournalExport {
    pub schema_version: u32,
    #[serde(with = "weto_core::timestamp::iso8601")]
    pub exported_at: SystemTime,
    pub app: ExportedApp,
    pub settings: ExportedSettings,
    pub events: Vec<KillEvent>,
    /// Попытки проверки подключения — включая те, где запрос так и не ушёл.
    /// Журнал завершений про них молчит: проверка, не породившая завершения,
    /// следа не оставляет, а «нажал и ничего не произошло» разбирают именно тут.
    pub checks: Vec<CheckEvent>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportedApp {
    pub version: String,
    pub platform: String,
    pub os_version: String,
}

/// Снимок настроек без единого секрета.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportedSettings {
    pub is_enabled: bool,
    pub vpn_app_rule: Option<String>,
    pub targets: Vec<String>,
    pub blocked_countries: Vec<String>,
    #[serde(rename = "blockedIPRanges")]
    pub blocked_ip_ranges: Vec<String>,
    pub allowed_countries: Vec<String>,
    #[serde(rename = "allowedIPRanges")]
    pub allowed_ip_ranges: Vec<String>,
    /// Токена нет и быть не может. Признак «задан ли» при этом полезен —
    /// без него отказ ipinfo не объяснить.
    #[serde(rename = "hasIPInfoToken")]
    pub has_ipinfo_token: bool,
    /// Сервисы адреса. Имя заголовка законно в выгрузке, значение секретного — нет.
    pub ip_services: Vec<ExportedIpService>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportedIpService {
    pub name: String,
    pub url: String,
    pub json_field: Option<String>,
    pub enabled: bool,
    pub builtin: bool,
    pub headers: Vec<ExportedHeader>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExportedHeader {
    pub name: String,
    /// У секретного заголовка — `••••`, что бы ни лежало в настройках.
    pub value: String,
    pub secret: bool,
}

impl JournalExport {
    pub fn build(
        settings: &Settings,
        events: Vec<KillEvent>,
        checks: Vec<CheckEvent>,
        has_token: bool,
        exported_at: SystemTime,
        os_version: String,
    ) -> JournalExport {
        let mut blocked_countries = settings.blocked_countries.clone();
        blocked_countries.sort();
        let mut allowed_countries = settings.allowed_countries.clone();
        allowed_countries.sort();

        JournalExport {
            schema_version: SCHEMA_VERSION,
            exported_at,
            app: ExportedApp {
                // Версия вшивается сборкой (`WETO_VERSION`), у самого крейта её нет:
                // без этого выгрузка с любой установленной версии называла `0.0.0`.
                version: option_env!("WETO_VERSION")
                    .unwrap_or(env!("CARGO_PKG_VERSION"))
                    .to_string(),
                platform: platform_name().to_string(),
                os_version,
            },
            settings: ExportedSettings {
                is_enabled: settings.is_enabled,
                vpn_app_rule: settings.vpn_app.as_ref().map(|app| app.entry.clone()),
                targets: settings.targets.iter().map(|t| t.entry.clone()).collect(),
                blocked_countries,
                blocked_ip_ranges: settings.blocked_ip_ranges.clone(),
                allowed_countries,
                allowed_ip_ranges: settings.allowed_ip_ranges.clone(),
                has_ipinfo_token: has_token,
                ip_services: settings
                    .ip_services
                    .iter()
                    .map(|service| ExportedIpService {
                        name: service.name.clone(),
                        url: service.url.clone(),
                        json_field: service.field().map(str::to_string),
                        enabled: service.enabled,
                        builtin: service.builtin,
                        headers: service
                            .headers
                            .iter()
                            .map(|header| ExportedHeader {
                                name: header.name.clone(),
                                value: if header.secret {
                                    SECRET_MASK.to_string()
                                } else {
                                    header.value.clone().unwrap_or_default()
                                },
                                secret: header.secret,
                            })
                            .collect(),
                    })
                    .collect(),
            },
            events,
            checks,
        }
    }

    /// Файл читают и человек, и агент, поэтому он с отступами: разница двух
    /// выгрузок должна быть разницей событий, а не форматирования.
    pub fn encoded(&self) -> serde_json::Result<String> {
        serde_json::to_string_pretty(self)
    }

    /// Метка времени для имени файла: UTC с точностью до минуты, `2026-11-10-1432`.
    pub fn stamp(at: SystemTime) -> String {
        let iso = weto_core::timestamp::to_iso8601(at);
        // `2026-11-10T14:32:05Z` → `2026-11-10-1432`
        format!("{}-{}{}", &iso[..10], &iso[11..13], &iso[14..16])
    }

    /// Имя файла по умолчанию: с точностью до минуты и без пробелов, чтобы его
    /// можно было приложить куда угодно, не переименовывая.
    pub fn file_name(stamp: &str) -> String {
        format!("weto-journal-{stamp}.json")
    }
}

/// Платформа выгрузки. Крейт общий у Linux и Windows, и выгрузка с Windows
/// подписывалась «Linux».
fn platform_name() -> &'static str {
    if cfg!(windows) {
        "Windows"
    } else {
        "Linux"
    }
}

#[cfg(test)]
mod stamp_tests {
    use super::JournalExport;
    use std::time::{Duration, UNIX_EPOCH};

    /// Имя выгрузки одно на платформы: окно Linux и мост Windows берут его здесь.
    #[test]
    fn the_file_name_carries_the_minute_in_utc() {
        // 2026-11-10 14:32:05 UTC
        let at = UNIX_EPOCH + Duration::from_secs(1_794_321_125);
        assert_eq!(JournalExport::stamp(at), "2026-11-10-1432");
        assert_eq!(
            JournalExport::file_name(&JournalExport::stamp(at)),
            "weto-journal-2026-11-10-1432.json"
        );
    }

    /// Выгрузку разбирают, не зная, откуда она: платформа обязана быть своя.
    #[test]
    fn the_export_names_the_platform_it_was_made_on() {
        let export = JournalExport::build(
            &crate::settings::Settings::default(),
            Vec::new(),
            Vec::new(),
            false,
            UNIX_EPOCH,
            "ядро".to_string(),
        );
        let expected = if cfg!(windows) { "Windows" } else { "Linux" };
        assert_eq!(export.app.platform, expected);
    }
}

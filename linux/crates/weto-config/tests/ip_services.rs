//! Сервисы адреса в настройках: умолчание, инварианты списка, хранение в TOML,
//! выгрузка без секретов и путь файла секретов.

use std::time::{Duration, UNIX_EPOCH};

use weto_config::export::JournalExport;
use weto_config::paths::Paths;
use weto_config::settings::{IpServiceError, Settings};
use weto_core::ip_service::{IpService, IpServiceHeader, SECRET_MASK};

fn service(name: &str, url: &str) -> IpService {
    IpService {
        id: String::new(),
        name: name.to_string(),
        url: url.to_string(),
        json_field: None,
        headers: Vec::new(),
        enabled: true,
        builtin: false,
    }
}

#[test]
fn fresh_settings_hold_exactly_the_builtin_geojs() {
    let settings = Settings::default();
    assert_eq!(settings.ip_services, vec![IpService::builtin()]);
    assert_eq!(settings.active_ip_services().len(), 1);
}

/// Старые настройки без ключа читаются как умолчание, а не как «сервисов нет».
#[test]
fn settings_without_the_key_load_with_the_builtin_service() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("config.toml");
    std::fs::write(&path, "is_enabled = true\nrevision = 3\n").unwrap();

    let settings = Settings::load(&path).unwrap();

    assert_eq!(settings.ip_services, vec![IpService::builtin()]);
    assert_eq!(settings.revision, 3);
}

#[test]
fn services_survive_a_round_trip_through_toml() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("config.toml");
    let mut settings = Settings::default();
    let mut added = service("myip", "https://api.example.com/ip?format=text");
    added.json_field = Some("data.ip".to_string());
    added.headers = vec![
        IpServiceHeader {
            name: "Accept".to_string(),
            value: Some("application/json".to_string()),
            secret: false,
        },
        IpServiceHeader {
            name: "Authorization".to_string(),
            value: None,
            secret: true,
        },
    ];
    settings.add_ip_service(added).unwrap();

    settings.save(&path).unwrap();
    let back = Settings::load(&path).unwrap();

    assert_eq!(back, settings);
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(text.contains("[[ip_services]]"), "{text}");
}

#[test]
fn adding_gives_the_service_a_lowercase_uuid_and_never_marks_it_builtin() {
    let mut settings = Settings::default();
    let mut added = service("myip", "https://api.example.com/ip");
    added.builtin = true;

    let id = settings.add_ip_service(added).unwrap();

    assert_eq!(id.len(), 36);
    assert_eq!(id, id.to_lowercase());
    let stored = settings.ip_service("myip").unwrap();
    assert_eq!(stored.id, id);
    assert!(!stored.builtin);
}

#[test]
fn names_are_unique_ignoring_case() {
    let mut settings = Settings::default();
    assert_eq!(
        settings.add_ip_service(service("GeoJS", "https://api.example.com/ip")),
        Err(IpServiceError::DuplicateName)
    );
    settings
        .add_ip_service(service("myip", "https://api.example.com/ip"))
        .unwrap();
    assert_eq!(
        settings.add_ip_service(service("MYIP", "https://api.example.org/ip")),
        Err(IpServiceError::DuplicateName)
    );
    assert_eq!(
        IpServiceError::DuplicateName.to_string(),
        "Сервис с таким именем уже есть"
    );
}

#[test]
fn a_blank_name_and_a_non_http_url_are_refused() {
    let mut settings = Settings::default();
    assert_eq!(
        settings.add_ip_service(service("  ", "https://api.example.com/ip")),
        Err(IpServiceError::EmptyName)
    );
    assert_eq!(
        settings.add_ip_service(service("myip", "ftp://api.example.com/ip")),
        Err(IpServiceError::InvalidUrl)
    );
}

/// Решение владельца: только https. Ключ доступа в секретном заголовке не должен
/// уходить открытым текстом.
#[test]
fn only_https_is_accepted_and_the_refusal_names_it() {
    let mut settings = Settings::default();
    for url in [
        "http://api.example.com/ip",
        "ftp://api.example.com/ip",
        "api.example.com/ip",
        "https://",
        "https:///ip",
        "https://:8080/ip",
        "https://api.example.com/a b",
    ] {
        assert_eq!(
            settings.add_ip_service(service("myip", url)),
            Err(IpServiceError::InvalidUrl),
            "{url}"
        );
    }
    assert_eq!(
        IpServiceError::InvalidUrl.to_string(),
        "Адрес сервиса должен начинаться с https://"
    );

    for url in [
        "HTTPS://api.example.com/ip",
        "https://user@api.example.com:8443/ip?key=public",
        "https://[2001:db8::1]/ip",
    ] {
        let name = format!("svc{}", settings.ip_services.len());
        settings.add_ip_service(service(&name, url)).unwrap();
    }
}

fn load_text(text: &str) -> Settings {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("config.toml");
    std::fs::write(&path, text).unwrap();
    Settings::load(&path).unwrap()
}

/// Пустой список в файле даёт встроенный geojs на месте, а не пустую карточку.
#[test]
fn an_empty_stored_list_loads_as_the_builtin_service() {
    let settings = load_text("ip_services = []\n");
    assert_eq!(settings.ip_services, vec![IpService::builtin()]);
}

#[test]
fn a_stored_list_without_the_builtin_gets_it_back_in_front() {
    let settings = load_text(
        "[[ip_services]]\nid = \"abc\"\nname = \"myip\"\nurl = \"https://api.example.com/ip\"\n",
    );
    assert_eq!(settings.ip_services.len(), 2);
    assert_eq!(settings.ip_services[0], IpService::builtin());
    assert_eq!(settings.ip_services[1].name, "myip");
}

#[test]
fn a_stored_list_with_nothing_active_switches_the_builtin_on() {
    let settings = load_text(
        "[[ip_services]]\nid = \"geojs\"\nname = \"geojs\"\nurl = \"https://get.geojs.io/v1/ip.json\"\n\
         json_field = \"ip\"\nenabled = false\nbuiltin = true\n\n\
         [[ip_services]]\nid = \"abc\"\nname = \"myip\"\nurl = \"https://api.example.com/ip\"\nenabled = false\n",
    );
    assert!(settings.ip_services[0].enabled);
    assert!(!settings.ip_services[1].enabled);
    assert_eq!(settings.active_ip_services().len(), 1);
}

/// Признак встроенного держится за идентификатором `geojs`, как на macOS: чужая
/// запись с `builtin = true` встроенной не становится, а потерянный признак у
/// самого geojs возвращается.
#[test]
fn the_builtin_flag_follows_the_geojs_id_and_nameless_entries_are_dropped() {
    let settings = load_text(
        "[[ip_services]]\nid = \"geojs\"\nname = \"geojs\"\nurl = \"https://get.geojs.io/v1/ip.json\"\n\n\
         [[ip_services]]\nid = \"abc\"\nname = \"myip\"\nurl = \"https://api.example.com/ip\"\nbuiltin = true\n\n\
         [[ip_services]]\nid = \"def\"\nname = \"\"\nurl = \"https://api.example.com/other\"\n",
    );
    assert_eq!(settings.ip_services.len(), 2);
    assert!(settings.ip_services[0].builtin);
    assert!(!settings.ip_services[1].builtin);
}

#[test]
fn the_last_active_service_cannot_be_switched_off() {
    let mut settings = Settings::default();
    assert_eq!(
        settings.set_ip_service_enabled("geojs", false),
        Err(IpServiceError::LastActive)
    );
    assert_eq!(
        IpServiceError::LastActive.to_string(),
        "Последний активный сервис выключить нельзя"
    );
    assert!(settings.ip_services[0].enabled);

    let id = settings
        .add_ip_service(service("myip", "https://api.example.com/ip"))
        .unwrap();
    settings.set_ip_service_enabled("geojs", false).unwrap();
    assert_eq!(
        settings.set_ip_service_enabled(&id, false),
        Err(IpServiceError::LastActive)
    );
    assert_eq!(settings.active_ip_services().len(), 1);
}

#[test]
fn the_builtin_service_cannot_be_removed() {
    let mut settings = Settings::default();
    settings
        .add_ip_service(service("myip", "https://api.example.com/ip"))
        .unwrap();

    assert_eq!(
        settings.remove_ip_service("geojs").unwrap_err(),
        IpServiceError::BuiltinRemoval
    );
    assert_eq!(
        IpServiceError::BuiltinRemoval.to_string(),
        "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
    );
    assert!(settings.ip_service("geojs").is_some());
}

/// Удалили единственный включённый — встроенный включается сам: охрана без
/// единого активного сервиса не смогла бы проверять адрес.
#[test]
fn removing_the_only_active_service_switches_the_builtin_back_on() {
    let mut settings = Settings::default();
    let id = settings
        .add_ip_service(service("myip", "https://api.example.com/ip"))
        .unwrap();
    settings.set_ip_service_enabled("geojs", false).unwrap();
    assert_eq!(settings.active_ip_services().len(), 1);

    let removed = settings.remove_ip_service(&id).unwrap();

    assert_eq!(removed.name, "myip");
    let active = settings.active_ip_services();
    assert_eq!(active.len(), 1);
    assert_eq!(active[0].id, "geojs");
}

/// Ручная правка файла не оставляет охрану без сервиса адреса.
#[test]
fn a_hand_edited_list_without_active_services_falls_back_to_the_builtin() {
    let mut settings = Settings::default();
    settings.ip_services.clear();
    assert_eq!(settings.active_ip_services(), vec![IpService::builtin()]);

    settings.ip_services = vec![IpService {
        enabled: false,
        ..service("myip", "https://api.example.com/ip")
    }];
    assert_eq!(settings.active_ip_services(), vec![IpService::builtin()]);
}

#[test]
fn the_secrets_file_sits_next_to_the_token() {
    let paths = Paths::rooted("/home/u".into());
    assert_eq!(
        paths.ip_service_secrets_file(),
        std::path::Path::new("/home/u/.config/weto/ip-service-secrets")
    );
    assert_eq!(
        paths.ip_service_secrets_file().parent(),
        paths.token_file().parent()
    );
}

// --- выгрузка ----------------------------------------------------------------

/// В выгрузку уходят имя, адрес, поле и заголовки: значение обычного заголовка —
/// как есть, секретного — маска. Самого секрета в настройках нет вовсе.
#[test]
fn the_export_lists_services_and_masks_secret_header_values() {
    let mut settings = Settings::default();
    let mut added = service("myip", "https://api.example.com/ip?key=public");
    added.json_field = Some("data.ip".to_string());
    added.headers = vec![
        IpServiceHeader {
            name: "Accept".to_string(),
            value: Some("application/json".to_string()),
            secret: false,
        },
        IpServiceHeader {
            name: "Authorization".to_string(),
            value: None,
            secret: true,
        },
    ];
    settings.add_ip_service(added).unwrap();

    let export = JournalExport::build(
        &settings,
        Vec::new(),
        Vec::new(),
        true,
        UNIX_EPOCH + Duration::from_secs(1_787_000_100),
        "Linux".to_string(),
    );
    let value: serde_json::Value = serde_json::from_str(&export.encoded().unwrap()).unwrap();
    let services = value["settings"]["ipServices"].as_array().unwrap();

    assert_eq!(services.len(), 2);
    assert_eq!(services[0]["name"], "geojs");
    assert_eq!(services[0]["jsonField"], "ip");
    assert_eq!(services[0]["builtin"], true);
    assert_eq!(services[0]["headers"], serde_json::json!([]));
    let mine = &services[1];
    assert_eq!(mine["url"], "https://api.example.com/ip?key=public");
    assert_eq!(mine["jsonField"], "data.ip");
    assert_eq!(mine["enabled"], true);
    assert_eq!(mine["builtin"], false);
    assert_eq!(
        mine["headers"],
        serde_json::json!([
            {"name": "Accept", "value": "application/json", "secret": false},
            {"name": "Authorization", "value": SECRET_MASK, "secret": true},
        ])
    );
    assert!(
        mine.get("id").is_none(),
        "идентификатор — внутреннее дело установки, в выгрузку он не идёт"
    );
}

/// Даже если значение секретного заголовка по ошибке оказалось в настройках, в выгрузку
/// оно не попадёт: маска ставится по признаку, а не по отсутствию значения.
#[test]
fn a_secret_value_that_leaked_into_settings_still_never_reaches_the_export() {
    let mut settings = Settings::default();
    let mut leaked = service("myip", "https://api.example.com/ip");
    leaked.id = "11111111-2222-4333-8444-555555555555".to_string();
    leaked.headers = vec![IpServiceHeader {
        name: "X-Key".to_string(),
        value: Some("секрет-не-для-выгрузки".to_string()),
        secret: true,
    }];
    settings.ip_services.push(leaked);

    let export = JournalExport::build(
        &settings,
        Vec::new(),
        Vec::new(),
        false,
        UNIX_EPOCH,
        "Linux".to_string(),
    );
    let text = export.encoded().unwrap();

    assert!(!text.contains("секрет-не-для-выгрузки"), "{text}");
    assert!(text.contains(SECRET_MASK));
}

/// Значение секретного заголовка в настройки не пишется никогда: оно живёт
/// в защищённом хранилище, а `config.toml` читает любой процесс пользователя.
#[test]
fn adding_drops_the_value_of_a_secret_header() {
    let mut settings = Settings::default();
    let mut added = service("myip", "https://api.example.com/ip");
    added.headers = vec![IpServiceHeader {
        name: "X-Key".to_string(),
        value: Some("секрет".to_string()),
        secret: true,
    }];

    settings.add_ip_service(added).unwrap();

    assert_eq!(settings.ip_service("myip").unwrap().headers[0].value, None);
}

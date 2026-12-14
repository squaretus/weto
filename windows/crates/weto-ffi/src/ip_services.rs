//! Сервисы адреса в окне Windows: строки карточки, проверка перед добавлением
//! и правки списка.
//!
//! Решений здесь нет — они в общих крейтах (`weto_core::ip_service`, методы
//! `Settings`): мост лишь соединяет их с хранилищем секретов и запросом наружу
//! и отдаёт C# готовые строки. Всё чистое: настоящие границы (Credential Manager,
//! `HttpIpChecker`) приходят параметрами, поэтому тесты идут где угодно.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use weto_config::settings::Settings;
use weto_core::ip_service::{
    answer_from_reply, consent_text, test_verdict, AddressCheck, AddressFailure, IpService,
    IpServiceHeader,
};
use weto_guard::shared_settings::SharedSettings;
use weto_sys::header_secrets::HeaderSecretStore;
use weto_sys::ip_check::IpChecking;

use crate::view::Tone;

/// Что стоит в строке сервиса, когда он активен, а адреса не назвал.
pub const NO_ANSWER_TEXT: &str = "нет ответа";

/// Заголовок так, как его ввёл пользователь: значение секретного идёт только
/// сюда и в защищённое хранилище, в настройки и в вид оно не попадает.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HeaderInput {
    pub name: String,
    #[serde(default)]
    pub value: String,
    #[serde(default)]
    pub secret: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IpServicesView {
    pub rows: Vec<IpServiceRow>,
    /// Строка «Согласие» — справа от подписи.
    pub consent: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IpServiceRow {
    pub id: String,
    pub name: String,
    /// `JSON, поле ip: <url>` / `текст: <url>` и, если есть, ` · заголовков: N`.
    pub caption: String,
    /// Последний ответ активного сервиса; `None` — проверки ещё не было.
    pub last: Option<LastAnswer>,
    pub enabled: bool,
    /// Последний активный: тумблер заблокирован.
    pub locked: bool,
    /// Встроенный не удаляется: корзины нет, место остаётся пустым.
    pub removable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LastAnswer {
    /// Адрес или `нет ответа`.
    pub text: String,
    /// Молчит: текст рисуется янтарным.
    pub silent: bool,
    pub milliseconds: Option<u64>,
}

/// Карточка по настройкам и последней проверке адреса охраны.
pub fn ip_services_view(settings: &Settings, check: Option<&AddressCheck>) -> IpServicesView {
    let active = settings
        .ip_services
        .iter()
        .filter(|service| service.enabled)
        .count();
    IpServicesView {
        rows: settings
            .ip_services
            .iter()
            .map(|service| IpServiceRow {
                id: service.id.clone(),
                name: service.name.clone(),
                caption: caption(service),
                last: last_of(service, check),
                enabled: service.enabled,
                locked: service.enabled && active == 1,
                removable: !service.builtin,
            })
            .collect(),
        consent: consent_text(settings.active_ip_services().len()),
    }
}

fn caption(service: &IpService) -> String {
    let mut text = match service.field() {
        Some(field) => format!("JSON, поле {field}: {}", service.url),
        None => format!("текст: {}", service.url),
    };
    if !service.headers.is_empty() {
        text.push_str(&format!(" · заголовков: {}", service.headers.len()));
    }
    text
}

/// Последний ответ каждого сервиса — то, что окно обновляет с тактом.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServiceLast {
    pub id: String,
    pub last: Option<LastAnswer>,
}

pub fn ip_services_last(settings: &Settings, check: Option<&AddressCheck>) -> Vec<ServiceLast> {
    settings
        .ip_services
        .iter()
        .map(|service| ServiceLast {
            id: service.id.clone(),
            last: last_of(service, check),
        })
        .collect()
}

/// Только у действующего: выключенного последняя проверка уже не касалась.
fn last_of(service: &IpService, check: Option<&AddressCheck>) -> Option<LastAnswer> {
    check
        .filter(|_| service.enabled)
        .and_then(|check| last_answer(service, check))
}

fn last_answer(service: &IpService, check: &AddressCheck) -> Option<LastAnswer> {
    let answer = check
        .answers
        .iter()
        .find(|answer| answer.name == service.name)?;
    Some(match &answer.result {
        Ok(address) => LastAnswer {
            text: address.clone(),
            silent: false,
            milliseconds: check
                .traces
                .iter()
                .find(|trace| trace.service == service.name)
                .and_then(|trace| trace.duration_milliseconds),
        },
        Err(_) => LastAnswer {
            text: NO_ANSWER_TEXT.to_string(),
            silent: true,
            milliseconds: None,
        },
    })
}

/// Итог проверки нового сервиса: сырой ответ, найденный адрес и вывод.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServiceTest {
    pub status: Option<u16>,
    pub milliseconds: u64,
    pub body: Option<String>,
    /// Текст отказа транспорта или HTTP, как в журнале.
    pub failure: Option<String>,
    /// Найденный адрес — окно выделяет его в теле.
    pub address: Option<String>,
    pub text: String,
    pub saveable: bool,
    /// Зелёный — адрес совпал с выходом; янтарный — IPv6 и «сравнить не с чем»;
    /// красный — прочее.
    pub tone: Tone,
}

/// Один запрос к новому сервису. `reference` — адрес запомненного чтения охраны.
pub fn test_service(
    checker: &dyn IpChecking,
    url: &str,
    json_field: Option<&str>,
    headers: &[HeaderInput],
    reference: Option<&str>,
) -> Result<ServiceTest, String> {
    let (service, secrets) = candidate("", url, json_field, headers);
    // Адрес — до запроса: сеть ради заведомого отказа не нужна. Правило — то же,
    // что при добавлении, поэтому проверяется самим списком, а не своей копией.
    Settings::default()
        .add_ip_service(IpService {
            name: "проверка".to_string(),
            ..service.clone()
        })
        .map_err(|error| error.to_string())?;

    let reply = checker.fetch(&service, Some(&secrets));
    let answer = answer_from_reply(service.field(), &reply);
    let verdict = test_verdict(&answer, reference);
    // Таблица тонов общая с окном GTK: совпал с выходом — зелёный; «сравнить не с чем»
    // и IPv6 — янтарный; остальное — красный.
    let tone = match (&answer, verdict.saveable, reference) {
        (Ok(_), true, Some(_)) => Tone::Guarded,
        (Ok(_), true, None) => Tone::Pending,
        (Err(AddressFailure::Ipv6), _, _) => Tone::Pending,
        _ => Tone::Killed,
    };
    Ok(ServiceTest {
        status: reply.status,
        milliseconds: reply.milliseconds,
        body: reply.body,
        failure: reply.failure,
        address: answer.ok(),
        text: verdict.text,
        saveable: verdict.saveable,
        tone,
    })
}

/// Сервис из того, что ввёл пользователь, и значения его секретных заголовков.
/// Строка заголовка без имени — забытая пустая — в сервис не попадает.
fn candidate(
    name: &str,
    url: &str,
    json_field: Option<&str>,
    headers: &[HeaderInput],
) -> (IpService, BTreeMap<String, String>) {
    let mut secrets = BTreeMap::new();
    let mut kept = Vec::new();
    for header in headers.iter().filter(|h| !h.name.trim().is_empty()) {
        let name = header.name.trim().to_string();
        if header.secret {
            if !header.value.is_empty() {
                secrets.insert(name.clone(), header.value.clone());
            }
            kept.push(IpServiceHeader {
                name,
                value: None,
                secret: true,
            });
        } else {
            kept.push(IpServiceHeader {
                name,
                value: Some(header.value.clone()),
                secret: false,
            });
        }
    }
    let service = IpService {
        id: String::new(),
        name: name.trim().to_string(),
        url: url.trim().to_string(),
        json_field: json_field
            .map(str::trim)
            .filter(|field| !field.is_empty())
            .map(str::to_string),
        headers: kept,
        enabled: true,
        builtin: false,
    };
    (service, secrets)
}

/// Новый сервис: название, адрес, поле и заголовки.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewService {
    pub name: String,
    pub url: String,
    pub json_field: Option<String>,
    pub headers: Vec<HeaderInput>,
}

/// Добавить сервис: запись — в настройки без секретных значений, значения — в защищённое
/// хранилище. Проверка «годно» — дело окна: «Сохранить» до неё неактивна.
///
/// Правка идёт мимо ревизии: список сервисов решения политики не меняет и вердикт
/// не обесценивает, следующая проверка адреса пойдёт уже по новому списку.
pub fn add_service(
    settings: &SharedSettings,
    secrets: &HeaderSecretStore,
    new: NewService,
) -> Result<(), String> {
    let (service, values) = candidate(&new.name, &new.url, new.json_field.as_deref(), &new.headers);
    let mut added = None;
    settings.edit_untracked(|s| added = Some(s.add_ip_service(service)));
    let id = added
        .expect("правка исполнена")
        .map_err(|error| error.to_string())?;

    if let Err(error) = secrets.put(&id, values) {
        // Сервис без своих секретов отвечал бы отказом на каждой проверке.
        settings.edit_untracked(|s| {
            let _ = s.remove_ip_service(&id);
        });
        return Err(error.to_string());
    }
    Ok(())
}

/// Удалить сервис вместе с его секретами.
pub fn remove_service(
    settings: &SharedSettings,
    secrets: &HeaderSecretStore,
    id: &str,
) -> Result<(), String> {
    let mut removed = None;
    settings.edit_untracked(|s| removed = Some(s.remove_ip_service(id)));
    let removed = removed
        .expect("правка исполнена")
        .map_err(|error| error.to_string())?;
    secrets
        .forget(&removed.id)
        .map_err(|error| format!("секреты сервиса не стёрлись: {error}"))
}

/// Включить или выключить; выключить последний активный нельзя.
pub fn set_service_enabled(
    settings: &SharedSettings,
    id: &str,
    enabled: bool,
) -> Result<(), String> {
    let mut outcome = None;
    settings.edit_untracked(|s| outcome = Some(s.set_ip_service_enabled(id, enabled)));
    outcome
        .expect("правка исполнена")
        .map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    use std::time::SystemTime;

    use weto_config::paths::Paths;
    use weto_core::diagnostics::GeoServiceTrace;
    use weto_core::ip_service::{
        AddressFailure, IpServiceHeader, ServiceAnswer, ServiceReply, BUILTIN_REMOVAL_TEXT,
        DUPLICATE_NAME_TEXT, INVALID_URL_TEXT, LAST_ACTIVE_TEXT,
    };
    use weto_sys::secret_store::{SecretError, SecretStoring};

    const A: &str = "203.0.113.28";
    const B: &str = "198.51.100.7";

    // --- границы-заглушки ---

    /// Запись секретов в памяти; `fail_writes` — хранилище, которое отказывает.
    #[derive(Clone, Default)]
    struct MemorySecrets {
        text: Arc<Mutex<Option<String>>>,
        fail_writes: bool,
    }

    impl SecretStoring for MemorySecrets {
        fn load(&self) -> Result<Option<String>, SecretError> {
            Ok(self.text.lock().unwrap().clone())
        }
        fn save(&self, token: &str) -> Result<(), SecretError> {
            if self.fail_writes {
                return Err(SecretError::Write("отказ хранилища".to_string()));
            }
            *self.text.lock().unwrap() = Some(token.to_string());
            Ok(())
        }
        fn delete(&self) -> Result<(), SecretError> {
            if self.fail_writes {
                return Err(SecretError::Write("отказ хранилища".to_string()));
            }
            *self.text.lock().unwrap() = None;
            Ok(())
        }
    }

    fn store(memory: &MemorySecrets) -> HeaderSecretStore {
        HeaderSecretStore::new(Box::new(memory.clone()))
    }

    /// Что спросили у проверки: сервис и значения секретных заголовков от вызывающего.
    type Asked = (IpService, Option<BTreeMap<String, String>>);

    /// Проверка адреса, отвечающая заранее заданным ответом и помнящая, что у неё спросили.
    struct FakeChecker {
        reply: ServiceReply,
        seen: Mutex<Vec<Asked>>,
    }

    impl FakeChecker {
        fn replying(status: Option<u16>, body: Option<&str>, failure: Option<&str>) -> FakeChecker {
            FakeChecker {
                reply: ServiceReply {
                    status,
                    milliseconds: 184,
                    body: body.map(str::to_string),
                    failure: failure.map(str::to_string),
                },
                seen: Mutex::new(Vec::new()),
            }
        }
    }

    impl IpChecking for FakeChecker {
        fn check(&self, _services: &[IpService]) -> AddressCheck {
            unreachable!("окно спрашивает один сервис, а не весь список")
        }
        fn fetch(
            &self,
            service: &IpService,
            secrets: Option<&BTreeMap<String, String>>,
        ) -> ServiceReply {
            self.seen
                .lock()
                .unwrap()
                .push((service.clone(), secrets.cloned()));
            self.reply.clone()
        }
    }

    fn shared_settings() -> (tempfile::TempDir, Arc<SharedSettings>, Paths) {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::windows_under(&home.path().join("Roaming"), &home.path().join("Local"));
        let settings = SharedSettings::load(&paths);
        (home, settings, paths)
    }

    fn header(name: &str, value: &str, secret: bool) -> HeaderInput {
        HeaderInput {
            name: name.to_string(),
            value: value.to_string(),
            secret,
        }
    }

    fn new_service(name: &str, headers: Vec<HeaderInput>) -> NewService {
        NewService {
            name: name.to_string(),
            url: format!("https://{name}.example/ip"),
            json_field: Some("data.ip".to_string()),
            headers,
        }
    }

    fn settings_with(services: &[(&str, bool)]) -> Settings {
        let mut settings = Settings::default();
        for (name, enabled) in services {
            let id = settings
                .add_ip_service(IpService {
                    id: String::new(),
                    name: name.to_string(),
                    url: format!("https://{name}.example/ip"),
                    json_field: None,
                    headers: vec![],
                    enabled: true,
                    builtin: false,
                })
                .unwrap();
            if !enabled {
                settings.set_ip_service_enabled(&id, false).unwrap();
            }
        }
        settings
    }

    fn answered(name: &str, address: &str) -> ServiceAnswer {
        ServiceAnswer {
            name: name.to_string(),
            result: Ok(address.to_string()),
        }
    }

    fn trace(name: &str, milliseconds: u64) -> GeoServiceTrace {
        GeoServiceTrace {
            service: name.to_string(),
            url: String::new(),
            http_status: Some(200),
            duration_milliseconds: Some(milliseconds),
            body: None,
            failure: None,
            phases: None,
            from_cache: false,
            cache_age_seconds: None,
        }
    }

    // --- карточка ---

    #[test]
    fn a_fresh_install_shows_the_builtin_service_locked_and_without_a_trash_can() {
        let view = ip_services_view(&Settings::default(), None);

        assert_eq!(view.rows.len(), 1);
        let row = &view.rows[0];
        assert_eq!(row.id, "geojs");
        assert_eq!(row.name, "geojs");
        assert_eq!(
            row.caption,
            "JSON, поле ip: https://get.geojs.io/v1/ip.json"
        );
        assert!(row.enabled && row.locked && !row.removable);
        assert_eq!(row.last, None);
        assert_eq!(view.consent, "нужен ответ единственного сервиса");
    }

    #[test]
    fn the_caption_tells_a_text_service_and_counts_headers() {
        let mut settings = Settings::default();
        settings
            .add_ip_service(IpService {
                id: String::new(),
                name: "myip".to_string(),
                url: "https://myip.example/ip".to_string(),
                json_field: Some("  ".to_string()),
                headers: vec![
                    IpServiceHeader {
                        name: "X-Api-Key".to_string(),
                        value: None,
                        secret: true,
                    },
                    IpServiceHeader {
                        name: "Accept".to_string(),
                        value: Some("text/plain".to_string()),
                        secret: false,
                    },
                ],
                enabled: true,
                builtin: false,
            })
            .unwrap();

        let view = ip_services_view(&settings, None);

        assert_eq!(
            view.rows[1].caption,
            "текст: https://myip.example/ip · заголовков: 2"
        );
        assert!(view.rows[1].removable);
        assert_eq!(view.consent, "оба сервиса, один и тот же адрес");
    }

    #[test]
    fn only_the_last_active_service_is_locked() {
        let settings = settings_with(&[("myip", true), ("whoami", false)]);

        let view = ip_services_view(&settings, None);
        let locked: Vec<(&str, bool)> = view
            .rows
            .iter()
            .map(|row| (row.name.as_str(), row.locked))
            .collect();
        // geojs и myip активны — блокировать некого; выключенный не блокируется никогда.
        assert_eq!(
            locked,
            [("geojs", false), ("myip", false), ("whoami", false)]
        );

        let mut one_left = settings.clone();
        one_left.set_ip_service_enabled("geojs", false).unwrap();
        let view = ip_services_view(&one_left, None);
        let locked: Vec<(&str, bool)> = view
            .rows
            .iter()
            .map(|row| (row.name.as_str(), row.locked))
            .collect();
        assert_eq!(
            locked,
            [("geojs", false), ("myip", true), ("whoami", false)]
        );
    }

    #[test]
    fn rows_carry_the_last_answer_and_mark_a_silent_service() {
        let settings = settings_with(&[("myip", true), ("whoami", false)]);
        let check = AddressCheck {
            answers: vec![
                answered("geojs", A),
                ServiceAnswer {
                    name: "myip".to_string(),
                    result: Err(AddressFailure::Http(500)),
                },
                // Выключили уже после проверки — его ответ показывать нечем.
                answered("whoami", B),
            ],
            traces: vec![
                trace("geojs", 142),
                trace("myip", 5000),
                trace("whoami", 96),
            ],
            checked_at: SystemTime::UNIX_EPOCH,
        };

        let view = ip_services_view(&settings, Some(&check));

        assert_eq!(
            view.rows[0].last,
            Some(LastAnswer {
                text: A.to_string(),
                silent: false,
                milliseconds: Some(142)
            })
        );
        assert_eq!(
            view.rows[1].last,
            Some(LastAnswer {
                text: NO_ANSWER_TEXT.to_string(),
                silent: true,
                milliseconds: None
            })
        );
        assert_eq!(view.rows[2].last, None);
    }

    #[test]
    fn the_view_has_no_secret_values_and_uses_camel_case() {
        let json = serde_json::to_value(ip_services_view(&Settings::default(), None)).unwrap();

        let row = &json["rows"][0];
        for key in [
            "id",
            "name",
            "caption",
            "last",
            "enabled",
            "locked",
            "removable",
        ] {
            assert!(row.get(key).is_some(), "нет ключа {key}: {row}");
        }
        assert!(json.get("consent").is_some());
    }

    // --- проверка при добавлении ---

    fn run_test(
        checker: &FakeChecker,
        headers: &[HeaderInput],
        reference: Option<&str>,
    ) -> Result<ServiceTest, String> {
        test_service(
            checker,
            "https://myip.example/ip",
            Some("ip"),
            headers,
            reference,
        )
    }

    #[test]
    fn a_service_naming_the_reference_address_may_be_saved() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"ip":"203.0.113.28"}"#), None);

        let test = run_test(&checker, &[], Some(A)).unwrap();

        assert_eq!(test.status, Some(200));
        assert_eq!(test.milliseconds, 184);
        assert_eq!(test.body.as_deref(), Some(r#"{"ip":"203.0.113.28"}"#));
        assert_eq!(test.address.as_deref(), Some(A));
        assert_eq!(
            test.text,
            "Адрес 203.0.113.28 совпадает с текущим адресом выхода"
        );
        assert!(test.saveable);
        assert_eq!(test.tone, Tone::Guarded);
    }

    #[test]
    fn without_a_reference_the_service_may_still_be_saved() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"ip":"203.0.113.28"}"#), None);

        let test = run_test(&checker, &[], None).unwrap();

        assert!(test.saveable);
        assert_eq!(
            test.tone,
            Tone::Pending,
            "«сравнить не с чем» — янтарный, как в окне GTK: зелёный бывает только у совпавшего адреса"
        );
        assert!(test.text.contains("Сравнить не с чем"));
    }

    #[test]
    fn another_exit_address_cannot_be_saved() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"ip":"198.51.100.7"}"#), None);

        let test = run_test(&checker, &[], Some(A)).unwrap();

        assert!(!test.saveable);
        assert_eq!(test.tone, Tone::Killed);
        assert_eq!(test.address.as_deref(), Some(B));
        assert!(test.text.starts_with("Сервис назвал 198.51.100.7"));
    }

    #[test]
    fn an_ipv6_answer_is_amber_and_not_saveable() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"ip":"2001:db8::1"}"#), None);

        let test = run_test(&checker, &[], Some(A)).unwrap();

        assert!(!test.saveable);
        assert_eq!(test.tone, Tone::Pending);
        assert_eq!(test.address, None);
        assert_eq!(test.text, AddressFailure::Ipv6.display_text());
    }

    #[test]
    fn a_refusal_and_a_dead_network_keep_the_raw_reply_and_are_red() {
        let refused = FakeChecker::replying(
            Some(401),
            Some(r#"{"error":"invalid api key"}"#),
            Some("HTTP 401"),
        );
        let test = run_test(&refused, &[], Some(A)).unwrap();
        assert_eq!(test.text, "Сервис отказал: 401");
        assert_eq!(test.body.as_deref(), Some(r#"{"error":"invalid api key"}"#));
        assert_eq!((test.saveable, test.tone), (false, Tone::Killed));

        let dead = FakeChecker::replying(None, None, Some("таймаут запроса"));
        let test = run_test(&dead, &[], Some(A)).unwrap();
        assert_eq!(test.status, None);
        assert_eq!(test.failure.as_deref(), Some("таймаут запроса"));
        assert_eq!(test.text, "Сервис не ответил: таймаут запроса");
        assert!(!test.saveable);
    }

    #[test]
    fn a_missing_field_names_the_path() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"other":"x"}"#), None);

        let test = test_service(
            &checker,
            "https://myip.example/ip",
            Some("data.ip"),
            &[],
            None,
        )
        .unwrap();

        assert_eq!(test.text, "В ответе нет поля data.ip");
        assert!(!test.saveable);
    }

    #[test]
    fn the_request_carries_plain_values_and_the_typed_secrets_but_stores_nothing() {
        let checker = FakeChecker::replying(Some(200), Some(r#"{"ip":"203.0.113.28"}"#), None);
        let headers = [
            header("Accept", "text/plain", false),
            header("X-Api-Key", "k-123", true),
            header("  ", "забытая пустая строка", false),
        ];

        run_test(&checker, &headers, None).unwrap();

        let seen = checker.seen.lock().unwrap();
        let (service, secrets) = &seen[0];
        assert_eq!(service.url, "https://myip.example/ip");
        assert_eq!(service.field(), Some("ip"));
        assert_eq!(
            service.headers,
            vec![
                IpServiceHeader {
                    name: "Accept".to_string(),
                    value: Some("text/plain".to_string()),
                    secret: false
                },
                IpServiceHeader {
                    name: "X-Api-Key".to_string(),
                    value: None,
                    secret: true
                },
            ]
        );
        assert_eq!(
            secrets.as_ref().unwrap(),
            &BTreeMap::from([("X-Api-Key".to_string(), "k-123".to_string())])
        );
    }

    #[test]
    fn an_address_that_is_not_http_is_refused_before_any_request() {
        let checker = FakeChecker::replying(Some(200), Some(A), None);

        let outcome = test_service(&checker, "ftp://myip.example", None, &[], None);

        assert_eq!(outcome, Err(INVALID_URL_TEXT.to_string()));
        assert!(checker.seen.lock().unwrap().is_empty());
    }

    // --- правка списка ---

    #[test]
    fn an_added_service_keeps_secret_values_out_of_the_settings_file() {
        let (_home, settings, paths) = shared_settings();
        let memory = MemorySecrets::default();
        let revision = settings.current().revision;

        add_service(
            &settings,
            &store(&memory),
            new_service(
                "myip",
                vec![
                    header("Accept", "text/plain", false),
                    header("X-Api-Key", "k-123", true),
                ],
            ),
        )
        .unwrap();

        let saved = Settings::load(&paths.settings_file()).unwrap();
        let added = saved.ip_service("myip").unwrap();
        assert!(added.enabled && !added.builtin);
        assert_eq!(
            added.headers,
            vec![
                IpServiceHeader {
                    name: "Accept".to_string(),
                    value: Some("text/plain".to_string()),
                    secret: false
                },
                IpServiceHeader {
                    name: "X-Api-Key".to_string(),
                    value: None,
                    secret: true
                },
            ]
        );
        let file = std::fs::read_to_string(paths.settings_file()).unwrap();
        assert!(!file.contains("k-123"), "секрет попал в настройки");
        assert_eq!(
            store(&memory).values_of(&added.id),
            BTreeMap::from([("X-Api-Key".to_string(), "k-123".to_string())])
        );
        assert_eq!(
            settings.current().revision,
            revision,
            "список сервисов вердикт не обесценивает"
        );
    }

    #[test]
    fn a_refused_service_leaves_neither_a_record_nor_secrets() {
        let (_home, settings, _paths) = shared_settings();
        let memory = MemorySecrets::default();

        let outcome = add_service(
            &settings,
            &store(&memory),
            new_service("GEOJS", vec![header("X-Api-Key", "k", true)]),
        );

        assert_eq!(outcome, Err(DUPLICATE_NAME_TEXT.to_string()));
        assert_eq!(settings.current().ip_services.len(), 1);
        assert_eq!(*memory.text.lock().unwrap(), None);
    }

    #[test]
    fn a_service_whose_secrets_were_not_stored_is_rolled_back() {
        let (_home, settings, _paths) = shared_settings();
        let memory = MemorySecrets {
            fail_writes: true,
            ..MemorySecrets::default()
        };

        let outcome = add_service(
            &settings,
            &store(&memory),
            new_service("myip", vec![header("X-Api-Key", "k", true)]),
        );

        assert!(outcome.is_err());
        assert!(
            settings.current().ip_service("myip").is_none(),
            "сервис без своих секретов отвечал бы отказом на каждой проверке"
        );
    }

    #[test]
    fn removing_a_service_forgets_its_secrets_and_spares_the_rest() {
        let (_home, settings, _paths) = shared_settings();
        let memory = MemorySecrets::default();
        for name in ["myip", "whoami"] {
            add_service(
                &settings,
                &store(&memory),
                new_service(name, vec![header("X-Api-Key", name, true)]),
            )
            .unwrap();
        }
        let myip = settings.current().ip_service("myip").unwrap().id.clone();
        let whoami = settings.current().ip_service("whoami").unwrap().id.clone();

        remove_service(&settings, &store(&memory), &myip).unwrap();

        assert!(settings.current().ip_service("myip").is_none());
        assert!(store(&memory).values_of(&myip).is_empty());
        assert_eq!(store(&memory).values_of(&whoami).len(), 1);
    }

    #[test]
    fn the_builtin_service_cannot_be_removed() {
        let (_home, settings, _paths) = shared_settings();

        let outcome = remove_service(&settings, &store(&MemorySecrets::default()), "geojs");

        assert_eq!(outcome, Err(BUILTIN_REMOVAL_TEXT.to_string()));
    }

    #[test]
    fn the_last_active_service_cannot_be_switched_off() {
        let (_home, settings, _paths) = shared_settings();
        let revision = settings.current().revision;

        assert_eq!(
            set_service_enabled(&settings, "geojs", false),
            Err(LAST_ACTIVE_TEXT.to_string())
        );

        add_service(
            &settings,
            &store(&MemorySecrets::default()),
            new_service("myip", vec![]),
        )
        .unwrap();
        assert_eq!(set_service_enabled(&settings, "geojs", false), Ok(()));
        assert!(!settings.current().ip_service("geojs").unwrap().enabled);
        assert_eq!(settings.current().revision, revision);
    }
}

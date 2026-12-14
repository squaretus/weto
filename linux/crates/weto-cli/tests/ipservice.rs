//! `weto ipservice`: список сервисов адреса, добавление с проверкой, включение,
//! выключение и удаление. Проверка при добавлении ipinfo не касается.
//!
//! Данные придуманы: адреса из документационных диапазонов, домены `example`.

mod support;

use std::os::unix::fs::PermissionsExt;
use std::time::Duration;

use support::{now, Bench};
use weto_cli::status;
use weto_config::settings::Settings;
use weto_core::geo::{ConfirmSource, GeoReading};
use weto_core::guard_machine::GuardPhase;
use weto_core::ip_service::{AddressCheck, AddressFailure, ServiceAnswer};
use weto_guard::controller::GuardSnapshot;
use weto_sys::header_secrets::HeaderSecretStore;
use weto_sys::secret_store::FileSecretStore;

const MYIP: &str = "https://myip.example.com/ip";
const BUILTIN: &str = "https://get.geojs.io/v1/ip.json";
const ADDRESS: &str = "203.0.113.28";

fn secrets(bench: &Bench) -> HeaderSecretStore {
    HeaderSecretStore::new(Box::new(FileSecretStore::new(
        bench.ctx.paths.ip_service_secrets_file(),
    )))
}

/// Секретные значения, с которыми ушёл последний запрос на этот адрес. Опорный адрес
/// спрашивает действующие сервисы целиком (в настоящей границе — со своими
/// секретами), поэтому запрос без значений здесь не в счёт.
fn sent_to(bench: &Bench, url: &str) -> std::collections::BTreeMap<String, String> {
    bench
        .ip
        .fetched()
        .into_iter()
        .rev()
        .find(|(fetched, secrets)| fetched == url && !secrets.is_empty())
        .map(|(_, secrets)| secrets)
        .expect("запрос на этот адрес уходил")
}

fn names(settings: &Settings) -> Vec<(String, bool)> {
    settings
        .ip_services
        .iter()
        .map(|service| (service.name.clone(), service.enabled))
        .collect()
}

/// Охрана «запущена» и помнит адрес выхода.
fn guard_is_running(bench: &Bench, check: Option<AddressCheck>) {
    let snapshot = GuardSnapshot {
        phase: GuardPhase::Protected(GeoReading {
            ip: ADDRESS.to_string(),
            primary_country: "KZ".to_string(),
            confirmed_country: Some("KZ".to_string()),
            confirm_source: Some(ConfirmSource::Freeipapi),
        }),
        address_check: check,
        probed_at: Some(now() - Duration::from_secs(2)),
        ..GuardSnapshot::default()
    };
    let file = status::build(&snapshot, &bench.settings(), 4100, now(), None);
    status::write(&bench.ctx.paths.status_file(), &file).unwrap();
    *bench.processes.alive.lock().unwrap() = vec![4100];
}

// --- add ------------------------------------------------------------------------

/// Сервис назвал тот же адрес, что и действующие сервисы: добавлен и включён,
/// на экране — код, время, тело и вывод проверки.
#[test]
fn a_service_that_names_the_current_address_is_added_and_enabled() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, "203.0.113.28\n");

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 0, "{}", output.err);
    assert!(output.out.contains("200"), "{}", output.out);
    assert!(output.out.contains("41 мс"), "{}", output.out);
    assert!(
        output.out.contains("203.0.113.28"),
        "тело ответа: {}",
        output.out
    );
    assert!(
        output
            .out
            .contains("Адрес 203.0.113.28 совпадает с текущим адресом выхода"),
        "{}",
        output.out
    );
    assert!(
        output.out.contains("Сервис myip добавлен и включён."),
        "{}",
        output.out
    );
    assert_eq!(
        names(&bench.settings()),
        vec![("geojs".to_string(), true), ("myip".to_string(), true)]
    );
    assert_eq!(bench.geo.calls(), 0, "ipinfo проверка не касается");
}

/// Опора — запомненный адрес работающей охраны, а не ответ действующих сервисов.
#[test]
fn the_reference_is_the_address_the_running_guard_remembers() {
    let bench = Bench::new();
    guard_is_running(&bench, None);
    // Действующий сервис сейчас называет другой адрес: с ним сравнивать нельзя.
    bench.ip.replies.lock().unwrap().clear();
    bench.ip.answers(BUILTIN, r#"{"ip":"198.51.100.7"}"#);
    bench.ip.answers(MYIP, ADDRESS);

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    assert!(output.out.contains("совпадает с текущим адресом выхода"));
}

#[test]
fn a_service_that_names_another_address_is_refused() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, "198.51.100.7");

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 1);
    assert!(
        output.out.contains(
            "Сервис назвал 198.51.100.7, текущий адрес выхода — 203.0.113.28. Провайдер \
             выпускает этот сервис другим выходом: с ним цели вставали бы на паузу \
             при исправном VPN"
        ),
        "{}",
        output.out
    );
    assert!(output.err.contains("Сервис не добавлен."), "{}", output.err);
    assert_eq!(names(&bench.settings()), vec![("geojs".to_string(), true)]);
}

/// Выход ещё никто не назвал — сравнивать не с чем, но сохранить можно.
#[test]
fn without_a_reference_the_service_is_added_anyway() {
    let bench = Bench::new();
    bench.ip.replies.lock().unwrap().clear();
    bench.ip.answers(MYIP, "198.51.100.7");

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    assert!(
        output
            .out
            .contains("Адрес 198.51.100.7. Сравнить не с чем — адрес выхода ещё не проверен"),
        "{}",
        output.out
    );
    assert_eq!(bench.settings().ip_services.len(), 2);
}

#[test]
fn an_ipv6_answer_is_refused_with_the_hint() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, "2001:db8::7");

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 1);
    assert!(
        output
            .out
            .contains("Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4."),
        "{}",
        output.out
    );
    assert_eq!(bench.settings().ip_services.len(), 1);
}

#[test]
fn a_missing_field_is_named() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, r#"{"ip":"203.0.113.28"}"#);

    let output = bench.run(&["ipservice", "add", "myip", MYIP, "--field", "data.ip"]);

    assert_eq!(output.code, 1);
    assert!(
        output.out.contains("В ответе нет поля data.ip"),
        "{}",
        output.out
    );
    assert_eq!(bench.settings().ip_services.len(), 1);
}

#[test]
fn a_field_path_picks_the_address_out_of_json() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, r#"{"data":{"ip":"203.0.113.28"}}"#);

    let output = bench.run(&["ipservice", "add", "myip", MYIP, "--field", "data.ip"]);

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    let saved = bench.settings();
    assert_eq!(
        saved.ip_service("myip").unwrap().json_field.as_deref(),
        Some("data.ip")
    );
}

#[test]
fn a_json_answer_without_a_field_is_not_an_address() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, r#"{"ip":"203.0.113.28"}"#);

    let output = bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(output.code, 1);
    assert!(
        output.out.contains(
            "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле с адресом"
        ),
        "{}",
        output.out
    );
}

#[test]
fn an_http_refusal_and_a_silent_service_are_named() {
    let bench = Bench::new();
    bench.ip.answers_with_status(MYIP, 401, "denied");
    let refused = bench.run(&["ipservice", "add", "myip", MYIP]);
    assert_eq!(refused.code, 1);
    assert!(
        refused.out.contains("Сервис отказал: 401"),
        "{}",
        refused.out
    );

    let silent = bench.run(&["ipservice", "add", "other", "https://other.example.com/ip"]);
    assert_eq!(silent.code, 1);
    assert!(
        silent.out.contains("Сервис не ответил: таймаут запроса"),
        "{}",
        silent.out
    );
    assert_eq!(bench.settings().ip_services.len(), 1);
}

#[test]
fn a_duplicate_name_is_refused_before_any_request() {
    let bench = Bench::new();
    let output = bench.run(&["ipservice", "add", "GeoJS", MYIP]);

    assert_eq!(output.code, 1);
    assert!(
        output.err.contains("Сервис с таким именем уже есть"),
        "{}",
        output.err
    );
    assert!(bench.ip.fetched().is_empty(), "сеть не трогалась");
}

// --- секретные заголовки -----------------------------------------------------------

/// Значение секретного заголовка идёт запросу и в защищённую запись, а в настройки,
/// на экран и в подсказки — никогда.
#[test]
fn a_secret_header_value_reaches_the_request_and_only_the_secret_file() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);

    let output = bench.run_with_input(
        &[
            "ipservice",
            "add",
            "myip",
            MYIP,
            "--header",
            "Accept=text/plain",
            "--secret-header",
            "X-Access-Key",
        ],
        "k3y-value-77\n",
    );

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    let sent = sent_to(&bench, MYIP);
    assert_eq!(
        sent.get("X-Access-Key").map(String::as_str),
        Some("k3y-value-77")
    );

    let saved = bench.settings();
    let service = saved.ip_service("myip").unwrap();
    assert_eq!(service.headers.len(), 2);
    assert_eq!(service.headers[0].value.as_deref(), Some("text/plain"));
    assert!(service.headers[1].secret);
    assert_eq!(service.headers[1].value, None);
    let config = std::fs::read_to_string(bench.ctx.paths.settings_file()).unwrap();
    assert!(!config.contains("k3y-value-77"), "в настройках: {config}");

    assert_eq!(
        secrets(&bench)
            .values_of(&service.id)
            .get("X-Access-Key")
            .map(String::as_str),
        Some("k3y-value-77")
    );
    let mode = std::fs::metadata(bench.ctx.paths.ip_service_secrets_file())
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o600);
    assert!(!output.out.contains("k3y-value-77"));
    assert!(!output.err.contains("k3y-value-77"));
}

/// Значения читаются по строке на флаг, в порядке флагов.
#[test]
fn secret_values_are_read_one_line_per_flag_in_order() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);

    let output = bench.run_with_input(
        &[
            "ipservice",
            "add",
            "myip",
            MYIP,
            "--secret-header",
            "X-One",
            "--secret-header",
            "X-Two",
        ],
        "first\nsecond\n",
    );

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    let id = bench.settings().ip_service("myip").unwrap().id.clone();
    let stored = secrets(&bench).values_of(&id);
    assert_eq!(stored.get("X-One").map(String::as_str), Some("first"));
    assert_eq!(stored.get("X-Two").map(String::as_str), Some("second"));
}

/// Не хватило строк на стандартном вводе — это неверный вызов, а не пустое значение.
#[test]
fn a_missing_secret_line_is_a_usage_error() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);

    let output = bench.run_with_input(
        &["ipservice", "add", "myip", MYIP, "--secret-header", "X-One"],
        "",
    );

    assert_eq!(output.code, 2);
    assert!(output.err.contains("X-One"), "{}", output.err);
    assert_eq!(bench.settings().ip_services.len(), 1);
}

/// Отказанный сервис секретов после себя не оставляет.
#[test]
fn a_refused_service_leaves_no_secret_behind() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, "198.51.100.7");

    bench.run_with_input(
        &["ipservice", "add", "myip", MYIP, "--secret-header", "X-One"],
        "hidden\n",
    );

    assert!(!bench.ctx.paths.ip_service_secrets_file().exists());
}

#[test]
fn removing_a_service_forgets_its_secrets() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run_with_input(
        &["ipservice", "add", "myip", MYIP, "--secret-header", "X-One"],
        "hidden\n",
    );
    assert!(bench.ctx.paths.ip_service_secrets_file().exists());

    let output = bench.run(&["ipservice", "remove", "myip"]);

    assert_eq!(output.code, 0, "{}", output.err);
    assert_eq!(names(&bench.settings()), vec![("geojs".to_string(), true)]);
    assert!(!bench.ctx.paths.ip_service_secrets_file().exists());
}

/// Системная установка, команду дал не root: подсказка называет команду,
/// а значений заголовков в ней нет.
#[test]
fn the_sudo_hint_never_carries_header_values() {
    let bench = Bench::new().with_system_install();

    let output = bench.run(&[
        "ipservice",
        "add",
        "myip",
        MYIP,
        "--header",
        "Authorization=Bearer-abc123",
        "--secret-header",
        "X-Key",
    ]);

    assert_eq!(output.code, 1);
    assert!(
        output.err.contains("sudo weto ipservice add myip"),
        "{}",
        output.err
    );
    assert!(!output.err.contains("abc123"), "{}", output.err);
}

// --- test, on, off, remove ------------------------------------------------------------

#[test]
fn test_checks_an_existing_service_with_its_stored_secrets() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run_with_input(
        &["ipservice", "add", "myip", MYIP, "--secret-header", "X-One"],
        "hidden\n",
    );

    let output = bench.run(&["ipservice", "test", "myip"]);

    assert_eq!(output.code, 0, "{}{}", output.out, output.err);
    assert!(
        output.out.contains("совпадает с текущим адресом выхода"),
        "{}",
        output.out
    );
    assert_eq!(
        sent_to(&bench, MYIP).get("X-One").map(String::as_str),
        Some("hidden")
    );

    let unknown = bench.run(&["ipservice", "test", "nothing"]);
    assert_eq!(unknown.code, 1);
    assert!(
        unknown.err.contains("Такого сервиса нет"),
        "{}",
        unknown.err
    );
}

#[test]
fn off_and_on_switch_a_service_but_the_last_active_stays() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run(&["ipservice", "add", "myip", MYIP]);

    assert_eq!(bench.run(&["ipservice", "off", "geojs"]).code, 0);
    assert_eq!(
        names(&bench.settings()),
        vec![("geojs".to_string(), false), ("myip".to_string(), true)]
    );

    let last = bench.run(&["ipservice", "off", "myip"]);
    assert_eq!(last.code, 1);
    assert!(
        last.err
            .contains("Последний активный сервис выключить нельзя"),
        "{}",
        last.err
    );

    assert_eq!(bench.run(&["ipservice", "on", "geojs"]).code, 0);
    assert_eq!(
        names(&bench.settings()),
        vec![("geojs".to_string(), true), ("myip".to_string(), true)]
    );
}

#[test]
fn the_builtin_service_cannot_be_removed() {
    let bench = Bench::new();

    let output = bench.run(&["ipservice", "remove", "geojs"]);

    assert_eq!(output.code, 1);
    assert!(
        output.err.contains(
            "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис"
        ),
        "{}",
        output.err
    );
}

/// Правка списка вердикт не обесценивает: ревизия настроек не растёт.
#[test]
fn editing_the_list_does_not_raise_the_settings_revision() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    let before = bench.run(&["timeout", "show"]);
    assert_eq!(before.code, 0);
    let revision = bench.settings().revision;

    bench.run(&["ipservice", "add", "myip", MYIP]);
    bench.run(&["ipservice", "off", "geojs"]);
    bench.run(&["ipservice", "remove", "myip"]);

    assert_eq!(bench.settings().revision, revision);
}

// --- list --------------------------------------------------------------------------------

#[test]
fn list_shows_a_line_per_service_and_the_consent() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run_with_input(
        &[
            "ipservice",
            "add",
            "myip",
            MYIP,
            "--header",
            "Accept=text/plain",
            "--secret-header",
            "X-One",
        ],
        "hidden\n",
    );
    bench.run(&["ipservice", "off", "geojs"]);

    let output = bench.run(&["ipservice", "list"]);

    assert_eq!(output.code, 0, "{}", output.err);
    let lines: Vec<&str> = output.out.lines().collect();
    assert_eq!(
        lines,
        vec![
            "выкл  geojs  https://get.geojs.io/v1/ip.json  поле ip",
            "вкл   myip   https://myip.example.com/ip  весь ответ  заголовков: 2",
            "Согласие: нужен ответ единственного сервиса",
        ]
    );
    assert!(!output.out.contains("hidden"));
}

/// Охрана запущена и знает, что назвал каждый сервис, — последний адрес в строке.
#[test]
fn list_names_the_last_address_of_each_service_when_the_guard_runs() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run(&["ipservice", "add", "myip", MYIP]);
    guard_is_running(
        &bench,
        Some(AddressCheck {
            answers: vec![
                ServiceAnswer {
                    name: "geojs".to_string(),
                    result: Ok(ADDRESS.to_string()),
                },
                ServiceAnswer {
                    name: "myip".to_string(),
                    result: Err(AddressFailure::Network("таймаут запроса".to_string())),
                },
            ],
            traces: Vec::new(),
            checked_at: now(),
        }),
    );

    let output = bench.run(&["ipservice", "list"]);

    let lines: Vec<&str> = output.out.lines().collect();
    assert!(
        lines[0].ends_with("поле ip  203.0.113.28"),
        "{}",
        output.out
    );
    assert!(lines[1].ends_with("весь ответ"), "{}", output.out);
    assert_eq!(
        *lines.last().unwrap(),
        "Согласие: оба сервиса, один и тот же адрес"
    );
}

// --- status ----------------------------------------------------------------------------------

#[test]
fn status_names_the_active_services_and_the_last_address_check() {
    let bench = Bench::new();
    bench.ip.answers(MYIP, ADDRESS);
    bench.run(&["ipservice", "add", "myip", MYIP]);
    guard_is_running(
        &bench,
        Some(AddressCheck {
            answers: vec![
                ServiceAnswer {
                    name: "geojs".to_string(),
                    result: Ok(ADDRESS.to_string()),
                },
                ServiceAnswer {
                    name: "myip".to_string(),
                    result: Err(AddressFailure::Network("таймаут запроса".to_string())),
                },
            ],
            traces: Vec::new(),
            checked_at: now(),
        }),
    );

    let text = bench.run(&["status"]);
    assert_eq!(text.code, 0, "{}", text.err);
    assert!(text.out.contains("Сервисы:  geojs, myip\n"), "{}", text.out);
    assert!(
        text.out.contains("Адрес:    myip не ответил\n"),
        "{}",
        text.out
    );

    let json = bench.run(&["status", "--json"]);
    let value: serde_json::Value = serde_json::from_str(&json.out).unwrap();
    assert_eq!(value["ipServices"], serde_json::json!(["geojs", "myip"]));
    assert_eq!(value["addressCheck"]["outcome"], "insufficient");
    assert_eq!(value["addressCheck"]["answers"][0]["address"], ADDRESS);
    assert_eq!(
        value["addressCheck"]["answers"][1]["failure"],
        "Сервис не ответил: таймаут запроса"
    );
}

// --- аргументы ------------------------------------------------------------------------------------

#[test]
fn bad_arguments_exit_with_two() {
    let bench = Bench::new();

    for words in [
        &["ipservice", "add", "only-a-name"][..],
        &["ipservice", "add", "myip", MYIP, "--field"],
        &["ipservice", "add", "myip", MYIP, "--header", "no-equals"],
        &["ipservice", "add", "myip", MYIP, "--bogus", "x"],
        &["ipservice", "on"],
        &["ipservice", "off", "a", "b"],
        &["ipservice", "list", "extra"],
        &["ipservice", "frobnicate"],
    ] {
        let output = bench.run(words);
        assert_eq!(output.code, 2, "{words:?}: {}", output.err);
    }
}

#[test]
fn help_describes_the_object() {
    let bench = Bench::new();

    let object = bench.run(&["ipservice", "help"]);
    assert_eq!(object.code, 0);
    assert!(
        object.out.contains("weto ipservice add <имя> <url>"),
        "{}",
        object.out
    );
    assert!(object.out.contains("--secret-header"), "{}", object.out);

    let general = bench.run(&["help"]);
    assert!(general.out.contains("weto ipservice"), "{}", general.out);
}

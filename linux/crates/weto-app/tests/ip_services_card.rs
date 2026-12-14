//! Карточка «Сервисы адреса» на настоящем окне настроек — порт `IPServicesCard`
//! с macOS, вариант А мокапа.
//!
//! Окно строится тем же кодом, что и в продукте. Сеть подменена фейком
//! `IpChecking` (запрос одного сервиса), а состояние охраны — закреплённым
//! снимком: ни того, ни другого настоящее окно в тесте не получит.
//! Отдельным файлом — отдельным процессом: GTK поднимается один раз.

use std::collections::{BTreeMap, VecDeque};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use gtk4::glib::MainContext;
use gtk4::prelude::*;
use gtk4::{Application, Button, Entry, Label, Switch, ToggleButton, Widget};

use weto_app::settings_window;
use weto_app::state::AppState;
use weto_config::paths::Paths;
use weto_core::geo::GeoReading;
use weto_core::guard_machine::GuardPhase;
use weto_core::ip_service::{
    self, AddressCheck, AddressFailure, IpService, IpServiceHeader, ServiceAnswer, ServiceReply,
    INVALID_URL_TEXT, LAST_ACTIVE_TEXT, SECRET_LOCK_HINT,
};
use weto_guard::controller::GuardSnapshot;
use weto_sys::ip_check::IpChecking;

const A: &str = "203.0.113.28";
const B: &str = "198.51.100.7";
const JSON: &str = r#"{"status":"ok","data":{"ip":"203.0.113.28","asn":64500}}"#;

/// Фейк запроса одного сервиса: отвечает по очереди заготовленными ответами,
/// помнит, о чём его спросили, и по желанию ждёт команды, прежде чем ответить.
struct FakeIp {
    replies: Mutex<VecDeque<ServiceReply>>,
    calls: Mutex<Vec<(IpService, BTreeMap<String, String>)>>,
    gate: Mutex<Option<Receiver<()>>>,
}

impl FakeIp {
    fn new() -> Arc<FakeIp> {
        Arc::new(FakeIp {
            replies: Mutex::new(VecDeque::new()),
            calls: Mutex::new(Vec::new()),
            gate: Mutex::new(None),
        })
    }

    fn answer_with(&self, status: Option<u16>, body: &str) {
        self.replies.lock().unwrap().push_back(ServiceReply {
            status,
            milliseconds: 184,
            body: Some(body.to_string()),
            failure: None,
        });
    }

    /// Следующий ответ придёт, только когда пошлют в канал.
    fn hold(&self) -> Sender<()> {
        let (sender, receiver) = channel();
        *self.gate.lock().unwrap() = Some(receiver);
        sender
    }

    fn calls(&self) -> usize {
        self.calls.lock().unwrap().len()
    }
}

impl IpChecking for FakeIp {
    fn check(&self, _services: &[IpService]) -> AddressCheck {
        AddressCheck {
            answers: Vec::new(),
            traces: Vec::new(),
            checked_at: SystemTime::UNIX_EPOCH,
        }
    }

    fn fetch(
        &self,
        service: &IpService,
        secrets: Option<&BTreeMap<String, String>>,
    ) -> ServiceReply {
        self.calls
            .lock()
            .unwrap()
            .push((service.clone(), secrets.cloned().unwrap_or_default()));
        if let Some(gate) = self.gate.lock().unwrap().take() {
            let _ = gate.recv();
        }
        self.replies
            .lock()
            .unwrap()
            .pop_front()
            .expect("фейку не заготовили ответ")
    }
}

#[test]
fn the_address_services_card_lists_adds_checks_and_saves() {
    gtk4::init().expect("тесту нужен дисплей: Xvfb не поднят");
    weto_app::apply_theme(weto_config::settings::Theme::Dark);

    let application = Application::builder()
        .application_id("com.weto.app.tests.ipservices")
        .flags(gtk4::gio::ApplicationFlags::NON_UNIQUE)
        .build();
    application
        .register(gtk4::gio::Cancellable::NONE)
        .expect("приложение не зарегистрировалось");

    let home = std::env::temp_dir().join(format!("weto-ip-services-card-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).expect("временный дом не создался");
    let state: Arc<AppState> = AppState::new(Paths::rooted(home.clone()));
    let fake = FakeIp::new();
    state.set_ip_checker(fake.clone());

    settings_window::present(&application, state.clone());
    let window = application
        .active_window()
        .expect("окно настроек не открылось");
    pump(Duration::from_millis(100));
    let root = window.upcast_ref::<Widget>();

    // --- Порядок карточек ---------------------------------------------------

    let caps: Vec<String> = descendants::<Label>(root)
        .iter()
        .filter(|label| label.has_css_class("weto-caps"))
        .map(|label| label.text().to_string())
        .collect();
    let position = caps
        .iter()
        .position(|text| text == "СЕТЬ И ГЕО")
        .expect("нет карточки «Сеть и гео»");
    assert_eq!(
        caps[position..position + 3],
        ["СЕТЬ И ГЕО", "СЕРВИСЫ АДРЕСА", "ЧЁРНЫЙ СПИСОК"],
        "карточка встаёт сразу после «Сети и гео»: {caps:?}"
    );

    // --- Настройки по умолчанию: один встроенный сервис ---------------------

    let geojs_row = service_row(root, "geojs");
    assert!(
        find_label(&geojs_row, "JSON, поле ip: https://get.geojs.io/v1/ip.json").is_some(),
        "подпись: как читается ответ и откуда он"
    );
    let switch = switch_in(&geojs_row);
    assert!(switch.is_active());
    assert!(!switch.is_sensitive(), "единственный активный не выключить");
    assert_eq!(switch.tooltip_text().as_deref(), Some(LAST_ACTIVE_TEXT));
    assert!(
        buttons_with_tooltip(root, "Удалить сервис").is_empty(),
        "у встроенного нет корзины"
    );
    assert!(
        find_label(root, "нужен ответ единственного сервиса").is_some(),
        "строка «Согласие»"
    );

    let url = find_entry(root, "URL сервиса адреса");
    let test = find_button(root, "Проверить");
    assert!(!test.is_sensitive(), "поле пусто — проверять нечего");
    assert!(
        !shown(find_label(root, "Поле JSON").unwrap().upcast_ref()),
        "форма раскрывается, только когда в поле есть адрес"
    );

    // --- Последний ответ каждого сервиса -----------------------------------

    state.pin_snapshot(snapshot(GuardPhase::Disabled, vec![("geojs", Some(A))]));
    wait_for("адрес и время ответа справа", || {
        find_label(&service_row(root, "geojs"), A).is_some()
    });
    assert!(find_label(&service_row(root, "geojs"), "142 мс").is_some());

    state.pin_snapshot(snapshot(GuardPhase::Disabled, vec![("geojs", None)]));
    wait_for("«нет ответа» янтарным", || {
        find_label(&service_row(root, "geojs"), "нет ответа")
            .is_some_and(|label| label.has_css_class("warn"))
    });

    // --- Несколько сервисов -------------------------------------------------

    let revision = state.settings.current().revision;
    state.settings.edit(|settings| {
        settings
            .add_ip_service(service(
                "myip",
                "https://api.myip.example/v4",
                Some("data.ip"),
                true,
            ))
            .unwrap();
        let mut text = service("ifconfig", "https://v4.ifconfig.example/ip", None, true);
        text.headers.push(IpServiceHeader {
            name: "X-Api-Key".to_string(),
            value: None,
            secret: true,
        });
        settings.add_ip_service(text).unwrap();
        settings
            .add_ip_service(service("whoami", "https://whoami.example/raw", None, false))
            .unwrap();
    });
    let revision_after_setup = state.settings.current().revision;
    assert!(revision_after_setup > revision);

    wait_for("строки новых сервисов", || {
        descendants::<Label>(root)
            .iter()
            .any(|label| label.text() == "whoami")
    });
    let myip = service_row(root, "myip");
    assert!(find_label(&myip, "JSON, поле data.ip: https://api.myip.example/v4").is_some());
    let ifconfig = service_row(root, "ifconfig");
    assert!(
        find_label(
            &ifconfig,
            "текст: https://v4.ifconfig.example/ip · заголовков: 1"
        )
        .is_some(),
        "заголовки считаются в подписи"
    );
    assert!(switch_in(&myip).is_active());
    assert!(!switch_in(&service_row(root, "whoami")).is_active());
    assert!(
        switch_in(&service_row(root, "geojs")).is_sensitive(),
        "активных несколько — выключить можно любой"
    );
    assert_eq!(
        buttons_with_tooltip(root, "Удалить сервис").len(),
        3,
        "корзина у всех, кроме встроенного"
    );
    assert!(
        find_label(root, "два одинаковых ответа из 3, без расхождений").is_some(),
        "строка «Согласие» следует за числом активных"
    );

    // --- Тумблеры -----------------------------------------------------------

    switch_in(&service_row(root, "ifconfig")).set_active(false);
    assert!(
        !state
            .settings
            .current()
            .ip_service("ifconfig")
            .unwrap()
            .enabled,
        "выключение дошло до настроек"
    );
    assert_eq!(
        state.settings.current().revision,
        revision_after_setup,
        "правка списка вердикт не обесценивает: ревизия та же"
    );
    wait_for(
        "«Согласие» для двух сервисов",
        || find_label(root, "оба сервиса, один и тот же адрес").is_some(),
    );

    switch_in(&service_row(root, "myip")).set_active(false);
    wait_for(
        "единственный активный заблокирован",
        || !switch_in(&service_row(root, "geojs")).is_sensitive(),
    );
    assert!(
        state
            .settings
            .current()
            .ip_service("geojs")
            .unwrap()
            .enabled
    );
    assert!(find_label(root, "нужен ответ единственного сервиса").is_some());

    // Корзина: сервис уходит из списка и из настроек.
    let ifconfig_id = state
        .settings
        .current()
        .ip_service("ifconfig")
        .unwrap()
        .id
        .clone();
    state
        .header_secrets()
        .put(
            &ifconfig_id,
            BTreeMap::from([("X-Api-Key".to_string(), "stored-secret".to_string())]),
        )
        .expect("секрет не записался");
    row_trash(&service_row(root, "whoami")).emit_clicked();
    row_trash(&service_row(root, "ifconfig")).emit_clicked();
    wait_for("сервисы исчезли из списка", || {
        !descendants::<Label>(root)
            .iter()
            .any(|label| label.text() == "whoami" || label.text() == "ifconfig")
    });
    assert!(state.settings.current().ip_service("whoami").is_none());
    assert!(state.settings.current().ip_service("ifconfig").is_none());
    assert!(
        state.header_secrets().values_of(&ifconfig_id).is_empty(),
        "секреты удалённого сервиса стёрты вместе с ним"
    );
    let _ = std::fs::remove_file(state.paths.ip_service_secrets_file());

    // --- Добавление: форма раскрывается по мере ввода ----------------------

    url.set_text("https://api.new.example/v4?format=json");
    assert!(test.is_sensitive());
    let json_field = find_entry(root, "data.ip");
    assert!(shown(json_field.upcast_ref()), "поле JSON появилось");
    json_field.set_text("data.ip");

    // Заголовки: обычный и секретный; значение секретного скрыто, как пароль.
    let add_header = find_button(root, "Добавить заголовок");
    add_header.emit_clicked();
    add_header.emit_clicked();
    let names = header_entries(root, "X-Api-Key");
    let values = header_entries(root, "Значение");
    assert_eq!((names.len(), values.len()), (2, 2));
    names[0].set_text("X-Api-Key");
    values[0].set_text("k-12345");
    names[1].set_text("X-Plain");
    values[1].set_text("plain-value");
    let locks = secret_locks(root);
    assert_eq!(locks.len(), 2);
    // У `Entry` метод чтения `is_visible` спорит с виджетным, поэтому — свойством.
    let text_shown = |entry: &Entry| entry.property::<bool>("visibility");
    assert!(text_shown(&values[0]), "пока замок открыт — значение видно");
    locks[0].set_active(true);
    assert!(!text_shown(&values[0]), "секретное значение скрыто");
    assert!(text_shown(&values[1]));

    // Нажатие запускает запрос, а не держит окно; повторные нажатия игнорируются.
    fake.answer_with(Some(200), JSON);
    let release = fake.hold();
    test.emit_clicked();
    test.emit_clicked();
    assert!(!test.is_sensitive(), "кнопка показывает занятость");
    pump(Duration::from_millis(200));
    assert_eq!(
        fake.calls(),
        1,
        "второй запрос в полёте первого не начинается"
    );
    release.send(()).unwrap();
    wait_for("ответ сервиса", || {
        find_label(root, "200 · 184 мс").is_some()
    });
    assert!(test.is_sensitive(), "после ответа кнопка свободна");
    assert!(find_label(root, "Ответ").is_some_and(|l| shown(l.upcast_ref())));

    let body = descendants::<Label>(root)
        .into_iter()
        .find(|label| label.has_css_class("weto-response-text"))
        .expect("нет блока с ответом");
    assert_eq!(body.text(), JSON, "сырой ответ — как пришёл");
    assert!(
        find_label(
            root,
            "Адрес 203.0.113.28. Сравнить не с чем — адрес выхода ещё не проверен"
        )
        .is_some_and(|note| note.has_css_class("weto-note")),
        "опоры нет — так и сказано"
    );

    let (called, secrets) = fake.calls.lock().unwrap()[0].clone();
    assert_eq!(called.url, "https://api.new.example/v4?format=json");
    assert_eq!(called.json_field.as_deref(), Some("data.ip"));
    assert_eq!(
        called.headers,
        vec![
            IpServiceHeader {
                name: "X-Api-Key".to_string(),
                value: None,
                secret: true
            },
            IpServiceHeader {
                name: "X-Plain".to_string(),
                value: Some("plain-value".to_string()),
                secret: false
            },
        ],
        "секретному заголовку значения в записи нет"
    );
    assert_eq!(
        secrets,
        BTreeMap::from([("X-Api-Key".to_string(), "k-12345".to_string())]),
        "значение секрета ушло в запрос отдельно"
    );

    let name = find_entry(root, "Название");
    assert_eq!(name.text(), "new", "название подставлено из хоста");
    let save = find_button(root, "Сохранить");
    assert!(save.is_sensitive(), "ответ годный — сохранить можно");

    // Правка проверенного сбрасывает результат: сохраняется только то, что проверено.
    json_field.set_text("data.ip ");
    assert!(find_label(root, "200 · 184 мс").is_none());
    assert!(
        !shown(save.upcast_ref()),
        "строка сохранения ушла вместе с ответом"
    );
    json_field.set_text("data.ip");

    // --- Другой выход: сохранять нельзя ------------------------------------

    state.pin_snapshot(snapshot_with_reading(B));
    fake.answer_with(Some(200), JSON);
    test.emit_clicked();
    wait_for("ответ сервиса", || {
        find_label(root, "200 · 184 мс").is_some()
    });
    assert!(
        find_label(
            root,
            "Сервис назвал 203.0.113.28, текущий адрес выхода — 198.51.100.7. Провайдер \
             выпускает этот сервис другим выходом: с ним цели вставали бы на паузу \
             при исправном VPN"
        )
        .is_some_and(|note| note.has_css_class("bad")),
        "расхождение с выходом — красным"
    );
    assert!(!save.is_sensitive(), "негодную проверку не сохранить");
    save.emit_clicked();
    assert!(
        state.settings.current().ip_service("new").is_none(),
        "негодный сервис не сохраняется и нажатием в обход"
    );

    // --- Отказ сервиса ------------------------------------------------------

    fake.answer_with(Some(401), r#"{"error":"invalid api key"}"#);
    test.emit_clicked();
    wait_for("отказ сервиса", || {
        find_label(root, "401 · 184 мс").is_some()
    });
    assert!(find_label(root, "Сервис отказал: 401").is_some());
    assert!(!save.is_sensitive());

    // --- Адрес без схемы: отказ до запроса ----------------------------------

    let calls = fake.calls();
    url.set_text("ftp://not-http.example");
    test.emit_clicked();
    assert!(
        find_label(root, INVALID_URL_TEXT).is_some_and(|l| shown(l.upcast_ref())),
        "отказ показан рядом с вводом"
    );
    assert_eq!(
        fake.calls(),
        calls,
        "ради заведомого отказа сеть не трогаем"
    );

    // --- Годная проверка и сохранение --------------------------------------

    url.set_text("https://api.new.example/v4?format=json");
    state.pin_snapshot(snapshot_with_reading(A));
    fake.answer_with(Some(200), JSON);
    test.emit_clicked();
    wait_for("ответ сервиса", || {
        find_label(root, "200 · 184 мс").is_some()
    });
    assert!(
        find_label(
            root,
            "Адрес 203.0.113.28 совпадает с текущим адресом выхода"
        )
        .is_some_and(|note| note.has_css_class("ok")),
        "адрес сошёлся с выходом — зелёным"
    );
    assert!(save.is_sensitive());

    // Другое название — и дубликат отказ, а не молчаливая перезапись.
    name.set_text("GEOJS");
    save.emit_clicked();
    assert!(
        find_label(root, ip_service::DUPLICATE_NAME_TEXT).is_some_and(|l| shown(l.upcast_ref())),
        "имя занято без учёта регистра"
    );
    assert!(state.settings.current().ip_service("new").is_none());

    name.set_text("Новый");
    save.emit_clicked();
    let saved = state
        .settings
        .current()
        .ip_service("Новый")
        .cloned()
        .expect("сервис не сохранён");
    assert!(saved.enabled && !saved.builtin);
    assert_eq!(saved.url, "https://api.new.example/v4?format=json");
    assert_eq!(saved.json_field.as_deref(), Some("data.ip"));
    let secret_header = saved
        .headers
        .iter()
        .find(|h| h.secret)
        .expect("нет секретного");
    assert_eq!(secret_header.value, None, "секрет в настройках не лежит");
    assert_eq!(
        state.header_secrets().values_of(&saved.id),
        BTreeMap::from([("X-Api-Key".to_string(), "k-12345".to_string())]),
        "секрет лёг в защищённое хранилище"
    );
    let settings_text = std::fs::read_to_string(state.paths.settings_file()).unwrap();
    assert!(
        !settings_text.contains("k-12345"),
        "значение секрета попало в настройки"
    );
    assert!(
        settings_text.contains("plain-value"),
        "обычный заголовок — в настройках"
    );

    // Форма как новая; сервис появился в списке.
    assert_eq!(url.text(), "");
    assert!(!shown(find_entry(root, "data.ip").upcast_ref()));
    assert!(header_entries(root, "X-Api-Key").is_empty());
    wait_for("строка нового сервиса", || {
        descendants::<Label>(root)
            .iter()
            .any(|label| label.text() == "Новый")
    });

    // --- Отменить ------------------------------------------------------------

    url.set_text("https://another.example/ip");
    assert!(shown(find_entry(root, "data.ip").upcast_ref()));
    find_button(root, "Отменить").emit_clicked();
    assert_eq!(url.text(), "");
    assert!(!shown(find_entry(root, "data.ip").upcast_ref()));
    assert!(!test.is_sensitive());

    window.close();
    pump(Duration::from_millis(100));
    let _ = std::fs::remove_dir_all(&home);
}

fn service(name: &str, url: &str, field: Option<&str>, enabled: bool) -> IpService {
    IpService {
        id: String::new(),
        name: name.to_string(),
        url: url.to_string(),
        json_field: field.map(str::to_string),
        headers: Vec::new(),
        enabled,
        builtin: false,
    }
}

/// Снимок охраны с последней проверкой адреса: имя → адрес или молчание.
fn snapshot(phase: GuardPhase, answers: Vec<(&str, Option<&str>)>) -> GuardSnapshot {
    let reply = |address: Option<&str>| ServiceReply {
        status: address.map(|_| 200),
        milliseconds: 142,
        body: address.map(str::to_string),
        failure: address.is_none().then(|| "таймаут запроса".to_string()),
    };
    GuardSnapshot {
        phase,
        address_check: Some(AddressCheck {
            traces: answers
                .iter()
                .map(|(name, address)| {
                    ip_service::trace_of(
                        &service(name, "https://x.example", None, true),
                        &reply(*address),
                    )
                })
                .collect(),
            answers: answers
                .into_iter()
                .map(|(name, address)| ServiceAnswer {
                    name: name.to_string(),
                    result: address
                        .map(str::to_string)
                        .ok_or(AddressFailure::Network("таймаут запроса".to_string())),
                })
                .collect(),
            checked_at: SystemTime::UNIX_EPOCH,
        }),
        ..GuardSnapshot::default()
    }
}

fn snapshot_with_reading(address: &str) -> GuardSnapshot {
    snapshot(
        GuardPhase::Protected(GeoReading {
            ip: address.to_string(),
            primary_country: "KZ".to_string(),
            confirmed_country: Some("KZ".to_string()),
            confirm_source: None,
        }),
        vec![("geojs", Some(address))],
    )
}

// --- помощники окна ---------------------------------------------------------

fn descendants<T: IsA<Widget>>(root: &Widget) -> Vec<T> {
    let mut found = Vec::new();
    let mut stack = vec![root.clone()];
    while let Some(widget) = stack.pop() {
        let mut children = Vec::new();
        let mut child = widget.first_child();
        while let Some(next) = child {
            child = next.next_sibling();
            children.push(next);
        }
        stack.extend(children.into_iter().rev());
        if let Ok(typed) = widget.downcast::<T>() {
            found.push(typed);
        }
    }
    found
}

fn find_label(root: &impl IsA<Widget>, text: &str) -> Option<Label> {
    descendants::<Label>(root.upcast_ref())
        .into_iter()
        .find(|label| label.text() == text)
}

fn find_entry(root: &Widget, placeholder: &str) -> Entry {
    descendants::<Entry>(root)
        .into_iter()
        .find(|entry| entry.placeholder_text().as_deref() == Some(placeholder))
        .unwrap_or_else(|| panic!("нет поля «{placeholder}»"))
}

/// Поля заголовков в порядке строк: у всех одинаковая подсказка.
fn header_entries(root: &Widget, placeholder: &str) -> Vec<Entry> {
    descendants::<Entry>(root)
        .into_iter()
        .filter(|entry| entry.placeholder_text().as_deref() == Some(placeholder))
        .collect()
}

fn find_button(root: &Widget, label: &str) -> Button {
    descendants::<Button>(root)
        .into_iter()
        .find(|button| button.label().as_deref() == Some(label))
        .unwrap_or_else(|| panic!("нет кнопки «{label}»"))
}

fn buttons_with_tooltip(root: &Widget, tooltip: &str) -> Vec<Button> {
    descendants::<Button>(root)
        .into_iter()
        .filter(|button| button.tooltip_text().as_deref() == Some(tooltip))
        .collect()
}

fn secret_locks(root: &Widget) -> Vec<ToggleButton> {
    descendants::<ToggleButton>(root)
        .into_iter()
        .filter(|button| button.tooltip_text().as_deref() == Some(SECRET_LOCK_HINT))
        .collect()
}

/// Строка списка, в которой стоит имя сервиса.
fn service_row(root: &Widget, name: &str) -> Widget {
    let label = descendants::<Label>(root)
        .into_iter()
        .find(|label| label.text() == name && label.has_css_class("weto-label"))
        .unwrap_or_else(|| panic!("нет строки сервиса «{name}»"));
    let mut current = label.parent();
    while let Some(parent) = current {
        if parent.has_css_class("weto-row") {
            return parent;
        }
        current = parent.parent();
    }
    panic!("имя сервиса не в строке карточки");
}

fn switch_in(row: &Widget) -> Switch {
    descendants::<Switch>(row)
        .into_iter()
        .next()
        .expect("в строке сервиса нет тумблера")
}

fn row_trash(row: &Widget) -> Button {
    buttons_with_tooltip(row, "Удалить сервис")
        .into_iter()
        .next()
        .expect("в строке сервиса нет корзины")
}

fn shown(widget: &Widget) -> bool {
    widget.is_visible()
}

fn wait_for(what: &str, done: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < deadline, "не дождались: {what}");
        pump(Duration::from_millis(20));
    }
}

fn pump(duration: Duration) {
    let context = MainContext::default();
    let deadline = Instant::now() + duration;
    while Instant::now() < deadline {
        while context.iteration(false) {}
        std::thread::sleep(Duration::from_millis(1));
    }
}

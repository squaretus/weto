//! Строки показаний попапа, когда адрес проверяют сервисы адреса, — на настоящем окне.
//!
//! Состояние охраны закреплено снимком: «сервисы разошлись» живой охране
//! не заказать. Отдельным файлом — отдельным процессом: GTK поднимается один раз.

use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use gtk4::glib::MainContext;
use gtk4::prelude::*;
use gtk4::{Application, Label, Widget};

use weto_app::state::AppState;
use weto_app::status_window;
use weto_config::paths::Paths;
use weto_core::ip_service::{AddressCheck, AddressFailure, AddressGroup, ServiceAnswer};
use weto_core::policy::UnprovenReason;
use weto_guard::controller::GuardSnapshot;

#[test]
fn the_popup_names_who_said_which_address_and_continues_rows_without_a_key() {
    gtk4::init().expect("тесту нужен дисплей: Xvfb не поднят");
    weto_app::apply_theme(weto_config::settings::Theme::Dark);

    let application = Application::builder()
        .application_id("com.weto.app.tests.popup")
        .flags(gtk4::gio::ApplicationFlags::NON_UNIQUE)
        .build();
    application
        .register(gtk4::gio::Cancellable::NONE)
        .expect("приложение не зарегистрировалось");

    let home = std::env::temp_dir().join(format!("weto-popup-readout-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).expect("временный дом не создался");
    let state: Arc<AppState> = AppState::new(Paths::rooted(home.clone()));

    let answer = |name: &str, address: &str| ServiceAnswer {
        name: name.to_string(),
        result: Ok(address.to_string()),
    };
    let groups = vec![
        AddressGroup {
            address: "203.0.113.28".to_string(),
            services: vec!["geojs".to_string(), "myip".to_string()],
        },
        AddressGroup {
            address: "198.51.100.7".to_string(),
            services: vec!["ifconfig".to_string()],
        },
    ];
    state.pin_snapshot(GuardSnapshot {
        phase: weto_core::guard_machine::GuardPhase::Paused {
            since: SystemTime::now(),
            reason: UnprovenReason::IpServicesDisagree { groups },
        },
        address_check: Some(AddressCheck {
            answers: vec![
                answer("geojs", "203.0.113.28"),
                answer("myip", "203.0.113.28"),
                answer("ifconfig", "198.51.100.7"),
            ],
            traces: Vec::new(),
            checked_at: SystemTime::now(),
        }),
        ..GuardSnapshot::default()
    });

    let window = status_window::build(&application, state.clone());
    window.present();
    pump(Duration::from_millis(100));
    let root = window.upcast_ref::<Widget>();

    // Строка на адрес: у первой ключ `IP`, у следующей — только значение.
    let rows: Vec<Vec<String>> = data_rows(root);
    let first = rows
        .iter()
        .position(|row| row[..] == ["IP:", "203.0.113.28 — geojs, myip"])
        .unwrap_or_else(|| panic!("нет строки «IP: … — geojs, myip»: {rows:?}"));
    assert_eq!(
        rows[first + 1],
        ["198.51.100.7 — ifconfig"],
        "второй адрес идёт без ключа и без двоеточия: {rows:?}"
    );
    assert_eq!(rows[first + 2], ["ipinfo:", "—"]);
    assert_eq!(rows[first + 3][0], "Проверено:");
    assert_eq!(first, 0, "строки показаний начинаются с адреса");

    // Причина паузы — в объяснении статуса, а не только в показаниях.
    assert!(
        descendants::<Label>(root).iter().any(|label| label
            .text()
            .starts_with("Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ifconfig")),
        "объяснение не называет, кто что сказал"
    );

    // Согласие: адрес, кто его назвал, а молчавший назван отдельно.
    state.pin_snapshot(GuardSnapshot {
        address_check: Some(AddressCheck {
            answers: vec![
                answer("geojs", "203.0.113.28"),
                answer("myip", "203.0.113.28"),
                ServiceAnswer {
                    name: "ifconfig".to_string(),
                    result: Err(AddressFailure::Network("таймаут запроса".to_string())),
                },
            ],
            traces: Vec::new(),
            checked_at: SystemTime::now(),
        }),
        ..GuardSnapshot::default()
    });
    wait_for("строки согласия", || {
        data_rows(root)
            .iter()
            .any(|row| row[..] == ["Адрес:", "geojs, myip; ifconfig не ответил"])
    });
    let rows = data_rows(root);
    assert_eq!(rows[0], ["IP:", "203.0.113.28"]);
    assert_eq!(rows[1], ["Адрес:", "geojs, myip; ifconfig не ответил"]);

    window.close();
    pump(Duration::from_millis(100));
    let _ = std::fs::remove_dir_all(&home);
}

/// Строки данных попапа: подписи каждой строки по порядку. Строка данных —
/// горизонтальный ряд, в котором все метки шрифта данных.
fn data_rows(root: &Widget) -> Vec<Vec<String>> {
    descendants::<gtk4::Box>(root)
        .into_iter()
        .filter_map(|row| {
            let mut labels = Vec::new();
            let mut child = row.first_child();
            while let Some(widget) = child {
                child = widget.next_sibling();
                let label = widget.downcast::<Label>().ok()?;
                if !(label.has_css_class("weto-data-key") || label.has_css_class("weto-data-value"))
                {
                    return None;
                }
                labels.push(label.text().to_string());
            }
            (!labels.is_empty()).then_some(labels)
        })
        .collect()
}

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

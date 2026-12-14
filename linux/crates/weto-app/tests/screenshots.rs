//! Скриншоты окон под Xvfb — глазами проверить то, что тест на виджетах не скажет:
//! отступы, цвет, перенос длинных адресов.
//!
//! Запускается только с `WETO_SCREENSHOT_DIR=<каталог>` и дисплеем: без переменной
//! тест молча проходит. Снимает `import -window root`, поэтому окна открываются
//! в левом верхнем углу большой области, а кадр потом режется по размеру окна.
//!
//!   linux/scripts/dev.sh bash -c 'Xvfb :99 -screen 0 1280x1100x24 & sleep 2
//!     WETO_SCREENSHOT_DIR=/repo/linux/target/shots DISPLAY=:99 \
//!     cargo test -p weto-app --test screenshots'

use std::collections::BTreeMap;
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use gtk4::glib::MainContext;
use gtk4::prelude::*;
use gtk4::{Application, Button, Entry, Label, ToggleButton, Widget};

use weto_app::settings_window;
use weto_app::state::AppState;
use weto_app::status_window;
use weto_config::paths::Paths;
use weto_config::settings::Theme;
use weto_core::guard_machine::GuardPhase;
use weto_core::ip_service::{
    self, AddressCheck, AddressGroup, IpService, IpServiceHeader, ServiceAnswer, ServiceReply,
};
use weto_core::pause_plan::PausedProcess;
use weto_core::policy::UnprovenReason;
use weto_core::process::{RunningTarget, TargetKind};
use weto_guard::controller::GuardSnapshot;
use weto_sys::ip_check::IpChecking;

const A: &str = "203.0.113.28";
const B: &str = "198.51.100.7";

struct Canned;

impl IpChecking for Canned {
    fn check(&self, _services: &[IpService]) -> AddressCheck {
        unreachable!("окно не запускает плановую проверку")
    }

    fn fetch(
        &self,
        _service: &IpService,
        _secrets: Option<&BTreeMap<String, String>>,
    ) -> ServiceReply {
        ServiceReply {
            status: Some(200),
            milliseconds: 184,
            body: Some(format!(
                r#"{{"status":"ok","data":{{"ip":"{A}","asn":64500,"note":"{}"}}}}"#,
                "x".repeat(40)
            )),
            failure: None,
        }
    }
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

fn check(answers: Vec<(&str, Option<&str>)>) -> AddressCheck {
    AddressCheck {
        traces: answers
            .iter()
            .map(|(name, address)| {
                ip_service::trace_of(
                    &service(name, "https://x.example", None, true),
                    &ServiceReply {
                        status: Some(200),
                        milliseconds: 142,
                        body: address.map(str::to_string),
                        failure: None,
                    },
                )
            })
            .collect(),
        answers: answers
            .into_iter()
            .map(|(name, address)| ServiceAnswer {
                name: name.to_string(),
                result: address
                    .map(str::to_string)
                    .ok_or(ip_service::AddressFailure::Network(
                        "таймаут запроса".to_string(),
                    )),
            })
            .collect(),
        checked_at: SystemTime::now(),
    }
}

#[test]
fn screenshots_of_the_address_services_windows() {
    let Some(directory) = std::env::var_os("WETO_SCREENSHOT_DIR") else {
        return;
    };
    let directory = std::path::PathBuf::from(directory);
    std::fs::create_dir_all(&directory).expect("каталог снимков не создался");

    gtk4::init().expect("тесту нужен дисплей: Xvfb не поднят");
    let application = Application::builder()
        .application_id("com.weto.app.tests.shots")
        .flags(gtk4::gio::ApplicationFlags::NON_UNIQUE)
        .build();
    application
        .register(gtk4::gio::Cancellable::NONE)
        .expect("приложение не зарегистрировалось");

    let home = std::env::temp_dir().join(format!("weto-shots-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let state = AppState::new(Paths::rooted(home.clone()));
    state.set_ip_checker(Arc::new(Canned));

    state.settings.edit(|settings| {
        settings
            .add_ip_service(service(
                "myip",
                "https://api.myip.example/v4?format=json",
                Some("data.ip"),
                true,
            ))
            .unwrap();
        let mut plain = service("ifconfig", "https://v4.ifconfig.example/ip", None, true);
        plain.headers.push(IpServiceHeader {
            name: "X-Api-Key".to_string(),
            value: None,
            secret: true,
        });
        settings.add_ip_service(plain).unwrap();
        settings
            .add_ip_service(service("whoami", "https://whoami.example/raw", None, false))
            .unwrap();
    });
    state.pin_snapshot(GuardSnapshot {
        phase: GuardPhase::Protected(weto_core::geo::GeoReading {
            ip: A.to_string(),
            primary_country: "KZ".to_string(),
            confirmed_country: Some("KZ".to_string()),
            confirm_source: None,
        }),
        address_check: Some(check(vec![
            ("geojs", Some(A)),
            ("myip", Some(A)),
            ("ifconfig", None),
        ])),
        ..GuardSnapshot::default()
    });

    for (theme, name) in [(Theme::Dark, "dark"), (Theme::Light, "light")] {
        weto_app::apply_theme(theme);
        settings_window::present(&application, state.clone());
        let window = application.active_window().expect("окно не открылось");
        window.set_default_size(500, 1060);
        pump(Duration::from_millis(400));
        let root = window.upcast_ref::<Widget>();

        // Форма в раскрытом виде: адрес, поле, два заголовка, ответ сервиса.
        entry(root, "URL сервиса адреса").set_text("https://api.myip.example/v4?format=json");
        entry(root, "data.ip").set_text("data.ip");
        let add = button(root, "Добавить заголовок");
        add.emit_clicked();
        add.emit_clicked();
        let names = entries(root, "X-Api-Key");
        let values = entries(root, "Значение");
        names[0].set_text("X-Api-Key");
        values[0].set_text("k-12345");
        names[1].set_text("X-Plain");
        values[1].set_text("plain-value");
        toggles(root)[0].set_active(true);
        button(root, "Проверить").emit_clicked();
        wait_for("ответ сервиса", || {
            descendants::<Label>(root)
                .iter()
                .any(|label| label.text() == "200 · 184 мс")
        });
        pump(Duration::from_millis(600));
        shot(&directory, &format!("settings-{name}.png"), 500, 1060);

        window.close();
        pump(Duration::from_millis(200));
    }

    // Попап: сервисы разошлись, цели стоят.
    weto_app::apply_theme(Theme::Dark);
    state.settings.edit(|settings| {
        settings.targets.push(weto_config::settings::Target {
            entry: "claude".to_string(),
            display_name: "claude".to_string(),
            kind: TargetKind::Binary,
            path: "/home/me/.local/bin/claude".to_string(),
            launch_paths: vec![],
        });
    });
    let groups = vec![
        AddressGroup {
            address: A.to_string(),
            services: vec!["geojs".to_string(), "myip".to_string()],
        },
        AddressGroup {
            address: B.to_string(),
            services: vec!["ifconfig".to_string()],
        },
    ];
    let since = SystemTime::now();
    state.pin_snapshot(GuardSnapshot {
        phase: GuardPhase::Paused {
            since,
            reason: UnprovenReason::IpServicesDisagree { groups },
        },
        address_check: Some(check(vec![
            ("geojs", Some(A)),
            ("myip", Some(A)),
            ("ifconfig", Some(B)),
        ])),
        running: vec![RunningTarget {
            entry: "claude".to_string(),
            display_name: "claude".to_string(),
            kind: TargetKind::Binary,
            path: "/home/me/.local/bin/claude".to_string(),
            pid: 200,
            process_count: 3,
        }],
        paused: vec![PausedProcess {
            pid: 200,
            target_name: "claude".to_string(),
            since,
            is_backgrounded: true,
        }],
        pause_deadline: Some(since + Duration::from_secs(43)),
        ..GuardSnapshot::default()
    });
    let popup = status_window::build(&application, state.clone());
    popup.present();
    pump(Duration::from_millis(800));
    shot(&directory, "popup-disagree.png", 480, 420);
    popup.close();
    pump(Duration::from_millis(100));
    let _ = std::fs::remove_dir_all(&home);
}

fn shot(directory: &std::path::Path, name: &str, width: u32, height: u32) {
    let path = directory.join(name);
    let status = Command::new("import")
        .args(["-window", "root", "-crop"])
        .arg(format!("{width}x{height}+0+0"))
        .arg("+repage")
        .arg(&path)
        .status()
        .expect("нет `import` (ImageMagick)");
    assert!(status.success(), "снимок {name} не сделан");
}

fn entry(root: &Widget, placeholder: &str) -> Entry {
    entries(root, placeholder).remove(0)
}

fn entries(root: &Widget, placeholder: &str) -> Vec<Entry> {
    descendants::<Entry>(root)
        .into_iter()
        .filter(|entry| entry.placeholder_text().as_deref() == Some(placeholder))
        .collect()
}

fn button(root: &Widget, label: &str) -> Button {
    descendants::<Button>(root)
        .into_iter()
        .find(|button| button.label().as_deref() == Some(label))
        .unwrap_or_else(|| panic!("нет кнопки «{label}»"))
}

fn toggles(root: &Widget) -> Vec<ToggleButton> {
    descendants::<ToggleButton>(root)
        .into_iter()
        .filter(|button| button.tooltip_text().is_some())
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

//! Модель экрана статуса — то, что рисует попап у трея.
//!
//! Собирается из снимка охраны теми же функциями `weto_core::presentation`,
//! которыми его собирают окно Linux и попап macOS. C# получает готовые строки
//! и тон, ни одного решения и ни одного текста о состоянии он не принимает
//! сам: третья копия логики разошлась бы с двумя другими там, где общие
//! фикстуры её не видят.

use std::time::SystemTime;

use serde::Serialize;

use weto_config::journal::{episodes, visible_limit_caption, KillEvent, VISIBLE_LIMIT};
use weto_config::settings::{Settings, Target, Theme};
use weto_core::ip_service::{self, AddressCheck};
use weto_core::pause_ceiling::{countdown_until, PauseCeiling};
use weto_core::presentation::{self, GuardStatusColor};
use weto_core::process::RunningTarget;
use weto_guard::controller::GuardSnapshot;

use crate::ip_services::{ip_services_last, ip_services_view, IpServicesView, ServiceLast};

/// Тон щита и всего, что окрашено им. Имена — те же, что у классов CSS
/// на Linux (`theme::shield_class`), и те же ресурсы токенов в XAML.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Tone {
    Guarded,
    Pending,
    Killed,
    Disabled,
}

impl From<GuardStatusColor> for Tone {
    fn from(color: GuardStatusColor) -> Tone {
        match color {
            GuardStatusColor::Green => Tone::Guarded,
            GuardStatusColor::Yellow => Tone::Pending,
            GuardStatusColor::Red => Tone::Killed,
            GuardStatusColor::Grey => Tone::Disabled,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StatusView {
    pub title: String,
    pub tone: Tone,
    /// Три строки «что сделал — почему — что дальше»; `None` — объяснять нечего.
    pub explanation: Option<Explanation>,
    /// Проба в полёте: на месте кнопки проверки — индикатор.
    pub probing: bool,
    /// Показания гео: ключ — значение.
    pub readout: Vec<Line>,
    pub permission_failure: Option<String>,
    /// Блок целей. `None` — целей в настройках нет, блока нет вовсе.
    pub targets: Option<TargetsView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Explanation {
    pub action: String,
    pub evidence: String,
    pub next: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Line {
    pub key: String,
    pub value: String,
}

/// Живые цели пилюлями, а когда их нет — строка с советом. Цвет и совет —
/// из фазы охраны: после срабатывания цели молчат именно потому, что VPN выключен.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetsView {
    pub pills: Vec<Pill>,
    pub notice: String,
    pub notice_hint: Option<String>,
    pub notice_tone: Tone,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Pill {
    pub pid: i32,
    pub name: String,
    pub entry: String,
    /// Процессов цели сверх первого: «claude ×3».
    pub extra: usize,
    /// Стоит: отсчёт до потолка паузы («4:59», «43 с»).
    pub countdown: Option<String>,
    /// Цель задана командой, а не программой с ярлыком: глиф терминала.
    pub command_line: bool,
    /// Значок приложения у цели-ярлыка: файл и индекс (`shortcut::icon`).
    /// Заполняет приложение, у вида о файлах знаний нет.
    pub icon: Option<IconRef>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IconRef {
    pub path: String,
    pub index: i32,
}

/// Экран статуса на момент `now`. `has_targets` — есть ли цели в настройках;
/// `local_time` форматирует время проверки по часовому поясу пользователя.
pub fn status_view(
    snapshot: &GuardSnapshot,
    has_targets: bool,
    probing: bool,
    now: SystemTime,
    local_time: &dyn Fn(SystemTime) -> String,
) -> StatusView {
    let phase = &snapshot.phase;
    let tone = Tone::from(presentation::shield_color(phase));
    let explanation = presentation::should_explain(phase).then(|| {
        let text = presentation::explanation(phase);
        Explanation {
            action: text.action,
            evidence: text.evidence,
            next: text.next,
        }
    });
    // Раз в пять секунд охрана спрашивает сервисы адреса, и показания строятся по их
    // проверке: адрес и кто его назвал — оттуда, страна — из последней полной пробы.
    // Пока проверки не было, остаётся чтение по пробе.
    let readout = match (&snapshot.address_check, &snapshot.report) {
        (Some(check), report) => presentation::address_status_lines(
            report.as_ref(),
            check,
            &local_time(check.checked_at),
        ),
        (None, Some(report)) => presentation::status_lines(report, &local_time(report.checked_at)),
        (None, None) => presentation::status_lines_without_report(),
    };
    let targets = has_targets.then(|| {
        let notice = presentation::idle_targets(phase);
        TargetsView {
            pills: snapshot
                .running
                .iter()
                .map(|target| Pill {
                    pid: target.pid,
                    name: target.display_name.clone(),
                    entry: target.entry.clone(),
                    extra: target.extra_process_count(),
                    countdown: snapshot
                        .paused
                        .iter()
                        .any(|paused| paused.pid == target.pid)
                        .then(|| countdown_until(snapshot.pause_deadline, now)),
                    command_line: presentation::is_command_line_target(&target.entry),
                    icon: None,
                })
                .collect(),
            notice: notice.text,
            notice_hint: notice.hint,
            notice_tone: tone,
        }
    });

    StatusView {
        title: phase.title().to_string(),
        tone,
        explanation,
        probing,
        readout: readout
            .into_iter()
            .map(|line| Line {
                key: line.key,
                value: line.value,
            })
            .collect(),
        permission_failure: snapshot.permission_failure.clone(),
        targets,
    }
}

/// Образец экрана «цели на паузе» — только для скриншотов в CI: живой Windows
/// у проекта нет, а на раннере нет ни VPN, ни целей, и пилюли, значок паузы
/// и объяснение иначе не увидеть. Тексты — настоящие, из `presentation`.
pub fn sample_status(now: SystemTime) -> StatusView {
    use weto_core::guard_machine::GuardPhase;
    use weto_core::pause_plan::PausedProcess;
    use weto_core::policy::UnprovenReason;
    use weto_core::process::{RunningTarget, TargetKind};

    let since = now - std::time::Duration::from_secs(17);
    let target = |pid: i32, name: &str, path: &str, count: usize| RunningTarget {
        entry: name.to_string(),
        display_name: name.to_string(),
        kind: TargetKind::Binary,
        path: path.to_string(),
        pid,
        process_count: count,
    };
    let snapshot = GuardSnapshot {
        phase: GuardPhase::Paused {
            since,
            reason: UnprovenReason::GeoUnavailable("таймаут запроса".to_string()),
        },
        running: vec![
            target(4200, "claude", r"C:\Users\u\.local\bin\claude.exe", 3),
            target(
                4300,
                "codex",
                r"C:\Users\u\AppData\Roaming\npm\codex.cmd",
                1,
            ),
        ],
        paused: [4200, 4300]
            .into_iter()
            .map(|pid| PausedProcess {
                pid,
                target_name: String::new(),
                since,
                is_backgrounded: false,
            })
            .collect(),
        pause_deadline: Some(since + std::time::Duration::from_secs(60)),
        ..GuardSnapshot::default()
    };
    status_view(&snapshot, true, false, now, &|_| "—".to_string())
}

/// Модель окна настроек: то, что окно показывает, без единого решения.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingsView {
    pub targets: Vec<TargetRow>,
    pub vpn_app: Option<TargetRow>,
    pub blocked: Vec<String>,
    pub allowed: Vec<String>,
    pub pause_ceiling: u64,
    pub pause_ceilings: Vec<Choice>,
    pub theme: String,
    pub token_set: bool,
    /// Что стоит в поле токена вне фокуса — маска с хвостом (`token_field_text`).
    /// Сам токен окно получает только в фокусе, видом «token».
    pub token_mask: String,
    pub autostart: bool,
    /// Карточка «Сервисы адреса».
    pub ip_services: IpServicesView,
    pub hints: Hints,
}

/// Пояснения к полям — тексты ядра, общие с Linux.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Hints {
    pub target: String,
    pub geo: String,
    pub token: String,
    pub timeout: String,
    /// У строки «Согласие».
    pub consent: String,
    /// У поля адреса нового сервиса — видна, пока поле пустое.
    pub ip_service_url: String,
    pub json_field: String,
    /// Имя замка секретного заголовка.
    pub secret_lock: String,
    /// Подсказка заблокированного тумблера последнего активного сервиса.
    pub last_active: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetRow {
    pub entry: String,
    pub display_name: String,
    /// «бинарник: C:\…» / «скрипт: …» / «не найдено …» — текстом ядра.
    pub description: String,
    pub command_line: bool,
    /// Сколько процессов цели запущено сейчас — число справа в строке цели.
    pub running: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Choice {
    pub seconds: u64,
    pub title: String,
}

/// Что такт интерфейса спрашивает каждую секунду: тему и число процессов
/// у каждой цели. Отдельно от вида настроек: тот читает Credential Manager
/// и ищет каждую цель по `PATH`, а такту из этого не нужно ничего.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TickView {
    pub theme: String,
    pub running: Vec<RunningCount>,
    /// Последний адрес каждого сервиса — по проверке, идущей раз в пять секунд.
    pub ip_services: Vec<ServiceLast>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunningCount {
    pub entry: String,
    pub running: usize,
}

pub fn tick_view(
    settings: &Settings,
    running: &[RunningTarget],
    address_check: Option<&AddressCheck>,
) -> TickView {
    TickView {
        ip_services: ip_services_last(settings, address_check),
        theme: theme_name(settings.theme),
        running: settings
            .targets
            .iter()
            .map(|target| RunningCount {
                entry: target.entry.clone(),
                running: process_count(running, &target.entry),
            })
            .collect(),
    }
}

fn theme_name(theme: Theme) -> String {
    match theme {
        Theme::Dark => "dark",
        Theme::Light => "light",
    }
    .to_string()
}

/// Все процессы цели во всех сеансах, как на Linux.
fn process_count(running: &[RunningTarget], entry: &str) -> usize {
    running
        .iter()
        .filter(|found| found.entry == entry)
        .map(|found| found.process_count)
        .sum()
}

/// Окно настроек. `locate` отвечает, что запустится по записи сейчас
/// (на Windows — `WindowsTargetResolver`), параметром — ради тестов.
pub fn settings_view(
    settings: &Settings,
    running: &[RunningTarget],
    token: &str,
    autostart: bool,
    address_check: Option<&AddressCheck>,
    locate: &dyn Fn(&str) -> Option<String>,
) -> SettingsView {
    let row = |target: &Target| TargetRow {
        entry: target.entry.clone(),
        display_name: target.display_name.clone(),
        description: presentation::target_description(
            &target.entry,
            target.kind,
            locate(&target.entry).as_deref(),
        ),
        command_line: presentation::is_command_line_target(&target.entry),
        running: process_count(running, &target.entry),
    };
    SettingsView {
        targets: settings.targets.iter().map(row).collect(),
        vpn_app: settings.vpn_app.as_ref().map(row),
        blocked: settings.blocked_entries(),
        allowed: settings.allowed_entries(),
        pause_ceiling: settings.pause_ceiling().seconds(),
        pause_ceilings: PauseCeiling::ALL
            .iter()
            .map(|ceiling| Choice {
                seconds: ceiling.seconds(),
                title: ceiling.title(),
            })
            .collect(),
        theme: theme_name(settings.theme),
        token_set: !token.is_empty(),
        token_mask: presentation::token_field_text(token, false),
        autostart,
        ip_services: ip_services_view(settings, address_check),
        hints: Hints {
            target: presentation::TARGET_ENTRY_HINT.to_string(),
            geo: presentation::GEO_ENTRY_HINT.to_string(),
            token: presentation::TOKEN_HINT.to_string(),
            timeout: presentation::TIMEOUT_HINT.to_string(),
            consent: ip_service::CONSENT_HINT.to_string(),
            ip_service_url: ip_service::URL_HINT.to_string(),
            json_field: ip_service::JSON_FIELD_HINT.to_string(),
            secret_lock: ip_service::SECRET_LOCK_HINT.to_string(),
            last_active: ip_service::LAST_ACTIVE_TEXT.to_string(),
        },
    }
}

/// Вкладка «Журнал»: строка на эпизод (имена целей без pid), свежие сверху,
/// не больше `VISIBLE_LIMIT`; остальное — в выгрузке.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct JournalView {
    pub rows: Vec<JournalRow>,
    /// «Показаны последние 20 из 100 — выгрузите журнал целиком».
    pub limit_caption: Option<String>,
    /// Имя файла выгрузки по умолчанию — то же, что у окна Linux.
    pub export_file_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct JournalRow {
    pub title: String,
    pub summary: String,
    pub resolution: Option<String>,
    pub diagnostics: String,
}

/// Журнал по записям. `timestamp` — дата и время записи по часам пользователя
/// (`weto_core::timestamp::to_local_display`).
pub fn journal_view(
    entries: &[KillEvent],
    timestamp: &dyn Fn(SystemTime) -> String,
) -> JournalView {
    let all = episodes(entries);
    JournalView {
        rows: all
            .iter()
            .take(VISIBLE_LIMIT)
            .map(|episode| JournalRow {
                title: episode.title(),
                summary: episode.summary_text(),
                resolution: episode.resolution_line(),
                diagnostics: episode.diagnostics_text(&timestamp(episode.at())),
            })
            .collect(),
        limit_caption: visible_limit_caption(all.len()),
        export_file_name: weto_config::export::JournalExport::file_name(
            &weto_config::export::JournalExport::stamp(SystemTime::now()),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, UNIX_EPOCH};
    use weto_core::ip_service::{self as texts, AddressCheck, AddressFailure, ServiceAnswer};
    use weto_core::pause_plan::PausedProcess;
    use weto_core::process::{RunningTarget, TargetKind};

    fn at(seconds: u64) -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(seconds)
    }

    fn snapshot() -> GuardSnapshot {
        GuardSnapshot {
            running: vec![RunningTarget {
                entry: "claude".to_string(),
                display_name: "claude".to_string(),
                kind: TargetKind::Binary,
                path: r"C:\Users\u\.local\bin\claude.exe".to_string(),
                pid: 200,
                process_count: 3,
            }],
            ..GuardSnapshot::default()
        }
    }

    fn clock(_: SystemTime) -> String {
        "12:00:00".to_string()
    }

    #[test]
    fn the_screen_speaks_the_shared_wording() {
        let snapshot = snapshot();

        let view = status_view(&snapshot, true, false, at(1_000), &clock);

        assert_eq!(view.title, snapshot.phase.title());
        assert_eq!(
            view.tone,
            Tone::from(presentation::shield_color(&snapshot.phase))
        );
        let pill = &view.targets.unwrap().pills[0];
        assert_eq!((pill.pid, pill.extra, pill.command_line), (200, 2, true));
        assert_eq!(pill.countdown, None, "цель идёт — отсчёта нет");
    }

    #[test]
    fn a_standing_target_counts_down_to_the_ceiling() {
        let mut snapshot = snapshot();
        snapshot.paused.push(PausedProcess {
            pid: 200,
            target_name: "claude".to_string(),
            since: at(1_000),
            is_backgrounded: false,
        });
        snapshot.pause_deadline = Some(at(1_060));

        let view = status_view(&snapshot, true, false, at(1_017), &clock);

        assert_eq!(
            view.targets.unwrap().pills[0].countdown.as_deref(),
            Some("43 с")
        );
    }

    #[test]
    fn without_targets_in_settings_there_is_no_targets_block() {
        let view = status_view(&GuardSnapshot::default(), false, true, at(1_000), &clock);

        assert_eq!(view.targets, None);
        assert!(view.probing);
    }

    #[test]
    fn the_settings_window_describes_targets_with_the_shared_text() {
        let mut settings = Settings::default();
        settings.targets.push(Target {
            entry: "claude".to_string(),
            display_name: "claude".to_string(),
            kind: TargetKind::Script,
            path: String::new(),
            launch_paths: vec![],
        });
        settings.targets.push(Target {
            entry: r"C:\gone\tool.exe".to_string(),
            display_name: "tool".to_string(),
            kind: TargetKind::Binary,
            path: String::new(),
            launch_paths: vec![],
        });
        let locate = |entry: &str| (entry == "claude").then(|| r"C:\npm\cli.js".to_string());

        let running = vec![
            RunningTarget {
                entry: "claude".to_string(),
                display_name: "claude".to_string(),
                kind: TargetKind::Script,
                path: r"C:\npm\cli.js".to_string(),
                pid: 10,
                process_count: 3,
            },
            RunningTarget {
                entry: "claude".to_string(),
                display_name: "claude".to_string(),
                kind: TargetKind::Script,
                path: r"C:\npm\cli.js".to_string(),
                pid: 20,
                process_count: 2,
            },
        ];

        let view = settings_view(&settings, &running, "abcd1234efgh", false, None, &locate);

        assert_eq!(view.targets[0].description, r"скрипт: C:\npm\cli.js");
        // Число в строке цели — все её процессы во всех сеансах, как на Linux.
        assert_eq!((view.targets[0].running, view.targets[1].running), (5, 0));
        // Вне фокуса — маска с хвостом, сам токен в вид не попадает.
        assert_eq!(view.token_mask, "••••••••efgh");
        assert_eq!(
            view.targets[1].description,
            "не найдено: по этому пути нет исполняемого файла"
        );
        assert_eq!(view.pause_ceilings.len(), 4);
        assert_eq!(view.pause_ceiling, 60);
        assert_eq!(view.theme, "dark");
        assert!(view.token_set && !view.autostart);

        // Такт берёт тему и числа из дешёвого вида — те же, что в виде настроек.
        let tick = tick_view(&settings, &running, None);
        assert_eq!(tick.theme, view.theme);
        assert_eq!(
            tick.running,
            view.targets
                .iter()
                .map(|row| RunningCount {
                    entry: row.entry.clone(),
                    running: row.running,
                })
                .collect::<Vec<_>>()
        );
    }

    fn checked(answers: &[(&str, Option<&str>)]) -> AddressCheck {
        AddressCheck {
            answers: answers
                .iter()
                .map(|(name, address)| ServiceAnswer {
                    name: name.to_string(),
                    result: address.map(str::to_string).ok_or(AddressFailure::Http(500)),
                })
                .collect(),
            traces: vec![],
            checked_at: at(1_000),
        }
    }

    fn pairs(view: &StatusView) -> Vec<(&str, &str)> {
        view.readout
            .iter()
            .map(|line| (line.key.as_str(), line.value.as_str()))
            .collect()
    }

    #[test]
    fn the_readout_names_who_said_the_address_and_when_it_was_checked() {
        let mut snapshot = snapshot();
        snapshot.address_check = Some(checked(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
            ("ifconfig", None),
        ]));

        let view = status_view(&snapshot, true, false, at(2_000), &clock);

        assert_eq!(
            pairs(&view),
            [
                ("IP", "203.0.113.28"),
                ("Адрес", "geojs, myip; ifconfig не ответил"),
                ("ipinfo", "—"),
                ("подтверждение", "—"),
                ("Проверено", "12:00:00"),
            ]
        );
    }

    #[test]
    fn a_disagreement_gives_a_line_per_address_and_the_followers_have_no_key() {
        let mut snapshot = snapshot();
        snapshot.address_check = Some(checked(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
            ("ifconfig", Some("198.51.100.7")),
        ]));

        let view = status_view(&snapshot, true, false, at(2_000), &clock);

        assert_eq!(
            pairs(&view)[..2],
            [
                ("IP", "203.0.113.28 — geojs, myip"),
                ("", "198.51.100.7 — ifconfig"),
            ]
        );
    }

    /// Адреса в строках карточки живут своей жизнью — раз в пять секунд, — и окно
    /// обновляет их с тактом, не собирая вид настроек и не сбивая набранный текст.
    #[test]
    fn the_tick_carries_the_last_answer_of_every_service() {
        let settings = Settings::default();
        let check = checked(&[("geojs", Some("203.0.113.28"))]);

        let tick = tick_view(&settings, &[], Some(&check));

        assert_eq!(tick.ip_services.len(), 1);
        assert_eq!(tick.ip_services[0].id, "geojs");
        assert_eq!(
            tick.ip_services[0].last.as_ref().map(|l| l.text.as_str()),
            Some("203.0.113.28")
        );
        let json = serde_json::to_value(&tick).unwrap();
        assert!(json["ipServices"][0].get("last").is_some());
        assert_eq!(tick_view(&settings, &[], None).ip_services[0].last, None);
    }

    #[test]
    fn the_settings_window_lists_the_address_services_with_the_shared_hints() {
        let settings = Settings::default();

        let view = settings_view(&settings, &[], "", false, None, &|_| None);

        assert_eq!(view.ip_services.rows.len(), 1);
        assert_eq!(view.hints.consent, texts::CONSENT_HINT);
        assert_eq!(view.hints.ip_service_url, texts::URL_HINT);
        assert_eq!(view.hints.json_field, texts::JSON_FIELD_HINT);
        assert_eq!(view.hints.secret_lock, texts::SECRET_LOCK_HINT);
        assert_eq!(view.hints.last_active, texts::LAST_ACTIVE_TEXT);
        let json = serde_json::to_value(&view).unwrap();
        assert!(json.get("ipServices").is_some());
        for key in [
            "consent",
            "ipServiceUrl",
            "jsonField",
            "secretLock",
            "lastActive",
        ] {
            assert!(json["hints"].get(key).is_some(), "нет подсказки {key}");
        }
    }

    #[test]
    fn the_sample_shows_standing_targets_with_a_countdown() {
        let view = sample_status(at(10_000));

        assert_eq!(view.tone, Tone::Pending);
        assert!(view.explanation.is_some());
        let pills = view.targets.unwrap().pills;
        assert_eq!(pills.len(), 2);
        assert_eq!(pills[0].countdown.as_deref(), Some("43 с"));
    }

    #[test]
    fn an_empty_journal_has_no_rows_and_no_caption() {
        let view = journal_view(&[], &|_| String::new());

        assert!(view.rows.is_empty());
        assert_eq!(view.limit_caption, None);
        let json = serde_json::to_value(view).unwrap();
        assert!(json.get("limitCaption").is_some());
    }

    /// Ключи — то, что читает C#: переименование поля в Rust ломало бы экран молча.
    #[test]
    fn the_json_uses_camel_case_keys() {
        let mut snapshot = snapshot();
        snapshot.permission_failure = Some("нет прав".to_string());

        let json =
            serde_json::to_value(status_view(&snapshot, true, false, at(1), &clock)).unwrap();

        for key in [
            "title",
            "tone",
            "explanation",
            "probing",
            "readout",
            "permissionFailure",
            "targets",
        ] {
            assert!(json.get(key).is_some(), "нет ключа {key}: {json}");
        }
        let pill = &json["targets"]["pills"][0];
        for key in ["pid", "name", "entry", "extra", "countdown", "commandLine"] {
            assert!(pill.get(key).is_some(), "нет ключа пилюли {key}: {pill}");
        }
        assert!(json["targets"].get("noticeTone").is_some());
    }
}

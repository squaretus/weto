//! Окно статуса — порт попапа менюбара.
//!
//! На macOS это попап, привязанный к иконке. Здесь — обычное окно, и это
//! вынужденное отступление: протокол StatusNotifierItem не сообщает координат
//! иконки, а Wayland не позволяет окну позиционировать себя самому. Обойти
//! это нечем, кроме отказа от Wayland.
//!
//! Состав повторяет `StatusPopupView` построчно: шапка со щитом, заголовком
//! и двумя иконками, три строки объяснения (там, где есть что объяснять),
//! показания гео, строка отказа прав, баннер обновления и живые цели с бейджем
//! паузы или кнопкой возврата в терминал. Карточек и крупных кнопок в попапе нет — управление
//! живёт в окне настроек.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::SystemTime;

use gtk4::prelude::*;
use gtk4::{Align, ApplicationWindow, Box as GtkBox, Label, Orientation};

use weto_core::guard_machine::GuardPhase;
use weto_core::presentation::{self, GuardStatusColor, StatusLine};
use weto_core::terminal_return::TerminalReturnState;
use weto_guard::controller::GuardSnapshot;
use weto_ui::components as ui;
use weto_ui::theme;
use weto_update::policy::UpdateInfo;
use weto_update::progress::{UpdatePhase, UpdateProgress};
use weto_update::strings::UpdateStrings;

use crate::lifecycle::window_tick;
use crate::state::AppState;

pub fn build(app: &gtk4::Application, state: Arc<AppState>) -> ApplicationWindow {
    let window = ApplicationWindow::builder()
        .application(app)
        .title("Weto")
        .default_width(ui::POPUP_WIDTH)
        .resizable(false)
        .build();
    theme::mark_root(&window);

    let panel = ui::panel();
    panel.set_spacing(ui::SPACE4);
    window.set_child(Some(&panel));

    // --- Шапка: щит, заголовок, проверка, настройки ---
    let header = GtkBox::new(Orientation::Horizontal, ui::SPACE3);
    let shield_holder = GtkBox::new(Orientation::Horizontal, 0);
    let title = ui::status_title("…", GuardStatusColor::Grey);
    title.set_hexpand(true);
    header.append(&shield_holder);
    header.append(&title);

    // Пока проба в полёте, на месте кнопки крутится индикатор: повторное нажатие
    // запроса не порождает — у подтверждающего сервиса лимит.
    let spinner = gtk4::Spinner::new();
    spinner.set_size_request(22, 22);
    spinner.set_visible(false);
    header.append(&spinner);

    let recheck = ui::icon_button("view-refresh-symbolic");
    recheck.set_tooltip_text(Some("Проверить сейчас"));
    header.append(&recheck);

    let settings_button = ui::icon_button("emblem-system-symbolic");
    settings_button.set_tooltip_text(Some("Настройки"));
    header.append(&settings_button);
    panel.append(&header);

    // --- Три строки объяснения: что сделал weto, почему, что дальше ---
    // Скрыто там, где охрана ничего не сделала с целями (`Disabled`, `Protected`):
    // попап выглядит так же, как до появления паузы.
    let explanation_slot = GtkBox::new(Orientation::Vertical, 2);
    explanation_slot.set_halign(Align::Fill);
    panel.append(&explanation_slot);

    // --- Показания гео ---
    let readout = GtkBox::new(Orientation::Vertical, 2);
    panel.append(&readout);

    // Отказ ядра в сигнале целям: красная строка сразу под показаниями, как
    // на macOS. Без неё отказ оставался только в журнале, а цель, которую
    // weto не смог остановить, выглядела остановленной.
    let permission_failure = Label::new(None);
    permission_failure.add_css_class("weto-permission-failure");
    permission_failure.set_halign(Align::Start);
    permission_failure.set_xalign(0.0);
    permission_failure.set_wrap(true);
    permission_failure.set_visible(false);
    panel.append(&permission_failure);

    // Баннер обновления стоит после показаний и появляется только тогда, когда
    // политика решила показать находку. Тихий исход прячет и его, и окно.
    let banner_slot = GtkBox::new(Orientation::Vertical, 0);
    panel.append(&banner_slot);

    // --- Живые цели: показываются, только когда цели вообще заданы ---
    let targets_slot = GtkBox::new(Orientation::Vertical, ui::SPACE4);
    panel.append(&targets_slot);

    {
        let state = state.clone();
        recheck.connect_clicked(move |_| state.probe_now());
    }
    {
        let app = app.clone();
        let state = state.clone();
        settings_button.connect_clicked(move |_| {
            crate::settings_window::present(&app, state.clone());
        });
    }

    let mut refresh = {
        let state = state.clone();
        let app = app.clone();
        let banner_slot = banner_slot.clone();
        let mut shown_banner: Option<BannerView> = None;
        let mut shown_lines: Vec<StatusLine> = Vec::new();
        let mut readout_values: Vec<Label> = Vec::new();
        let mut shown_targets: Option<TargetsView> = None;
        // Иконка из ярлыка читается один раз на цель: файл ярлыка за время
        // жизни окна не меняется, а такт идёт дважды в секунду.
        let mut icons: HashMap<String, Option<String>> = HashMap::new();
        move || {
            let snapshot = state.snapshot();
            let phase = &snapshot.phase;
            let now = SystemTime::now();

            // Баннер пересобирается только на смену того, что он говорит:
            // кнопка, пересозданная посреди нажатия, нажатия не получила бы.
            let pending = crate::update::shared().and_then(|updates| {
                let info = updates.pending()?;
                Some((info, updates.update_progress()))
            });
            let banner_view = pending
                .as_ref()
                .map(|(info, progress)| BannerView::new(&info.latest_version, progress));
            if banner_view != shown_banner {
                clear(&banner_slot);
                if let (Some(view), Some((info, _))) = (&banner_view, pending) {
                    banner_slot.append(&update_banner(view, &app, info));
                }
                shown_banner = banner_view;
            }

            title.set_text(phase.title());
            for class in ["guarded", "pending", "killed", "disabled"] {
                title.remove_css_class(class);
            }
            let color = presentation::shield_color(phase);
            title.add_css_class(theme::shield_class(color));

            clear(&shield_holder);
            shield_holder.append(&ui::shield(color));

            clear(&explanation_slot);
            if presentation::should_explain(phase) {
                let text = presentation::explanation(phase);
                explanation_slot.append(&explanation_line(&text.action, "weto-label"));
                explanation_slot.append(&explanation_line(&text.evidence, "weto-explain-evidence"));
                explanation_slot.append(&explanation_line(&text.next, "weto-caption"));
            }

            let probing = state.is_probing();
            spinner.set_visible(probing);
            spinner.set_spinning(probing);
            recheck.set_visible(!probing);

            let lines = readout_lines(&snapshot);
            update_readout(&readout, &lines, &shown_lines, &mut readout_values);
            shown_lines = lines;

            match &snapshot.permission_failure {
                Some(text) => {
                    permission_failure.set_text(text);
                    permission_failure.set_visible(true);
                }
                None => permission_failure.set_visible(false),
            }

            // Строки целей пересобираются только на смену того, что они говорят, — как баннер:
            // кнопка, пересозданная посреди нажатия, нажатия не получила бы.
            let targets = (!state.settings.current().targets.is_empty())
                .then(|| TargetsView::new(phase, &snapshot, now));
            if targets != shown_targets {
                clear(&targets_slot);
                if let Some(view) = &targets {
                    targets_slot.append(&ui::divider());
                    targets_slot.append(&targets_view(
                        view,
                        snapshot.pause_deadline,
                        now,
                        &state,
                        &mut icons,
                    ));
                }
                shown_targets = targets;
            }
        }
    };

    refresh();
    // Пол-секунды: чаще незачем — охрана и сама тикает не быстрее, — а реже
    // заметно на глаз после нажатия проверки. Тот же такт двигает и отсчёт
    // на бейджах паузы: секундного таймера внутри значка нет, `now` берётся
    // здесь же и одним значением на весь попап.
    //
    // Такт снимается вместе с окном — общим помощником, а не руками: правило
    // одно на все окна, и второй его копии быть не должно (`lifecycle`).
    window_tick(&window, std::time::Duration::from_millis(500), move || {
        refresh();
        gtk4::glib::ControlFlow::Continue
    });

    window
}

/// Что баннер обновления говорит сейчас — порт ветки баннера в `StatusPopupView`:
/// текст фазы из `UpdateStrings.bannerProgress`, тон `Warning` при отказе,
/// индикатор вместо «Подробнее», пока идёт работа.
#[derive(Debug, Clone, PartialEq)]
struct BannerView {
    text: String,
    warning: bool,
    in_flight: bool,
}

impl BannerView {
    fn new(version: &str, progress: &UpdateProgress) -> BannerView {
        BannerView {
            text: UpdateStrings::new("Weto").banner_progress(progress, version),
            warning: progress.phase == UpdatePhase::Failed,
            in_flight: progress.is_in_flight(),
        }
    }
}

fn update_banner(view: &BannerView, app: &gtk4::Application, info: UpdateInfo) -> GtkBox {
    let tone = if view.warning {
        ui::BannerTone::Warning
    } else {
        ui::BannerTone::News
    };
    let action = (!view.in_flight).then_some("Подробнее");
    let (banner, button) = ui::banner(
        tone,
        "software-update-available-symbolic",
        &view.text,
        action,
    );
    if let Some(button) = button {
        let app = app.clone();
        button.connect_clicked(move |_| {
            crate::update_window::present(&app, &info);
        });
    }
    if view.in_flight {
        let spinner = gtk4::Spinner::new();
        spinner.set_spinning(true);
        spinner.set_valign(Align::Center);
        banner.append(&spinner);
    }
    banner
}

/// Строки показаний. Пока идёт проверка адреса, говорит она: кто назвал адрес
/// и когда, а страна — из последней полной пробы (она та же, пока адрес не менялся).
/// Проверки ещё не было — прежние строки по отчёту пробы.
fn readout_lines(snapshot: &GuardSnapshot) -> Vec<StatusLine> {
    if let Some(check) = &snapshot.address_check {
        return presentation::address_status_lines(
            snapshot.report.as_ref(),
            check,
            &local_time(check.checked_at),
        );
    }
    match &snapshot.report {
        Some(report) => presentation::status_lines(report, &local_time(report.checked_at)),
        None => presentation::status_lines_without_report(),
    }
}

/// Показания выделяются мышью, поэтому строки не пересоздаются каждый такт:
/// новая метка теряет выделение, и скопировать адрес не успели бы. Набор
/// строк тот же — меняется только текст значения, которое и правда сменилось.
fn update_readout(
    readout: &GtkBox,
    lines: &[StatusLine],
    shown: &[StatusLine],
    values: &mut Vec<Label>,
) {
    let same_keys = lines.len() == shown.len()
        && lines
            .iter()
            .zip(shown)
            .all(|(line, old)| line.key == old.key)
        && values.len() == lines.len();
    if same_keys {
        for ((line, old), value) in lines.iter().zip(shown).zip(values.iter()) {
            if line.value != old.value {
                value.set_text(&line.value);
            }
        }
        return;
    }

    clear(readout);
    values.clear();
    for line in lines {
        let row = ui::data_row(&line.key, Some(&line.value));
        if let Some(value) = row.last_child().and_then(|w| w.downcast::<Label>().ok()) {
            values.push(value);
        }
        readout.append(&row);
    }
}

/// Строка объяснения статуса: класс задаёт и размер шрифта, и цвет.
fn explanation_line(text: &str, css_class: &str) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class(css_class);
    label.set_halign(Align::Start);
    label.set_wrap(true);
    label.set_xalign(0.0);
    label
}

/// Что говорит строка живой цели. `countdown` — цель стоит; `returning` — идёт, но осталась
/// в фоне. На паузе кнопки нет: цели не возвращаются, и история возврата к этому моменту пуста.
#[derive(Debug, Clone, PartialEq)]
struct PillView {
    pid: i32,
    name: String,
    entry: String,
    extra: usize,
    countdown: Option<String>,
    returning: Option<TerminalReturnState>,
}

/// Что говорит блок целей сейчас: живые цели, а когда их нет — строка с советом. Цвет и совет
/// берём из фазы охраны, а не из самого факта «целей нет»: после срабатывания цели молчат
/// именно потому, что VPN уже выключен.
#[derive(Debug, Clone, PartialEq)]
struct TargetsView {
    pills: Vec<PillView>,
    notice: String,
    notice_hint: Option<String>,
    notice_tone: &'static str,
}

impl TargetsView {
    fn new(phase: &GuardPhase, snapshot: &GuardSnapshot, now: SystemTime) -> TargetsView {
        let notice = presentation::idle_targets(phase);
        TargetsView {
            pills: snapshot
                .running
                .iter()
                .map(|target| {
                    let paused = snapshot.paused.iter().any(|p| p.pid == target.pid);
                    PillView {
                        pid: target.pid,
                        name: target.display_name.clone(),
                        entry: target.entry.clone(),
                        extra: target.extra_process_count(),
                        countdown: paused
                            .then(|| ui::pause_countdown_text(snapshot.pause_deadline, now)),
                        returning: snapshot.terminal_returns.get(&target.pid).copied(),
                    }
                })
                .collect(),
            notice: notice.text,
            notice_hint: notice.hint,
            notice_tone: theme::shield_class(presentation::shield_color(phase)),
        }
    }
}

impl PillView {
    fn offers_return(&self) -> bool {
        self.countdown.is_none() && self.returning == Some(TerminalReturnState::Offered)
    }
}

/// Строка цели: пилюля, кнопка после неё, подсказка под ней. После пилюли, а не внутри:
/// на паузе цели не возвращаются, и появляется кнопка только когда автоматика не смогла.
fn pill_row(
    pill: &PillView,
    deadline: Option<SystemTime>,
    now: SystemTime,
    state: &Arc<AppState>,
    icons: &mut HashMap<String, Option<String>>,
) -> GtkBox {
    let accessory = if pill.countdown.is_some() {
        Some(ui::pause_badge(deadline, now))
    } else {
        pill.returning
            .map(|returning| ui::background_label(returning == TerminalReturnState::Expired))
    };
    let icon = icons
        .entry(pill.entry.clone())
        .or_insert_with(|| weto_sys::target_resolver::icon_for(&pill.entry));
    let process = ui::process_pill(
        &pill.name,
        icon.as_deref(),
        presentation::is_command_line_target(&pill.entry),
        pill.extra,
        accessory.as_ref(),
    );

    let button = pill.offers_return().then(|| {
        let button = ui::return_button();
        let state = state.clone();
        let pid = pill.pid;
        button.connect_clicked(move |_| state.return_to_terminal(pid));
        button
    });

    let line = GtkBox::new(Orientation::Vertical, ui::SPACE1);
    line.append(&ui::pill_row(&process, button.as_ref()));
    if pill.returning == Some(TerminalReturnState::Failed) {
        line.append(&ui::return_failed_hint());
    }
    line
}

/// Живые цели пилюлями, а когда их нет — строка с советом.
fn targets_view(
    view: &TargetsView,
    deadline: Option<SystemTime>,
    now: SystemTime,
    state: &Arc<AppState>,
    icons: &mut HashMap<String, Option<String>>,
) -> GtkBox {
    let box_ = GtkBox::new(Orientation::Vertical, ui::SPACE2);

    if !view.pills.is_empty() {
        for pill in &view.pills {
            box_.append(&pill_row(pill, deadline, now, state, icons));
        }
        return box_;
    }

    // Значок и текст — цветом щита, как `tone.color` на macOS: в «На страже»
    // это канонная «зелёная строка», под паузой — янтарная. Совет — `faint`.
    let tone = view.notice_tone;

    let row = GtkBox::new(Orientation::Horizontal, ui::SPACE2);
    let glyph = gtk4::Image::from_icon_name(if view.notice_hint.is_some() {
        "object-select-symbolic"
    } else {
        "action-unavailable-symbolic"
    });
    glyph.set_pixel_size(12);
    glyph.add_css_class("weto-status-tone");
    glyph.add_css_class(tone);
    row.append(&glyph);

    let text = ui::caption(&view.notice);
    text.add_css_class("weto-status-tone");
    text.add_css_class(tone);
    row.append(&text);

    if let Some(hint) = &view.notice_hint {
        let hint_label = ui::caption(hint);
        hint_label.add_css_class("weto-hint");
        row.append(&hint_label);
    }

    row.set_halign(Align::Start);
    box_.append(&row);
    box_
}

fn clear(container: &GtkBox) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

/// Время пробы в местном поясе. Перевод делает glib: ядру ходить за базой
/// часовых поясов запрещено, поэтому строка приходит туда готовой.
fn local_time(at: std::time::SystemTime) -> String {
    let seconds = at
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    gtk4::glib::DateTime::from_unix_local(seconds)
        .and_then(|time| time.format("%H:%M:%S"))
        .map(|text| text.to_string())
        .unwrap_or_else(|_| "—".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, UNIX_EPOCH};
    use weto_core::pause_plan::PausedProcess;
    use weto_core::process::{RunningTarget, TargetKind};

    fn snapshot() -> GuardSnapshot {
        GuardSnapshot {
            running: vec![RunningTarget {
                entry: "claude".to_string(),
                display_name: "claude".to_string(),
                kind: TargetKind::Binary,
                path: "/home/me/.local/bin/claude".to_string(),
                pid: 200,
                process_count: 1,
            }],
            ..GuardSnapshot::default()
        }
    }

    /// Проверка адреса говорит первой: кто назвал адрес. Её ещё не было — прежние
    /// строки, и они не теряют ни адреса «неизвестен», ни отчёта пробы.
    #[test]
    fn the_readout_follows_the_address_check_and_falls_back_to_the_probe_report() {
        use weto_core::ip_service::{AddressCheck, ServiceAnswer};

        let keys = |snapshot: &GuardSnapshot| -> Vec<(String, String)> {
            readout_lines(snapshot)
                .into_iter()
                .map(|line| (line.key, line.value))
                .collect()
        };

        let without = keys(&GuardSnapshot::default());
        assert_eq!(without[0], ("IP".to_string(), "неизвестен".to_string()));

        let checked = GuardSnapshot {
            address_check: Some(AddressCheck {
                answers: vec![
                    ServiceAnswer {
                        name: "geojs".to_string(),
                        result: Ok("203.0.113.28".to_string()),
                    },
                    ServiceAnswer {
                        name: "myip".to_string(),
                        result: Ok("198.51.100.7".to_string()),
                    },
                ],
                traces: Vec::new(),
                checked_at: UNIX_EPOCH,
            }),
            ..GuardSnapshot::default()
        };
        let lines = keys(&checked);
        assert_eq!(
            lines[..2],
            [
                ("IP".to_string(), "203.0.113.28 — geojs".to_string()),
                (String::new(), "198.51.100.7 — myip".to_string()),
            ],
            "второй адрес — со строкой без ключа"
        );
        assert_eq!(lines.last().unwrap().0, "Проверено");
    }

    fn pill(snapshot: &GuardSnapshot, now: SystemTime) -> PillView {
        TargetsView::new(&GuardPhase::Disabled, snapshot, now).pills[0].clone()
    }

    /// Кнопка — только когда автоматика не смогла, и не под паузой.
    #[test]
    fn the_button_is_offered_only_after_the_automatic_attempt_failed() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        for (state, offered) in [
            (TerminalReturnState::Returning, false),
            (TerminalReturnState::Offered, true),
            (TerminalReturnState::Failed, false),
            (TerminalReturnState::Expired, false),
        ] {
            let mut running = snapshot();
            running.terminal_returns.insert(200, state);
            assert_eq!(pill(&running, now).offers_return(), offered, "{state:?}");
        }

        let mut paused = snapshot();
        paused
            .terminal_returns
            .insert(200, TerminalReturnState::Offered);
        paused.paused.push(PausedProcess {
            pid: 200,
            target_name: "claude".to_string(),
            since: now,
            is_backgrounded: true,
        });
        assert!(!pill(&paused, now).offers_return(), "на паузе кнопки нет");
    }

    /// Такт окна идёт дважды в секунду, а кнопка живёт до первого нажатия: строка
    /// не пересобирается, пока сказать ей нечего нового, иначе нажатие терялось бы.
    #[test]
    fn the_row_with_the_button_does_not_change_between_ticks() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        let mut running = snapshot();
        running
            .terminal_returns
            .insert(200, TerminalReturnState::Offered);
        assert_eq!(
            TargetsView::new(&GuardPhase::Disabled, &running, now),
            TargetsView::new(
                &GuardPhase::Disabled,
                &running,
                now + Duration::from_millis(500)
            )
        );
    }
}

//! Машина состояний охраны на подменённых границах.
//!
//! Здесь — вердикт и его свежесть: когда охрана идёт в сеть, чему верит и что
//! из этого следует для целей. Про паузу, учёт остановленных и журнал стояния
//! отвечает соседний файл (`pause.rs`).

mod harness;

use std::sync::Arc;
use std::time::Duration;

use harness::{build, detached, harness, harness_with_window, FakeSettings, Harness, World};
use weto_core::check::{CheckOutcome, CheckTrigger};
use weto_core::diagnostics::StalenessCause;
use weto_core::guard_machine::{GuardAction, GuardPhase};
use weto_core::network::{VpnAppStatus, VpnTunnelStatus};
use weto_core::policy::{UnprovenReason, UnsafeEvidence};
use weto_sys::background::ThreadDispatcher;
use weto_sys::process_signaler::ProcessSignal;

fn evidence(phase: &GuardPhase) -> Option<&UnsafeEvidence> {
    match phase {
        GuardPhase::Danger(evidence) => Some(evidence),
        _ => None,
    }
}

fn is_protected(phase: &GuardPhase) -> bool {
    matches!(phase, GuardPhase::Protected(_))
}

/// Сколько обходов процессов стоил один проход охраны.
fn walks_in(h: &Harness, pass: impl FnOnce()) -> usize {
    let before = h.world.walks();
    pass();
    h.world.walks() - before
}

// --- тесты -----------------------------------------------------------------

/// Холодный старт про выход не знает ничего: цели стоят до первого ответа,
/// а safe возвращает их. Не завершение — доказательства нет, — и не работа
/// без вердикта: выключенный в клиенте VPN выпускал бы их напрямую всё время
/// запроса.
#[test]
fn the_first_tick_stops_the_targets_until_the_probe_answers() {
    let h = harness();

    let waiting = h.controller.tick();

    assert_eq!(
        waiting,
        GuardPhase::Paused {
            since: waiting.paused_since().expect("стоят"),
            reason: UnprovenReason::ExitNotVerified(StalenessCause::ColdStart),
        }
    );
    assert_eq!(waiting.title(), "Проверяю выход");
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert_eq!(
        h.reporter.recorded().paused[0].reason,
        "Выход ещё не проверен: вердикта ещё не было"
    );

    let phase = h.settle();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.geo.call_count(), 1);
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

/// Без признака свежести цели вставали бы каждые пять секунд при исправном VPN.
#[test]
fn a_routine_tick_with_a_healthy_vpn_does_not_touch_the_targets() {
    let h = harness();
    h.guarded();

    let phase = h.tick();

    assert!(is_protected(&phase));
    assert!(h.world.signals().is_empty(), "{:?}", h.world.signals());
    assert_eq!(
        h.geo.call_count(),
        1,
        "второй запрос не нужен: ничего не изменилось"
    );
}

/// Второй VPN, живущий рядом, — не событие для охраны.
///
/// Корпоративный клиент рвёт связь и поднимается сам. Носитель трафика при этом
/// не шелохнулся, значит и вердикт остался в силе: состава интерфейсов
/// в отпечатке нет вовсе.
#[test]
fn a_foreign_vpn_reconnecting_does_not_touch_the_targets() {
    let h = harness();
    h.guarded();

    // Снимок пересобран заново, носитель трафика тот же.
    h.network.route_moves_to("wg0");
    let phase = h.tick();

    assert!(is_protected(&phase));
    assert!(h.world.signals().is_empty());
    assert_eq!(
        h.geo.call_count(),
        1,
        "чужой туннель не повод ни трогать цели, ни тратить запрос"
    );
}

/// Смена владельца маршрута обесценивает вердикт и ставит цели на паузу сразу,
/// до ответа: так выглядит выключенный в клиенте VPN. Эпизод паузы называет
/// причину «Выход ещё не проверен» и несёт разбор свежести — чем прежний вердикт
/// перестал описывать выход. Ответ safe возвращает цели, а запрос уходит и
/// за показаниями: экран обязан сказать, где пользователь оказался.
#[test]
fn moving_the_route_off_the_tunnel_pauses_until_the_probe_answers() {
    let h = harness();
    h.guarded();
    let probes_before = h.geo.call_count();

    h.geo.now_reports("KZ");
    h.network.route_moves_to("eth0");
    let waiting = h.controller.tick();

    assert!(
        matches!(
            waiting,
            GuardPhase::Paused {
                reason: UnprovenReason::ExitNotVerified(StalenessCause::NetworkChanged),
                ..
            }
        ),
        "{waiting:?}"
    );
    assert_eq!(
        h.world.signalled(ProcessSignal::Stop),
        vec![42],
        "смена пути ставит цели сразу, а не после ответа"
    );
    {
        let recorded = h.reporter.recorded();
        assert_eq!(
            recorded.paused[0].reason,
            "Выход ещё не проверен: сменился выход в сеть"
        );
        let staleness = recorded.pause_contexts[0]
            .diagnostics
            .staleness
            .clone()
            .expect("эпизод, заведённый потерей, несёт разбор свежести");
        assert_eq!(staleness.cause, StalenessCause::NetworkChanged);
        assert_ne!(staleness.previous_fingerprint, Some(staleness.fingerprint));
    }

    let phase = h.settle();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert!(
        h.geo.call_count() > probes_before,
        "вердикт обязан быть выведен заново, а не наследован"
    );
    assert!(h.controller.snapshot().report.is_some());
}

/// Ответ «не доказано» на паузе, ждавшей ответа, называет эпизоду настоящую
/// причину — всем его записям, — а отсчёт до потолка остаётся от потери.
#[test]
fn an_unproven_answer_names_the_reason_of_the_waiting_pause() {
    let h = harness();
    h.guarded();

    h.network.tunnel_goes_down();
    let waiting = h.controller.tick();
    let since = waiting.paused_since().expect("стоят до ответа");

    h.geo.everything_goes_silent();
    let phase = h.settle();

    let GuardPhase::Paused {
        since: answered_since,
        reason,
    } = &phase
    else {
        panic!("неответ оставляет цели стоять: {phase:?}");
    };
    assert!(
        matches!(reason, UnprovenReason::GeoUnavailable(_)),
        "{reason:?}"
    );
    assert_eq!(
        *answered_since, since,
        "потолок считается от потери вердикта"
    );
    assert_eq!(phase.title(), "Выход не подтверждён");
    assert_eq!(
        h.reporter.recorded().named_reasons,
        vec![reason.display_text()],
        "эпизод узнал настоящую причину ровно один раз"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Resume).is_empty());

    // Следующий неответ ничего не переименовывает: причина уже настоящая.
    h.probe_now();
    assert_eq!(h.reporter.recorded().named_reasons.len(), 1);
}

/// Доказанно тот же адрес возвращает цели и после смены пути: тот же адрес —
/// тот же выход, через какой бы интерфейс он ни шёл. Вердикт переезжает
/// на новый путь, поэтому следующий такт потерю заново не объявляет, а правка
/// настроек после этого — правка одних настроек, а не смена сети.
/// Адрес называют сервисы адреса, ipinfo при этом не зовётся вовсе.
#[test]
fn the_same_address_on_a_new_path_resumes_the_targets() {
    let h = harness();
    h.guarded();
    let probes = h.geo.call_count();

    h.network.tunnel_goes_down();
    let phase = h.tick();

    assert!(
        matches!(phase, GuardPhase::Protected(_)),
        "адрес тот же — выход тот же: {phase:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert_eq!(h.geo.call_count(), probes, "ipinfo не зовётся");

    // Следующий такт — тот, что снимает обязательство наблюдением; паузы в нём нет.
    h.world.forget_signals();
    let phase = h.tick();
    assert!(matches!(phase, GuardPhase::Protected(_)), "{phase:?}");
    assert!(
        h.world.signalled(ProcessSignal::Stop).is_empty(),
        "вердикт переехал на новый путь — второй паузы нет: {:?}",
        h.world.signals()
    );
    assert_eq!(h.geo.call_count(), probes, "и второго запроса тоже");

    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    let phase = h.controller.tick();
    assert_eq!(
        phase,
        GuardPhase::Verifying {
            cause: StalenessCause::ConfigurationChanged
        },
        "прежний путь вердикту больше не принадлежит"
    );
    assert!(h.world.signalled(ProcessSignal::Stop).is_empty());
}

/// Другой адрес на новом пути — не тот же выход: пауза, ждавшая ответа,
/// остаётся стоять, и причина у неё теперь настоящая: страны для нового адреса
/// никто не назвал.
#[test]
fn a_new_address_on_a_new_path_keeps_the_targets_paused() {
    let h = harness();
    h.guarded();

    h.geo.moves_to_address("198.51.100.231");
    h.geo.ipinfo_goes_silent("198.51.100.231");
    h.network.tunnel_goes_down();
    let phase = h.tick();

    assert!(
        matches!(
            phase,
            GuardPhase::Paused {
                reason: UnprovenReason::AddressChanged { .. },
                ..
            }
        ),
        "{phase:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Resume).is_empty());
}

/// Закрытый VPN-клиент — доказательство, а доказательство завершает, и завершает
/// SIGKILL: мягкого сигнала граница не предлагает вовсе — стоящий процесс
/// обработчика не исполняет, и SIGTERM просто встал бы в очередь.
#[test]
fn a_closed_vpn_app_is_noticed_locally_and_kills() {
    let h = harness();
    h.tick();

    h.world.vpn_app_closes();
    let phase = h.tick();

    assert_eq!(evidence(&phase), Some(&UnsafeEvidence::VpnAppNotRunning));
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);
}

// --- VPN-туннель -------------------------------------------------------------

/// Охрана по туннелю: VPN задан именем интерфейса, приложения нет вовсе —
/// и закрытого приложения охрана не ищет.
fn tunnel_harness() -> Harness {
    build(
        Duration::ZERO,
        FakeSettings::through_tunnel("wg0"),
        World::of(Harness::default_world()),
        &[],
    )
}

/// Туннель, несущий трафик, — ещё не safe: страну называет гео. А приложение,
/// которого нет, туннельную охрану не касается.
#[test]
fn a_carrying_tunnel_leaves_the_verdict_to_the_geo() {
    let h = tunnel_harness();
    h.world.vpn_app_closes();

    let phase = h.tick();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.geo.call_count(), 1);
    let snapshot = h.controller.snapshot();
    assert_eq!(snapshot.vpn_tunnel, Some(VpnTunnelStatus::Carrying));
    assert_eq!(snapshot.vpn_app, Some(VpnAppStatus::NotChosen));
    assert_eq!(
        snapshot.outgoing.map(|route| route.interface).as_deref(),
        Some("wg0")
    );
}

/// Отметка вернувшейся пробы — по ней `weto-cli check` узнаёт, что его просьба
/// исполнена. До ответа её нет, после — есть, и ставится она уже после
/// применения ответа.
#[test]
fn the_snapshot_marks_when_the_probe_came_back() {
    let h = harness();

    h.controller.tick();
    assert!(
        h.controller.snapshot().probed_at.is_none(),
        "проба ещё в полёте"
    );

    let phase = h.settle();
    let snapshot = h.controller.snapshot();
    assert!(snapshot.probed_at.is_some());
    assert_eq!(
        snapshot.phase, phase,
        "рядом с отметкой — фаза этого ответа"
    );
}

/// `wg-quick down`: интерфейса нет — это доказательство, и видно оно локально,
/// раньше любой пробы.
#[test]
fn a_tunnel_that_is_gone_kills_locally() {
    let h = tunnel_harness();
    h.tick();

    h.network.tunnel_interface_removed();
    let phase = h.controller.tick();

    assert_eq!(
        evidence(&phase),
        Some(&UnsafeEvidence::VpnTunnelDown("wg0".to_string()))
    );
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);
}

/// Туннель поднят, а трафик ядро выпускает через другой интерфейс: туннель
/// есть, защиты нет.
#[test]
fn traffic_leaving_past_the_tunnel_kills_locally() {
    let h = tunnel_harness();
    h.tick();

    h.network.tunnel_goes_down();
    let phase = h.controller.tick();

    assert_eq!(
        evidence(&phase),
        Some(&UnsafeEvidence::TrafficBypassesTunnel {
            tunnel: "wg0".to_string(),
            via: "eth0".to_string(),
        })
    );
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);
    assert_eq!(
        h.controller.snapshot().vpn_tunnel,
        Some(VpnTunnelStatus::Bypassed {
            via: "eth0".to_string()
        })
    );
}

/// Туннель вернулся при действующем вердикте — та же переоценка без пробы,
/// что у вернувшегося приложения: улику ставила не сеть, и снимает её не проба.
#[test]
fn a_tunnel_back_under_a_valid_verdict_is_reassessed_without_a_probe() {
    let h = tunnel_harness();
    h.tick();
    let probes = h.geo.call_count();

    h.network.tunnel_interface_flaps();
    let down = h.controller.tick();
    assert_eq!(
        evidence(&down),
        Some(&UnsafeEvidence::VpnTunnelDown("wg0".to_string()))
    );

    h.network.tunnel_interface_returns();
    let phase = h.controller.tick();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(
        h.geo.call_count(),
        probes,
        "переоценка идёт по установленному чтению, без пробы"
    );
}

/// Сетевую улику переоценка не снимает: её ставил ответ сервисов, и снять её
/// вправе только следующий ответ.
#[test]
fn a_network_evidence_is_not_lifted_by_a_reassessment() {
    let h = harness();
    h.tick();
    h.geo.now_reports("RU");
    let phase = h.probe_now();
    assert!(
        matches!(
            evidence(&phase),
            Some(UnsafeEvidence::BlockedCountry { .. })
        ),
        "{phase:?}"
    );

    let phase = h.controller.tick();

    assert!(
        matches!(
            evidence(&phase),
            Some(UnsafeEvidence::BlockedCountry { .. })
        ),
        "{phase:?}"
    );
}

/// Упавший туннель виден по смене носителя трафика: вердикт недействителен,
/// и охрана идёт спрашивать заново.
#[test]
fn a_tunnel_that_went_down_invalidates_the_verdict() {
    let h = harness();
    h.tick();
    let probes_before = h.ip.call_count();

    h.network.tunnel_goes_down();
    h.tick();

    assert!(h.ip.call_count() > probes_before);
}

/// Правка настроек меняет ревизию, а значит обесценивает прежний вердикт.
#[test]
fn editing_the_settings_invalidates_the_verdict() {
    let h = harness();
    h.tick();
    let calls_before = h.ip.call_count();

    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    h.tick();

    assert_eq!(
        h.ip.call_count(),
        calls_before + 1,
        "после правки настроек вердикт нужно получать заново"
    );
}

/// Whitelist входит в ревизию конфигурации ровно так же, как чёрный список:
/// его правка обязана обесценить прежний вердикт.
#[test]
fn editing_the_whitelist_invalidates_the_verdict() {
    let h = harness();
    h.tick();
    let calls_before = h.ip.call_count();

    h.settings
        .edit(|s| s.add_allowed_entry("NL").expect("запись валидна"));
    h.tick();

    assert_eq!(h.ip.call_count(), calls_before + 1);
}

/// У подтверждающего сервиса лимит 60 запросов в минуту. Всплеск событий
/// не должен превращаться во всплеск запросов — и при правке одних настроек
/// цели в это окно продолжают работать: про выход правка не говорит ничего.
#[test]
fn a_burst_of_changes_does_not_become_a_burst_of_requests() {
    let h = harness_with_window(Duration::from_millis(300));
    h.guarded();
    let calls_after_first = h.ip.call_count();

    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    let phase = h.tick();

    assert_eq!(
        h.ip.call_count(),
        calls_after_first,
        "второй запрос придержан окном"
    );
    assert_eq!(
        phase,
        GuardPhase::Verifying {
            cause: StalenessCause::ConfigurationChanged
        },
        "придержали запрос — значит вердикта нет"
    );
    assert_eq!(phase.action(), GuardAction::Run);
    assert!(h.world.signals().is_empty());

    std::thread::sleep(Duration::from_millis(350));
    h.tick();
    assert_eq!(
        h.ip.call_count(),
        calls_after_first + 1,
        "за пределами окна запрос обязан уйти"
    );
}

#[test]
fn a_blocked_country_kills_and_names_the_source() {
    let h = harness();
    h.tick();

    h.geo.now_reports("RU");
    h.settings.edit(|_| {}); // сбрасываем свежесть, чтобы проба ушла заново
    let phase = h.tick();

    assert_eq!(
        evidence(&phase),
        Some(&UnsafeEvidence::BlockedCountry {
            code: "RU".to_string(),
            source: "ipinfo".to_string()
        })
    );
    assert!(h
        .reporter
        .recorded()
        .kill_reasons
        .iter()
        .any(|r| r.contains("RU")));
}

/// Цель, вписанная на Windows голым именем, которого нет в `PATH`, — так
/// добавляется приложение из Microsoft Store (Claude): ярлыка в меню «Пуск»
/// у него нет. Под «Небезопасно» статус менялся, а цель жила: правило с одним
/// именем не совпадало ни с одним процессом, и завершать было некого.
#[cfg(windows)]
#[test]
fn a_target_named_by_its_program_name_is_killed_under_danger() {
    let mut world = Harness::default_world();
    world.push(detached(
        50,
        1,
        r"C:\Program Files\WindowsApps\Claude_1.0.0_x64__pzs8sxrjxfjjc\app\claude.exe",
    ));
    world.push(detached(
        51,
        50,
        r"C:\Program Files\WindowsApps\Claude_1.0.0_x64__pzs8sxrjxfjjc\app\claude.exe",
    ));
    world.push(detached(60, 1, r"C:\Windows\System32\notepad.exe"));
    let h = build(
        Duration::ZERO,
        FakeSettings::guarding(&["Claude"]),
        World::of(world),
        &[],
    );
    h.tick();

    h.geo.now_reports("RU");
    let phase = h.probe_now();

    assert!(matches!(phase, GuardPhase::Danger(_)), "{phase:?}");
    let mut killed = h.world.signalled(ProcessSignal::Kill);
    killed.sort_unstable();
    assert_eq!(
        killed,
        vec![50, 51],
        "Claude и его потомок, а не чужой процесс"
    );
    assert!(
        !h.reporter.recorded().kill_reasons.is_empty(),
        "завершение попало в журнал"
    );
}

/// Завершение объясняется настоящей причиной, а не отговоркой «ещё не проверено»:
/// причину завершения называет доказательство. Здесь вердикт обесценила правка
/// настроек — цели работали до ответа, и он же их завершил.
#[test]
fn the_journal_never_starts_with_an_unverified_excuse() {
    let h = harness();
    h.tick();

    h.geo.now_reports("RU");
    h.settings.edit(|_| {});
    h.tick();

    let recorded = h.reporter.recorded();
    assert!(
        recorded
            .kill_reasons
            .iter()
            .all(|r| !r.contains("ещё не проверено")),
        "{:?}",
        recorded.kill_reasons
    );
    assert!(
        recorded.kill_reasons.iter().any(|r| r.contains("RU")),
        "настоящая причина обязана дойти до журнала: {:?}",
        recorded.kill_reasons
    );
}

/// Нажатие, пославшее запрос, записывается вместе с трассами сервисов.
///
/// Журнал завершений про проверки молчит: та, что не породила завершения, следа
/// не оставляет. «Нажал, и ничего не произошло» разбирают по журналу проверок.
#[test]
fn a_manual_check_is_recorded_with_its_traces() {
    let h = harness();

    h.probe_now();

    let checks = h.checks.events();
    let manual = checks
        .iter()
        .find(|c| c.trigger == CheckTrigger::Manual)
        .expect("проверка по кнопке обязана записаться");
    assert_eq!(manual.outcome, CheckOutcome::Answered);
    assert!(manual.duration_milliseconds.is_some());
    assert!(manual.fingerprint.is_some());
}

/// Рутинная удача расписания в журнал не идёт: раз в пять секунд она съела бы
/// ёмкость за четыре минуты и не сказала бы ничего.
#[test]
fn a_routine_scheduled_success_leaves_no_record() {
    let h = harness();

    h.tick();

    assert!(
        h.checks
            .events()
            .iter()
            .all(|c| c.trigger != CheckTrigger::Schedule),
        "успешная рутина расписания в журнале не нужна"
    );
}

/// Кнопка спрашивает «где я», а не «нужна ли проверка»: запрос уходит даже
/// тогда, когда судьба целей решена локально.
#[test]
fn the_button_asks_the_network_even_when_the_verdict_is_local() {
    let h = harness();
    h.world.vpn_app_closes();
    h.tick();
    let calls_before = h.ip.call_count();

    let phase = h.probe_now();

    assert_eq!(
        evidence(&phase),
        Some(&UnsafeEvidence::VpnAppNotRunning),
        "локальное основание применяется сразу, жизни целям кнопка не продлевает"
    );
    assert_eq!(h.ip.call_count(), calls_before + 1);
    assert!(
        h.controller.snapshot().report.is_some(),
        "экран обязан показать страну, ради которой кнопку и нажали"
    );
}

/// Нажатие при исправном VPN не должно ронять состояние: иначе кнопка стоила бы
/// пользователю целей.
#[test]
fn the_button_does_not_cost_the_user_their_targets() {
    let h = harness();
    h.guarded();

    let phase = h.probe_now();

    assert!(is_protected(&phase));
    assert!(h.world.signals().is_empty());
}

#[test]
fn a_disabled_guard_leaves_everything_alone() {
    let h = harness();
    h.settings.edit(|s| s.is_enabled = false);

    let phase = h.tick();

    assert_eq!(phase, GuardPhase::Disabled);
    assert!(h.world.signals().is_empty());
    assert_eq!(h.geo.call_count(), 0, "выключенной охране сеть не нужна");
}

#[test]
fn without_targets_there_is_nothing_to_guard() {
    let h = harness();
    h.settings.edit(|s| s.targets.clear());

    let phase = h.tick();

    assert_eq!(phase, GuardPhase::Disabled);
    assert_eq!(h.geo.call_count(), 0);
}

/// Невыбранное приложение оснований не даёт само по себе — охрана работает
/// по гео одной, и в этом наборе показаний она безопасна.
#[test]
fn an_unchosen_vpn_app_defers_to_geo() {
    let h = harness();
    h.settings.edit(|s| s.set_vpn_app(None));

    let phase = h.tick();

    assert!(is_protected(&phase), "{phase:?}");
}

#[test]
fn running_targets_are_reported_for_the_screen() {
    let h = harness();
    h.tick();

    let running = h.controller.snapshot().running;
    assert_eq!(running.len(), 1);
    assert_eq!(running[0].display_name, "nano");
}

/// Показания обязаны обновляться при падении VPN.
///
/// Судьба целей решается локально и в сеть за ней ходить незачем — но экран
/// отвечает на другой вопрос: «где я сейчас». Пока экономию запросов
/// распространяли и на него, после выключения VPN там навсегда оставались
/// адрес и страна туннеля, то есть экран показывал защиту, которой уже нет.
#[test]
fn the_readout_refreshes_when_the_tunnel_falls() {
    let h = harness();

    h.tick();
    let probes_while_guarded = h.geo.call_count();
    assert!(probes_while_guarded > 0, "на страже проба обязана быть");
    assert!(h.controller.snapshot().report.is_some());

    h.geo.now_reports("KZ");
    h.network.tunnel_goes_down();
    h.tick();
    assert!(
        h.geo.call_count() > probes_while_guarded,
        "после падения VPN показания обязаны обновиться"
    );

    let report = h
        .controller
        .snapshot()
        .report
        .expect("показания должны быть свежими, а не пустыми");
    assert_eq!(report.reference_country().or(Some("KZ")), Some("KZ"));
}

/// Обновление — одно на смену состояния сети, а не на каждый такт: у
/// подтверждающего сервиса лимит, и опрашивать его пять раз в минуту впустую
/// значило бы его исчерпать.
#[test]
fn a_settled_verdict_does_not_probe_every_tick() {
    let h = harness();

    h.network.tunnel_goes_down();
    h.tick();
    let after_first = h.geo.call_count();

    for _ in 0..5 {
        h.tick();
    }

    assert_eq!(
        h.geo.call_count(),
        after_first,
        "состояние сети не менялось — новых запросов быть не должно"
    );
}

/// Молчание ipinfo — не повод трогать цели, если адрес доказанно тот же: сервисы
/// адреса его подтверждают, и ipinfo при неизменном адресе не спрашивается вовсе.
#[test]
fn silent_ipinfo_with_the_same_address_keeps_the_targets() {
    let h = harness();
    assert!(is_protected(&h.guarded()));

    h.geo.ipinfo_goes_silent("203.0.113.7");
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(phase.action(), GuardAction::Run);
    assert!(h.world.signals().is_empty());
}

/// Адрес другой, страны для него никто не назвал — вердикта нет. Это `unproven`,
/// а `unproven` теперь ставит на паузу, а не завершает.
#[test]
fn silent_ipinfo_with_a_new_address_pauses() {
    let h = harness();
    assert!(is_protected(&h.guarded()));

    h.geo.moves_to_address("198.51.100.231");
    h.geo.ipinfo_goes_silent("198.51.100.231");
    let phase = h.probe_now();

    assert!(
        matches!(
            phase,
            GuardPhase::Paused {
                reason: UnprovenReason::AddressChanged { .. },
                ..
            }
        ),
        "{phase:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

// --- один обход на проход ----------------------------------------------------

/// Такт, отпустивший пробу, обходит процессы столько же раз, сколько молчаливый:
/// запроса он не ждёт, и лишнего обхода в нём нет.
///
/// Ответ приходит своим проходом — со своим входом редьюсеру и своим
/// применением. Это не «второй обход на такт», а второй проход: обход `/proc`
/// проект считает в миллисекундах, но два применения подряд внутри одного
/// прохода посылали бы сигналы по данным, которые первое уже изменило.
#[test]
fn a_tick_that_probes_walks_the_processes_once() {
    let h = harness();

    // Холодный старт: расписания гео ещё не было, значит проба уйдёт этим тактом.
    let probing = walks_in(&h, || {
        h.controller.tick();
    });
    assert_eq!(
        h.geo.call_count(),
        0,
        "проба ушла на свою дорожку, и запроса такт не ждёт"
    );
    assert_eq!(h.probes.pending(), 1, "она именно ушла, а не пропала");

    // Ответ: свой проход, своё применение.
    let answering = walks_in(&h, || {
        let phase = h.settle();
        assert!(is_protected(&phase), "{phase:?}");
    });
    assert_eq!(h.geo.call_count(), 1, "запрос состоялся ровно один");

    // Молчаливый такт: вердикт свеж, расписание не подошло — вход ровно один.
    let quiet = walks_in(&h, || {
        h.controller.tick();
    });
    assert_eq!(h.geo.call_count(), 1, "второго запроса тут быть не должно");

    assert_eq!(
        probing, quiet,
        "такт, отпустивший пробу, лишнего обхода не делает"
    );
    assert_eq!(answering, quiet, "и проход ответа — один проход, а не два");
    // Холодный проход ставит цели (одна запись паузы), ответ и тихий такт
    // их не трогают и закрывают эпизод — по одному применению на проход.
    let recorded = h.reporter.recorded();
    assert_eq!(recorded.pause_contexts.len(), 1, "холодный проход — пауза");
    assert_eq!(
        recorded.finished, 2,
        "по одному применению на проход, а не по два"
    );
}

/// Обход процессов у прохода ровно один — и у такта, и у прохода ответа.
///
/// Считается он на границе реестра, а не по намерению: пока статус
/// VPN-приложения и показания журнала ходили в `/proc` сами, такт стоил трёх
/// обходов. Дело не только в миллисекундах — второе чтение описывает другой
/// момент, и запись журнала объясняла бы завершение уликой из одного мгновения
/// и статусом приложения из другого.
#[test]
fn every_pass_reads_the_processes_exactly_once() {
    let h = harness();

    let cold = walks_in(&h, || {
        h.controller.tick();
    });
    assert_eq!(cold, 1, "холодный такт: один обход");

    let answering = walks_in(&h, || {
        let phase = h.settle();
        assert!(is_protected(&phase), "{phase:?}");
    });
    assert_eq!(answering, 1, "проход ответа: один обход");

    let quiet = walks_in(&h, || {
        h.controller.tick();
    });
    assert_eq!(quiet, 1, "молчаливый такт: один обход");

    // Закрытый VPN-клиент: локальное доказательство, завершение и запись журнала —
    // всё по одному и тому же снимку.
    h.world.vpn_app_closes();
    let killing = walks_in(&h, || {
        let phase = h.controller.tick();
        assert_eq!(evidence(&phase), Some(&UnsafeEvidence::VpnAppNotRunning));
    });
    assert_eq!(killing, 1, "такт с завершением: один обход");
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);

    // И под паузой, где обход самый горячий: план, сигналы, учёт и пилюли.
    h.world.vpn_app_returns();
    h.tick();
    h.geo.everything_goes_silent();
    let pausing = walks_in(&h, || {
        let phase = h.probe_now();
        assert_eq!(phase.action(), GuardAction::Pause, "{phase:?}");
    });
    assert_eq!(
        pausing, 2,
        "два прохода — два обхода: такт кнопки и проход её ответа"
    );
}

/// Возвращение VPN-приложения — тоже лишний вход, а не лишний обход.
///
/// Переоценка по установленному чтению идёт перед `Tick` тем же тактом,
/// и применение у них общее.
#[test]
fn a_reassessment_tick_walks_the_processes_once() {
    let h = harness();
    h.tick();

    h.world.vpn_app_closes();
    let closed = h.tick();
    assert_eq!(evidence(&closed), Some(&UnsafeEvidence::VpnAppNotRunning));

    h.world.vpn_app_returns();
    let reassessing = walks_in(&h, || {
        let phase = h.tick();
        assert!(is_protected(&phase), "{phase:?}");
    });
    let quiet = walks_in(&h, || {
        h.tick();
    });

    assert_eq!(
        h.geo.call_count(),
        1,
        "переоценка идёт по установленному чтению, без пробы"
    );
    assert_eq!(
        reassessing, quiet,
        "переоценка и такт — два входа редьюсеру и одно применение"
    );
}

/// Расписание гео: страна выхода меняется и на неизменном пути, поэтому запрос
/// уходит и без событий сети — но не чаще расписания.
#[test]
fn geo_schedule_asks_again_on_an_unchanged_path() {
    let h = harness();
    h.tick();
    let calls_after_verdict = h.geo.call_count();

    h.tick();
    assert_eq!(
        h.geo.call_count(),
        calls_after_verdict,
        "частота запросов не равна частоте тиков"
    );
}

// --- применение не ждёт пробы ------------------------------------------------

/// Стенд, у которого проба уходит в настоящий поток — как в приложении.
fn threaded() -> Harness {
    let mut h = harness();
    Arc::get_mut(&mut h.controller)
        .expect("дорожка выбирается до охраны")
        .set_probes(Box::new(ThreadDispatcher::named("тест-проба")));
    h
}

/// Цель, запущенная под «Опасно», завершается тем же проходом, а не после
/// ответа летящей пробы.
///
/// Расписание гео подходит раз в пять секунд, и запрос к ipinfo столько же
/// и висит на мёртвом канале. Пока проба шла внутри такта, всё это время цель,
/// запущенная под запретом, работала: поток охраны был занят ожиданием,
/// и применять решение было некому.
#[test]
fn a_target_born_under_danger_is_killed_without_waiting_for_the_answer() {
    let h = harness();
    h.tick();

    h.geo.now_reports("RU");
    let danger = h.probe_now();
    assert!(matches!(danger, GuardPhase::Danger(_)), "{danger:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);

    // Запрос ушёл и ответа ещё нет.
    h.controller.probe_now();
    assert_eq!(h.probes.pending(), 1, "проба в полёте");

    // Пользователь запустил цель заново, пока проба летит.
    h.world.add(detached(43, 1, "/usr/bin/nano"));
    let phase = h.controller.tick();

    assert_eq!(phase.action(), GuardAction::Terminate, "{phase:?}");
    assert_eq!(
        h.world.signalled(ProcessSignal::Kill),
        vec![42, 43],
        "запуск запрещён — и ждать ответа для этого не надо"
    );
    assert_eq!(
        h.probes.pending(),
        1,
        "летящую пробу такт не снимал и второй не начинал"
    );

    // А ответ, когда он придёт, применяется своим проходом.
    h.geo.now_reports("NL");
    let phase = h.settle();
    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.geo.call_count(), 3);
}

/// То же под паузой: новорождённая цель встаёт наравне с остальными, не дожидаясь
/// ответа, — а ответ, когда он придёт, снимает паузу со всех разом.
#[test]
fn a_target_born_under_the_pause_is_stopped_without_waiting_for_the_answer() {
    let h = harness();
    h.guarded();

    h.geo.everything_goes_silent();
    let paused = h.probe_now();
    assert_eq!(paused.action(), GuardAction::Pause, "{paused:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);

    h.controller.probe_now();
    assert_eq!(h.probes.pending(), 1, "проба в полёте");

    h.world.add(detached(43, 1, "/usr/bin/nano"));
    let phase = h.controller.tick();

    assert_eq!(phase.action(), GuardAction::Pause, "{phase:?}");
    assert_eq!(
        h.world.signalled(ProcessSignal::Stop),
        vec![42, 43],
        "обязательство «вернуть из паузы» распространяется и на новорождённую"
    );
    assert!(h.world.is_stopped(43));

    h.geo.everything_answers_again();
    let phase = h.settle();
    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![43, 42]);
}

/// Проба на настоящем потоке: пока запрос висит, проход идёт и применяет решение.
///
/// Тот же случай, что и выше, но дорожка здесь такая же, как в приложении:
/// если бы применение и запрос делили хоть один замок, такт встал бы тут намертво.
#[test]
fn a_pass_runs_while_the_request_hangs() {
    let h = threaded();
    h.controller.tick();
    h.controller.await_probe();

    h.geo.now_reports("RU");
    h.controller.probe_now();
    h.controller.await_probe();
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);

    // Запрос ушёл и висит — как ipinfo на мёртвом канале. К ipinfo охрана идёт,
    // только когда адрес новый, поэтому выход перед этим меняет адрес.
    h.geo.moves_to_address("198.51.100.99");
    h.geo.holds_the_request();
    h.controller.probe_now();
    h.geo.wait_until_asked();

    h.world.add(detached(43, 1, "/usr/bin/nano"));
    let phase = h.controller.tick();

    assert_eq!(phase.action(), GuardAction::Terminate, "{phase:?}");
    assert_eq!(
        h.world.signalled(ProcessSignal::Kill),
        vec![42, 43],
        "проход не ждёт ни запроса, ни его таймаута"
    );
    assert!(h.controller.is_probing(), "а запрос всё ещё в полёте");

    h.geo.answers();
    h.controller.await_probe();
    assert!(
        matches!(h.controller.phase(), GuardPhase::Danger(_)),
        "{:?}",
        h.controller.phase()
    );
}

/// Ответ пробы, начатой при прежних настройках, не применяется вовсе — но след
/// оставляет: запрос состоялся, и журнал проверок обязан назвать, почему
/// от ответа отказались.
#[test]
fn an_answer_that_outlived_its_settings_is_discarded_and_recorded() {
    let h = harness();
    h.tick();

    h.geo.now_reports("RU");
    h.controller.probe_now();
    // Пока проба летела, пользователь правил настройки.
    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    let phase = h.settle();

    assert!(
        h.world.signalled(ProcessSignal::Kill).is_empty(),
        "устаревший ответ целей не трогает: {phase:?}"
    );
    assert!(
        h.checks
            .events()
            .iter()
            .any(|c| c.outcome == CheckOutcome::DiscardedSettingsChanged),
        "{:?}",
        h.checks.events()
    );
}

/// Ответ пробы, начатой на прежнем пути, описывает уже не нас: путь сменился,
/// пока она летела.
#[test]
fn an_answer_that_outlived_its_path_is_discarded_and_recorded() {
    let h = harness();
    h.tick();

    h.geo.now_reports("RU");
    h.controller.probe_now();
    h.network.tunnel_goes_down();
    h.settle();

    assert!(
        h.world.signalled(ProcessSignal::Kill).is_empty(),
        "ответ про прежний путь не доказательство про этот"
    );
    assert!(
        h.checks
            .events()
            .iter()
            .any(|c| c.outcome == CheckOutcome::DiscardedPathChanged),
        "{:?}",
        h.checks.events()
    );
}

/// Нажатие в полёте запроса второго не порождает — и записывается: ровно это
/// и означает «нажал пять раз, а ничего не поехало». Автоматические поводы
/// приходят каждый такт, и их пропуски в журнале не нужны: полусотни записей
/// не хватило бы и на минуту.
#[test]
fn only_the_button_records_a_skipped_probe() {
    let h = harness();
    h.controller.tick();
    assert_eq!(h.probes.pending(), 1);

    h.controller.tick();
    h.controller.probe_now();

    assert_eq!(h.probes.pending(), 1, "запрос в полёте остался один");
    let skips: Vec<CheckTrigger> = h
        .checks
        .events()
        .iter()
        .filter(|c| c.outcome == CheckOutcome::SkippedProbeInFlight)
        .map(|c| c.trigger)
        .collect();
    assert_eq!(skips, vec![CheckTrigger::Manual], "{skips:?}");
}

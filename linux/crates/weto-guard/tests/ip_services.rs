//! Сервисы адреса в охране: плановая проверка спрашивает только их, а ipinfo
//! со страной — когда адрес новый или чтение неполное.
//!
//! Каждый тест — строка таблицы действий из спецификации: исход проверки адреса,
//! что делают цели и ходит ли охрана в ipinfo.

mod harness;

use harness::{harness, Harness};
use weto_core::check::{CheckOutcome, CheckTrigger};
use weto_core::guard_machine::{GuardAction, GuardPhase};
use weto_core::ip_service::{AddressGroup, IpService};
use weto_core::policy::{UnprovenReason, UnsafeEvidence};
use weto_sys::process_signaler::ProcessSignal;

const SAME: &str = "203.0.113.7";

fn is_protected(phase: &GuardPhase) -> bool {
    matches!(phase, GuardPhase::Protected(_))
}

/// Охрана на страже, адрес выхода проверен полной пробой.
fn guarded() -> Harness {
    let h = harness();
    assert!(is_protected(&h.guarded()));
    assert_eq!(
        h.geo.call_count(),
        1,
        "холодный старт спросил ipinfo один раз"
    );
    h
}

fn extra_service(name: &str) -> IpService {
    IpService {
        id: String::new(),
        name: name.to_string(),
        url: format!("https://{name}.example.com/ip"),
        json_field: None,
        headers: Vec::new(),
        enabled: true,
        builtin: false,
    }
}

/// Три сервиса: geojs, myip, ifconfig. Правка мимо ревизии — как из окна.
fn three_services() -> Harness {
    let h = harness();
    h.settings.edit_untracked(|s| {
        s.add_ip_service(extra_service("myip")).unwrap();
        s.add_ip_service(extra_service("ifconfig")).unwrap();
    });
    assert!(is_protected(&h.guarded()));
    h
}

// --- согласие, адрес тот же ---------------------------------------------------

/// Плановая проверка и кнопка при неизменном адресе спрашивают только сервисы
/// адреса: ipinfo не зовётся, цели не трогаются.
#[test]
fn an_unchanged_address_is_checked_without_asking_ipinfo() {
    let h = guarded();
    let asked_before = h.ip.call_count();

    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.ip.call_count(), asked_before + 1, "сервис адреса спрошен");
    assert_eq!(h.geo.call_count(), 1, "ipinfo не зовётся");
    assert!(h.world.signals().is_empty(), "{:?}", h.world.signals());
}

/// Холодный старт: проверка адреса идёт первой, а страна — у ipinfo.
#[test]
fn a_cold_start_checks_the_address_and_then_asks_ipinfo() {
    let h = harness();

    h.controller.tick();
    let phase = h.settle();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.ip.call_count(), 1);
    assert_eq!(h.geo.call_count(), 1);
}

/// Выход сменил интерфейс, а адрес тот же: цели встают сразу, как раньше, затем
/// проверка адреса возвращает их — без ipinfo, и зелёным «На страже», не «Помехами».
#[test]
fn the_same_address_after_a_path_change_resumes_the_targets_without_ipinfo() {
    let h = guarded();

    h.network.tunnel_goes_down();
    let waiting = h.controller.tick();
    assert!(
        matches!(
            waiting,
            GuardPhase::Paused {
                reason: UnprovenReason::ExitNotVerified(_),
                ..
            }
        ),
        "{waiting:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);

    let phase = h.settle();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert_eq!(h.geo.call_count(), 1, "ipinfo не звали: адрес тот же");
    assert!(
        h.controller.snapshot().report.is_some(),
        "страна из запомненного чтения остаётся на экране"
    );
}

/// Чтение переехало на новый отпечаток: следующий такт потерю заново не объявляет.
#[test]
fn the_carried_reading_belongs_to_the_new_path() {
    let h = guarded();
    h.network.tunnel_goes_down();
    h.tick();
    h.world.forget_signals();

    let phase = h.tick();

    assert!(is_protected(&phase), "{phase:?}");
    assert!(h.world.signalled(ProcessSignal::Stop).is_empty());
    assert_eq!(h.geo.call_count(), 1);
}

// --- согласие, адрес другой --------------------------------------------------

/// Новый адрес: пауза «Адрес сменился на X, страна не проверена», затем полная
/// проба с поводом `addressChanged`, и её ответ решает.
#[test]
fn a_new_address_pauses_and_then_the_full_probe_decides() {
    let h = guarded();

    h.geo.now_reports("KZ");
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(
        h.geo.call_count(),
        2,
        "новому адресу нужна страна от ipinfo"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert_eq!(
        h.reporter.recorded().paused[0].reason,
        "Адрес сменился на 203.0.113.177, страна не проверена"
    );

    let triggers: Vec<CheckTrigger> = h.checks.events().iter().map(|c| c.trigger).collect();
    assert!(
        triggers.contains(&CheckTrigger::AddressChanged),
        "полная проба, начатая сменой адреса, пишется с новым поводом: {triggers:?}"
    );
}

#[test]
fn a_new_address_in_a_blocked_country_ends_in_termination_after_the_pause() {
    let h = guarded();

    h.geo.now_reports("RU");
    let phase = h.probe_now();

    assert!(
        matches!(
            &phase,
            GuardPhase::Danger(UnsafeEvidence::BlockedCountry { code, .. }) if code == "RU"
        ),
        "{phase:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert_eq!(h.world.signalled(ProcessSignal::Kill), vec![42]);
}

/// Пока цели стоят, а ipinfo молчит, они остаются стоять: страны для нового адреса нет.
#[test]
fn a_new_address_with_a_silent_ipinfo_keeps_the_targets_paused() {
    let h = guarded();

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
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

// --- расхождение -------------------------------------------------------------

/// Пример владельца: выбрано четыре сервиса… здесь три, но суть та же — один назвал
/// другой адрес. Пауза с причиной `ipServicesDisagree`, ipinfo не зовётся.
#[test]
fn services_that_disagree_pause_the_targets_and_ipinfo_is_not_asked() {
    let h = three_services();

    h.ip.service_names("ifconfig", "198.51.100.7");
    let phase = h.probe_now();

    let GuardPhase::Paused { reason, .. } = &phase else {
        panic!("{phase:?}");
    };
    assert_eq!(
        reason,
        &UnprovenReason::IpServicesDisagree {
            groups: vec![
                AddressGroup {
                    address: SAME.to_string(),
                    services: vec!["geojs".to_string(), "myip".to_string()],
                },
                AddressGroup {
                    address: "198.51.100.7".to_string(),
                    services: vec!["ifconfig".to_string()],
                },
            ]
        }
    );
    assert_eq!(
        reason.display_text(),
        "Сервисы адреса разошлись: geojs, myip — 203.0.113.7; ifconfig — 198.51.100.7"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert_eq!(h.geo.call_count(), 1, "полной пробы нет");

    // Повтор каждые пять секунд — и снова без ipinfo.
    h.probe_now();
    assert_eq!(h.geo.call_count(), 1);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

/// Расхождение — неудача проверки с подробностью, а не рутина.
#[test]
fn a_disagreement_is_recorded_as_a_failed_check_with_the_groups() {
    let h = three_services();

    h.ip.service_names("ifconfig", "198.51.100.7");
    h.probe_now();

    let events = h.checks.events();
    let failed = events
        .iter()
        .find(|c| c.trigger == CheckTrigger::Manual && c.outcome == CheckOutcome::Failed)
        .expect("расхождение пишется как неудача");
    assert_eq!(
        failed.detail.as_deref(),
        Some("Сервисы адреса разошлись: geojs, myip — 203.0.113.7; ifconfig — 198.51.100.7")
    );
    assert_eq!(failed.services.len(), 3, "трассы всех трёх сервисов");
}

/// Сервисы сошлись снова, адрес прежний — цели продолжают, ipinfo не нужен.
#[test]
fn services_agreeing_again_on_the_known_address_resume_the_targets() {
    let h = three_services();
    h.ip.service_names("ifconfig", "198.51.100.7");
    h.probe_now();
    assert_eq!(h.controller.phase().action(), GuardAction::Pause);

    h.ip.services_answer_again();
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert_eq!(h.geo.call_count(), 1);
}

/// Пример владельца из спецификации: четыре сервиса, двое назвали один адрес,
/// один — другой, один молчит: это расхождение, а не согласие двух из четырёх.
#[test]
fn four_selected_with_one_dissenter_and_one_silent_still_disagree() {
    let h = harness();
    h.settings.edit_untracked(|s| {
        for name in ["myip", "ifconfig", "whoami"] {
            s.add_ip_service(extra_service(name)).unwrap();
        }
    });
    assert!(is_protected(&h.guarded()));

    h.ip.service_names("ifconfig", "198.51.100.7");
    h.ip.service_is_silent("whoami");
    let phase = h.probe_now();

    assert!(
        matches!(
            phase,
            GuardPhase::Paused {
                reason: UnprovenReason::IpServicesDisagree { .. },
                ..
            }
        ),
        "{phase:?}"
    );
}

// --- сервисы согласились, а ipinfo назвал другой адрес -------------------------

const SERVICES_SAY: &str = "198.51.100.231";
const IPINFO_SAYS: &str = "198.51.100.99";

/// Новый адрес по сервисам, и полная проба называет другой: провайдер выпустил
/// ipinfo другим выходом, и какой адрес наш, неизвестно. Цели стоят, страна ipinfo
/// в решение не идёт. Пауза, начатая сменой адреса, получает настоящую причину —
/// `ipServicesDisagree` с ipinfo отдельной группой, и эпизод журнала называет её же.
#[test]
fn an_ipinfo_address_that_differs_from_the_services_pauses_with_the_disagreement() {
    let h = guarded();

    h.geo.moves_to_address(SERVICES_SAY);
    h.geo.ipinfo_names(IPINFO_SAYS);
    let phase = h.probe_now();

    let GuardPhase::Paused { reason, .. } = &phase else {
        panic!("{phase:?}");
    };
    assert_eq!(
        reason.display_text(),
        "Сервисы адреса разошлись: geojs — 198.51.100.231; ipinfo — 198.51.100.99"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
    assert!(
        h.world.signalled(ProcessSignal::Resume).is_empty(),
        "страна ipinfo про не тот адрес целей не возвращает"
    );
    assert_eq!(
        h.reporter.recorded().named_reasons,
        ["Сервисы адреса разошлись: geojs — 198.51.100.231; ipinfo — 198.51.100.99"],
        "эпизод журнала получил настоящую причину"
    );
}

/// Пауза с отсчётом от смены адреса: расхождение его не перезапускает.
#[test]
fn the_disagreement_does_not_restart_the_pause_countdown() {
    let h = guarded();
    h.geo.moves_to_address(SERVICES_SAY);
    h.geo.ipinfo_goes_silent(SERVICES_SAY);
    let started = match h.probe_now() {
        GuardPhase::Paused { since, .. } => since,
        other => panic!("{other:?}"),
    };

    h.geo.everything_answers_again();
    h.geo.ipinfo_names(IPINFO_SAYS);
    let phase = h.probe_now();

    let GuardPhase::Paused { since, reason } = phase else {
        panic!("{phase:?}");
    };
    assert_eq!(since, started);
    assert!(matches!(reason, UnprovenReason::IpServicesDisagree { .. }));
}

/// Холодный старт: запомненного чтения нет, пауза ждала ответа — и расхождение
/// становится её настоящей причиной `ipServicesDisagree` с ipinfo отдельной группой.
#[test]
fn a_cold_start_with_diverging_ipinfo_pauses_with_the_disagreement_as_the_reason() {
    let h = harness();
    h.geo.ipinfo_names(IPINFO_SAYS);

    let phase = h.tick();

    let GuardPhase::Paused { reason, .. } = &phase else {
        panic!("{phase:?}");
    };
    assert_eq!(
        reason,
        &UnprovenReason::IpServicesDisagree {
            groups: vec![
                AddressGroup {
                    address: SAME.to_string(),
                    services: vec!["geojs".to_string()],
                },
                AddressGroup {
                    address: IPINFO_SAYS.to_string(),
                    services: vec!["ipinfo".to_string()],
                },
            ]
        }
    );
    assert_eq!(
        reason.display_text(),
        "Сервисы адреса разошлись: geojs — 203.0.113.7; ipinfo — 198.51.100.99"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

/// Чтение B не запоминается: вернулись к прежнему адресу — цели продолжают
/// по запомненному чтению, ipinfo не зовётся.
#[test]
fn the_ipinfo_address_is_not_remembered_as_the_established_reading() {
    let h = guarded();
    h.geo.moves_to_address(SERVICES_SAY);
    h.geo.ipinfo_names(IPINFO_SAYS);
    h.probe_now();
    assert_eq!(h.geo.call_count(), 2);

    h.geo.moves_to_address(SAME);
    h.geo.ipinfo_agrees();
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert_eq!(h.geo.call_count(), 2, "запомненное чтение осталось прежним");
}

/// Дальше обычный цикл: проверка адреса и полная проба повторяются, пока ipinfo
/// расходится, а когда сошлись — решение обычное и цели продолжают.
#[test]
fn the_check_repeats_until_ipinfo_and_the_services_agree() {
    let h = guarded();
    h.geo.moves_to_address(SERVICES_SAY);
    h.geo.ipinfo_names(IPINFO_SAYS);
    h.probe_now();

    let again = h.probe_now();
    assert_eq!(again.action(), GuardAction::Pause, "{again:?}");
    assert_eq!(h.geo.call_count(), 3, "полная проба повторена");

    h.geo.ipinfo_agrees();
    h.geo.now_reports("KZ");
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.world.signalled(ProcessSignal::Resume), vec![42]);
    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
}

/// Ответ получен — любой, включая расхождение: повтор идёт по расписанию
/// раз в пять секунд, а не на каждом такте.
#[test]
fn a_diverging_ipinfo_is_repeated_on_the_schedule_not_every_tick() {
    let h = harness();
    h.geo.ipinfo_names(IPINFO_SAYS);
    h.tick();
    let (asked, probed) = (h.ip.call_count(), h.geo.call_count());

    h.tick();
    h.tick();

    assert_eq!(h.ip.call_count(), asked, "такт не просит проверку заново");
    assert_eq!(h.geo.call_count(), probed);
}

/// Расхождение — неудача проверки с подробностью, и трассы ipinfo рядом с трассами
/// сервисов: журнал показывает, кто что назвал.
#[test]
fn an_ipinfo_divergence_is_recorded_as_a_failed_check_with_both_traces() {
    let h = guarded();
    h.geo.reports_traces();
    h.geo.moves_to_address(SERVICES_SAY);
    h.geo.ipinfo_names(IPINFO_SAYS);
    h.probe_now();

    let events = h.checks.events();
    let failed = events
        .iter()
        .find(|c| c.outcome == CheckOutcome::Failed)
        .expect("расхождение пишется как неудача");
    assert_eq!(
        failed.detail.as_deref(),
        Some("Сервисы адреса разошлись: geojs — 198.51.100.231; ipinfo — 198.51.100.99")
    );
    assert_eq!(names(&failed.services), ["geojs", "ipinfo"]);
    assert_eq!(h.controller.phase().action(), GuardAction::Pause);
}

/// Сервисы и ipinfo сошлись на новом адресе — ничего необычного: решает страна.
#[test]
fn an_ipinfo_address_equal_to_the_services_is_decided_as_before() {
    let h = guarded();

    h.geo.now_reports("RU");
    let phase = h.probe_now();

    assert!(
        matches!(
            &phase,
            GuardPhase::Danger(UnsafeEvidence::BlockedCountry { .. })
        ),
        "{phase:?}"
    );
}

// --- недостаточно ------------------------------------------------------------

/// Сервисы молчат, ipinfo назвал прежний адрес: «Помехи», цели работают.
#[test]
fn silent_services_with_ipinfo_naming_the_known_address_are_interference() {
    let h = guarded();

    h.ip.service_is_silent("geojs");
    let phase = h.probe_now();

    let GuardPhase::Interference { reading, .. } = &phase else {
        panic!("{phase:?}");
    };
    assert_eq!(reading.ip, SAME);
    assert_eq!(phase.action(), GuardAction::Run);
    assert_eq!(
        h.geo.call_count(),
        2,
        "недостаточно — адрес спрашивается у ipinfo"
    );
    assert!(h.world.signals().is_empty());

    let explanation = weto_core::presentation::explanation(&phase);
    assert_eq!(
        explanation.evidence,
        "Сервисы адреса не ответили, ipinfo назвал прежний адрес 203.0.113.7"
    );
    assert_eq!(
        explanation.next,
        "Адрес 203.0.113.7 доказанно тот же — жду ответа сервисов адреса"
    );
    let failed = h
        .checks
        .events()
        .into_iter()
        .find(|c| c.trigger == CheckTrigger::Manual && c.outcome == CheckOutcome::Failed)
        .expect("недостаточно — неудача проверки");
    assert!(failed.detail.is_some());
}

/// Пока сервисы молчат, ipinfo спрашивается на каждой проверке; вернулись — и снова
/// зелёный, без ipinfo.
#[test]
fn services_coming_back_end_the_interference_without_asking_ipinfo() {
    let h = guarded();
    h.ip.service_is_silent("geojs");
    h.probe_now();
    h.probe_now();
    assert_eq!(
        h.geo.call_count(),
        3,
        "по запросу к ipinfo на каждую проверку"
    );

    h.ip.services_answer_again();
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.geo.call_count(), 3);
}

/// Сервисы молчат, а ipinfo назвал другой адрес: его ответ решает как обычный.
#[test]
fn silent_services_with_ipinfo_naming_another_address_are_decided_by_ipinfo() {
    let h = guarded();

    h.ip.service_is_silent("geojs");
    h.geo.now_reports("RU");
    let phase = h.probe_now();

    assert!(
        matches!(
            phase,
            GuardPhase::Danger(UnsafeEvidence::BlockedCountry { .. })
        ),
        "{phase:?}"
    );
}

/// Молчат и сервисы адреса, и ipinfo: ничего не доказано — пауза.
#[test]
fn silence_everywhere_pauses_the_targets() {
    let h = guarded();

    h.geo.everything_goes_silent();
    let phase = h.probe_now();

    assert!(
        matches!(
            phase,
            GuardPhase::Paused {
                reason: UnprovenReason::GeoUnavailable(_),
                ..
            }
        ),
        "{phase:?}"
    );
    assert_eq!(h.world.signalled(ProcessSignal::Stop), vec![42]);
}

// --- неполное чтение ---------------------------------------------------------

/// Подтверждения нет — чтение неполное, и пока цели стоят, полная проба повторяется
/// на каждой проверке: адрес тот же, но страна не доказана.
#[test]
fn an_incomplete_reading_repeats_the_full_probe_until_it_is_complete() {
    let h = harness();
    h.geo.confirmation_goes_silent();
    let phase = h.tick();
    assert!(
        matches!(
            phase,
            GuardPhase::Paused {
                reason: UnprovenReason::ConfirmationUnavailable,
                ..
            }
        ),
        "{phase:?}"
    );
    let probes = h.geo.call_count();

    h.probe_now();
    h.probe_now();
    assert_eq!(
        h.geo.call_count(),
        probes + 2,
        "полная проба на каждой проверке"
    );
    assert_eq!(h.controller.phase().action(), GuardAction::Pause);

    h.geo.confirmation_answers_again();
    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.geo.call_count(), probes + 3);

    h.probe_now();
    assert_eq!(
        h.geo.call_count(),
        probes + 3,
        "чтение полное — ipinfo больше не нужен"
    );
}

// --- список сервисов ---------------------------------------------------------

/// Спрашиваются ровно активные сервисы, в порядке списка настроек.
#[test]
fn only_the_active_services_are_asked() {
    let h = harness();
    h.settings.edit_untracked(|s| {
        s.add_ip_service(extra_service("myip")).unwrap();
        s.add_ip_service(extra_service("ifconfig")).unwrap();
        s.set_ip_service_enabled("myip", false).unwrap();
    });

    h.probe_now();

    assert_eq!(h.ip.last_asked(), vec!["geojs", "ifconfig"]);
}

/// Правка списка сервисов цели не трогает и вердикт не обесценивает: следующая
/// проверка идёт уже по новому списку.
#[test]
fn editing_the_service_list_leaves_the_verdict_and_the_targets_alone() {
    let h = guarded();

    h.settings
        .edit_untracked(|s| drop(s.add_ip_service(extra_service("myip")).unwrap()));
    let quiet = h.tick();
    assert!(is_protected(&quiet), "{quiet:?}");
    assert!(h.world.signals().is_empty());
    assert_eq!(
        h.ip.call_count(),
        1,
        "расписание ещё не подошло, а вердикт свеж"
    );

    let phase = h.probe_now();

    assert!(is_protected(&phase), "{phase:?}");
    assert_eq!(h.ip.last_asked(), vec!["geojs", "myip"]);
    assert_eq!(h.geo.call_count(), 1);
}

// --- что видит экран ---------------------------------------------------------

/// Попап читает из снимка исход последней проверки адреса и время.
#[test]
fn the_snapshot_keeps_the_last_address_check_for_the_popup() {
    use weto_core::ip_service::AddressOutcome;
    let h = three_services();
    h.ip.service_is_silent("ifconfig");

    h.probe_now();

    let snapshot = h.controller.snapshot();
    let check = snapshot.address_check.expect("проверка адреса запомнена");
    assert_eq!(check.outcome(), AddressOutcome::Agreed(SAME.to_string()));
    assert_eq!(check.silent(), vec!["ifconfig".to_string()]);
    assert!(
        snapshot.report.is_some(),
        "страна — из последней полной пробы"
    );
}

// --- журнал: что объясняет эпизод --------------------------------------------

fn names(traces: &[weto_core::diagnostics::GeoServiceTrace]) -> Vec<&str> {
    traces.iter().map(|trace| trace.service.as_str()).collect()
}

/// Эпизод `ipServicesDisagree` обязан нести ответы сервисов, которые его вызвали, а не
/// только трассы давней пробы ipinfo; а адрес и время — те, что решила проверка адреса.
#[test]
fn a_disagreement_episode_carries_the_answers_that_caused_it() {
    let h = harness();
    // Установленное чтение — от пробы, у которой трасса ipinfo уже есть.
    h.geo.reports_traces();
    h.settings.edit_untracked(|s| {
        s.add_ip_service(extra_service("myip")).unwrap();
        s.add_ip_service(extra_service("ifconfig")).unwrap();
    });
    assert!(is_protected(&h.guarded()));

    h.ip.service_names("ifconfig", "198.51.100.7");
    h.probe_now();

    let recorded = h.reporter.recorded();
    let context = recorded.pause_contexts.last().expect("эпизод паузы");
    let checked_at = h
        .controller
        .snapshot()
        .address_check
        .expect("проверка адреса")
        .checked_at;
    assert_eq!(
        names(&context.diagnostics.services),
        ["geojs", "myip", "ifconfig", "ipinfo"],
        "ответы, вызвавшие расхождение, идут первыми, затем трассы установленного чтения"
    );
    assert_eq!(
        context.diagnostics.verdict_origin.as_deref(),
        Some("established"),
        "решила проверка адреса, а не свежая проба"
    );
    assert_eq!(context.diagnostics.probed_at, Some(checked_at));
}

/// Завершение после полной пробы: сперва трассы проверки адреса, потом трассы пробы.
#[test]
fn a_termination_after_a_full_probe_lists_the_address_traces_before_the_probes() {
    let h = guarded();
    h.geo.reports_traces();

    h.geo.now_reports("RU");
    h.probe_now();

    let recorded = h.reporter.recorded();
    let context = recorded.kill_contexts.last().expect("завершение");
    assert_eq!(names(&context.diagnostics.services), ["geojs", "ipinfo"]);
    assert_eq!(
        context.diagnostics.verdict_origin.as_deref(),
        Some("current")
    );
}

// --- журнал проверок: одна запись на попытку ---------------------------------

/// Проверка адреса и следующая за ней полная проба — одна попытка, и запись одна:
/// у пробы, с трассами проверки адреса впереди. Повод — смена адреса.
#[test]
fn an_address_check_followed_by_a_full_probe_is_one_record_with_both_traces() {
    let h = guarded();
    h.geo.reports_traces();
    let before = h.checks.events().len();

    h.geo.now_reports("KZ");
    h.probe_now();

    let events = h.checks.events();
    assert_eq!(events.len(), before + 1, "{events:#?}");
    let record = events.last().unwrap();
    assert_eq!(record.trigger, CheckTrigger::AddressChanged);
    assert_eq!(names(&record.services), ["geojs", "ipinfo"]);
    assert_eq!(record.country.as_deref(), Some("KZ"));
}

/// Не из-за смены адреса — сохраняется исходный повод попытки.
#[test]
fn a_probe_that_follows_silent_services_keeps_the_original_trigger() {
    let h = guarded();
    h.geo.reports_traces();
    let before = h.checks.events().len();

    h.ip.service_is_silent("geojs");
    h.probe_now();

    let events = h.checks.events();
    assert_eq!(events.len(), before + 1, "{events:#?}");
    let record = events.last().unwrap();
    assert_eq!(record.trigger, CheckTrigger::Manual);
    assert_eq!(names(&record.services), ["geojs", "ipinfo"]);
    assert_eq!(
        record.detail.as_deref(),
        Some("сервисы адреса не ответили"),
        "единый текст «Помех» на обеих платформах"
    );
}

/// Холодный старт: чтения нет, полная проба идёт всегда — и одна запись.
#[test]
fn a_cold_start_leaves_one_record_not_two() {
    let h = harness();
    h.geo.reports_traces();

    h.tick();

    let events = h.checks.events();
    assert_eq!(events.len(), 1, "{events:#?}");
    assert_eq!(names(&events[0].services), ["geojs", "ipinfo"]);
}

/// Проверка адреса без полной пробы пишет свою запись по прежним правилам.
#[test]
fn an_address_check_without_a_probe_keeps_its_own_record() {
    let h = three_services();
    h.ip.service_names("ifconfig", "198.51.100.7");
    let before = h.checks.events().len();

    h.probe_now();

    assert_eq!(h.checks.events().len(), before + 1);
}

/// Ответ о недостатке: текст по каждому молчавшему в записи отброшенной проверки.
#[test]
fn a_discarded_insufficient_check_names_each_silent_service_and_its_refusal() {
    let h = guarded();
    h.ip.service_is_silent("geojs");

    h.controller.probe_now();
    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    h.settle();

    let discarded = h
        .checks
        .events()
        .into_iter()
        .find(|c| c.outcome == CheckOutcome::DiscardedSettingsChanged)
        .expect("ответ отброшен");
    let detail = discarded.detail.unwrap_or_default();
    assert!(detail.starts_with("geojs — Сервис не ответил:"), "{detail}");
}

// --- попап после потери вердикта ---------------------------------------------

/// Потеря вердикта гасит и проверку адреса: адрес и «Проверено» прошлого пути
/// выглядели бы как «я всё ещё там».
#[test]
fn losing_the_verdict_clears_the_address_check_on_the_screen() {
    let h = guarded();
    h.probe_now();
    assert!(h.controller.snapshot().address_check.is_some());

    h.network.tunnel_goes_down();
    h.controller.tick();

    let snapshot = h.controller.snapshot();
    assert!(snapshot.report.is_none());
    assert!(
        snapshot.address_check.is_none(),
        "адрес прошлого пути на экране"
    );
}

// --- устаревший ответ --------------------------------------------------------

/// Ответ проверки адреса, начатой при прежних настройках, не применяется.
#[test]
fn an_address_answer_that_outlived_the_settings_is_discarded_and_recorded() {
    let h = guarded();

    h.geo.now_reports("RU");
    h.controller.probe_now();
    h.settings
        .edit(|s| s.blocked_countries.push("DE".to_string()));
    h.settle();

    assert!(h.world.signalled(ProcessSignal::Kill).is_empty());
    assert!(h
        .checks
        .events()
        .iter()
        .any(|c| c.outcome == CheckOutcome::DiscardedSettingsChanged));
}

//! Формулировки для человека: заголовок статуса, цвет щита, три строки
//! объяснения, тексты журнала.
//!
//! Живёт в ядре, а не в UI: это чистое вычисление из состояния, и тестируется
//! оно синхронно, без единого виджета. Порт `UnprovenReason.displayText`,
//! `UnsafeEvidence.displayText`, `GuardVM.statusColor` и `StatusPresentation`
//! с macOS — тексты и цвета обязаны совпадать на обеих платформах дословно.

use crate::guard_machine::GuardPhase;
use crate::pause_ceiling::duration_text;
use crate::policy::{UnprovenReason, UnsafeEvidence};
use crate::process::TargetKind;

impl UnprovenReason {
    pub fn display_text(&self) -> String {
        match self {
            UnprovenReason::GeoUnavailable(detail) => {
                format!("Не удалось определить внешний адрес: {detail}")
            }
            UnprovenReason::AddressChanged { observed } => {
                format!("Адрес сменился на {observed}, страна не проверена")
            }
            UnprovenReason::IpServicesDisagree { groups } => {
                crate::ip_service::disagreement_text(groups)
            }
            UnprovenReason::ConfirmationUnavailable => {
                "Подтверждающие сервисы недоступны".to_string()
            }
            UnprovenReason::ExitNotVerified(cause) => {
                format!("Выход ещё не проверен: {}", cause.display_text())
            }
        }
    }
}

impl UnsafeEvidence {
    pub fn display_text(&self) -> String {
        match self {
            UnsafeEvidence::VpnAppNotRunning => "VPN-приложение не запущено".to_string(),
            UnsafeEvidence::VpnTunnelDown(tunnel) => format!("VPN-туннель {tunnel} не поднят"),
            UnsafeEvidence::TrafficBypassesTunnel { tunnel, via } => {
                format!("трафик идёт мимо туннеля {tunnel} — через {via}")
            }
            UnsafeEvidence::BlacklistedIp(ip) => format!("Адрес {ip} в чёрном списке"),
            UnsafeEvidence::BlockedCountry { code, source } => {
                format!("Обнаружена страна {code} по данным {source}")
            }
            UnsafeEvidence::CountryConflict { primary, confirmed } => {
                format!("Расхождение стран: ipinfo — {primary}, подтверждение — {confirmed}")
            }
            UnsafeEvidence::NotWhitelistedIp(ip) => {
                format!("Адрес {ip} не входит в белый список")
            }
            UnsafeEvidence::NotWhitelistedCountry(code) => {
                format!("Страна {code} не входит в белый список")
            }
            UnsafeEvidence::PauseExpired(ceiling) => {
                format!("Подтверждение не получено за {}", duration_text(*ceiling))
            }
        }
    }
}

/// Цвет щита статуса — порт `GuardStatusColor`/`GuardVM.statusColor` с macOS.
///
/// Решается по фазе, а не по факту летящей пробы: «Проверяю выход» — рабочая
/// фаза, и жёлтый у неё был бы тревогой без единой улики. Тревожный цвет держат
/// только стоящая и завершённая фазы; между ними стоит «Помехи» — та же
/// «На страже» в заголовке, но с доказанно не идеальным ответом, и щит обязан
/// это показать, раз слово больше не показывает.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuardStatusColor {
    Green,
    Yellow,
    Red,
    Grey,
}

pub fn shield_color(phase: &GuardPhase) -> GuardStatusColor {
    match phase {
        // Работают, но про выход ничего не известно — не тревога, а отсутствие
        // данных, тот же серый, что у выключенной охраны.
        GuardPhase::Disabled | GuardPhase::Verifying { .. } => GuardStatusColor::Grey,
        GuardPhase::Protected(_) => GuardStatusColor::Green,
        // Работают, но не идеально: адрес доказанно тот же, а не свежий safe.
        GuardPhase::Interference { .. } => GuardStatusColor::Yellow,
        // Стоят — тревожный цвет держится за паузой, а не за пробой в полёте.
        GuardPhase::Paused { .. } => GuardStatusColor::Yellow,
        GuardPhase::Danger(_) => GuardStatusColor::Red,
    }
}

/// Три строки объяснения: что сделал weto, почему, что дальше. Заголовок —
/// состояние, не причина.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusExplanation {
    pub title: String,
    pub action: String,
    pub evidence: String,
    pub next: String,
}

/// Объяснение состояния тремя строками: что сделано с целями, почему — улика
/// фазы, и что дальше. Отсчёта паузы здесь нет: он стоит на пилюле каждой
/// стоящей цели, и второй такой же над ними только повторял их.
pub fn explanation(phase: &GuardPhase) -> StatusExplanation {
    match phase {
        GuardPhase::Disabled => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели работают".to_string(),
            evidence: "Цели не выбраны — охрана ничего не завершает".to_string(),
            next: "Добавьте приложение или команду в настройках".to_string(),
        },
        // Изменились одни настройки, проба в полёте — и цели работают: про выход
        // правка не говорит ничего. Ни «на паузе», ни отсчёта здесь быть не может.
        // Потеря вердикта по сети сюда не ведёт — она ставит на паузу, и строки
        // у неё паузные: «Цели остановлены» и «Выход ещё не проверен: …».
        GuardPhase::Verifying { cause } => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели работают".to_string(),
            evidence: format!("Прежний вердикт не годится: {}", cause.display_text()),
            next: "Жду ответа сервисов о безопасности выхода".to_string(),
        },
        GuardPhase::Protected(reading) => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели работают".to_string(),
            evidence: exit_description(reading),
            next: "Дальше ничего делать не нужно".to_string(),
        },
        // Это ответ, а не тишина: сервисы адреса не дали согласия, а ipinfo назвал
        // прежний адрес. Считать тут нечего — отсчёта неудачных проб у охраны нет.
        // Причина фазы (`reason`) в текст не идёт: она остаётся полем формата.
        GuardPhase::Interference { reading, .. } => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели работают".to_string(),
            evidence: format!(
                "Сервисы адреса не ответили, ipinfo назвал прежний адрес {}",
                reading.ip
            ),
            next: format!(
                "Адрес {} доказанно тот же — жду ответа сервисов адреса",
                reading.ip
            ),
        },
        GuardPhase::Paused { reason, .. } => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели остановлены".to_string(),
            evidence: reason.display_text(),
            next: "Ждём ответа сервисов; возобновятся при подтверждении безопасного \
                   выхода, без него завершатся по истечении отсчёта"
                .to_string(),
        },
        GuardPhase::Danger(evidence) => StatusExplanation {
            title: phase.title().to_string(),
            action: "Цели завершены".to_string(),
            evidence: evidence.display_text(),
            next: "Запуск запрещён до подтверждения безопасного выхода".to_string(),
        },
    }
}

/// Стоит ли показывать объяснение в попапе. `explanation` остаётся тотальной —
/// отвечает на каждую фазу три непустые строки, — а это отдельное решение
/// о том, что видит пользователь: там, где охрана ничего не сделала с целями
/// (`Disabled` — целей нет, `Protected` — работают штатно, объяснять нечего),
/// попап выглядит так же, как до появления паузы — заголовок, гео-показания,
/// футер целей, без строк объяснения.
pub fn should_explain(phase: &GuardPhase) -> bool {
    !matches!(phase, GuardPhase::Disabled | GuardPhase::Protected(_))
}

fn exit_description(reading: &crate::geo::GeoReading) -> String {
    match (&reading.confirmed_country, &reading.confirm_source) {
        (Some(confirmed), Some(source)) => {
            format!(
                "Выход {}, страна {confirmed} подтверждена {}",
                reading.ip,
                source.name()
            )
        }
        _ => format!(
            "Выход {}, страна {} по данным ipinfo",
            reading.ip, reading.primary_country
        ),
    }
}

/// Что написать, когда целей на машине не запущено. Совет про VPN — часть
/// смысла, а не оформления, поэтому решение живёт здесь и проверяется тестом.
/// Порт `IdleTargetsNotice` с macOS.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IdleTargetsNotice {
    pub text: String,
    /// Появляется только тогда, когда это правда: после срабатывания охраны
    /// цели молчат не потому, что всё хорошо, а потому что VPN уже упал.
    pub hint: Option<String>,
}

/// Совет «VPN можно выключать» правдив ровно в одном состоянии: свежий safe.
/// Под паузой и после доказательства цели молчат не потому, что всё хорошо.
pub fn idle_targets(phase: &GuardPhase) -> IdleTargetsNotice {
    let hint =
        matches!(phase, GuardPhase::Protected(_)).then(|| "— VPN можно выключать".to_string());
    IdleTargetsNotice {
        text: "Цели не запущены".to_string(),
        hint,
    }
}

/// Несёт ли пилюля цели метку `terminal`. Порт `isCommandLine` с macOS, где
/// метки нет только у бандла `.app`. Здесь аналог бандла — ярлык `.desktop`:
/// правило у всех целей бинарник или скрипт, и по нему приложение от команды
/// не отличить, а по тому, что выбрал пользователь, — можно.
/// На Windows аналог ярлыка — `.lnk` из меню «Пуск» (без учёта регистра:
/// Проводник пишет и `.LNK`).
pub fn is_command_line_target(entry: &str) -> bool {
    !(entry.ends_with(".desktop") || entry.to_ascii_lowercase().ends_with(".lnk"))
}

/// Строка показаний: ключ слева, значение справа.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusLine {
    pub key: String,
    pub value: String,
}

pub const UNKNOWN_IP: &str = "неизвестен";
pub const MISSING_VALUE: &str = "—";
pub const CONFIRMATION_LABEL: &str = "подтверждение";

/// Показания по отчёту последней пробы: кто ответил, кто молчит и была ли сеть.
/// Без этого отказ ipinfo выглядел на экране пустыми прочерками.
///
/// Время приходит готовой строкой: перевод в местное требует базы часовых поясов,
/// а ядру запрещено ходить в систему.
pub fn status_lines(report: &crate::geo::GeoProbeReport, checked_at: &str) -> Vec<StatusLine> {
    let mut lines = Vec::new();

    // Адрес есть только когда ipinfo ответил: показывать «неизвестен» рядом
    // с текстом отказа значило бы повторять одно и то же дважды.
    if let Some(ip) = &report.ip {
        lines.push(StatusLine {
            key: "IP".to_string(),
            value: ip.clone(),
        });
    }

    lines.push(StatusLine {
        key: "ipinfo".to_string(),
        value: outcome_text(&report.ipinfo),
    });
    lines.push(StatusLine {
        key: report
            .confirm_source
            .map(|source| source.name().to_string())
            .unwrap_or_else(|| CONFIRMATION_LABEL.to_string()),
        value: outcome_text(&report.confirmation),
    });

    // Про сеть строка нужна лишь когда что-то не сложилось: это ответ
    // на «мой VPN виноват или сервис?».
    if !report.is_fully_answered() {
        lines.push(StatusLine {
            key: "сеть".to_string(),
            value: if report.has_network_path {
                "есть"
            } else {
                "нет"
            }
            .to_string(),
        });
    }

    lines.push(StatusLine {
        key: "Проверено".to_string(),
        value: checked_at.to_string(),
    });
    lines
}

/// Показания, когда адрес проверяют сервисы адреса, а ipinfo со страной спрашивается
/// лишь по нужде: адрес и кто его назвал — из последней проверки, страна — из
/// последней полной пробы (она та же, пока адрес не менялся).
///
/// Время — последней проверки адреса, а не полной пробы. При расхождении строка
/// на адрес: первая с ключом `IP`, следующие с пустым ключом — рендер без ключа.
pub fn address_status_lines(
    report: Option<&crate::geo::GeoProbeReport>,
    check: &crate::ip_service::AddressCheck,
    checked_at: &str,
) -> Vec<StatusLine> {
    use crate::ip_service::{not_answered, AddressOutcome};

    let mut lines = Vec::new();
    let silent = check.silent();
    let silent_text = (!silent.is_empty())
        .then(|| format!("{} {}", silent.join(", "), not_answered(silent.len())));

    // Сервисы согласились на один адрес, а ipinfo назвал другой: расхождение,
    // и ipinfo в нём — отдельная группа. Страна ipinfo про не тот адрес молчит.
    let ipinfo_address = report
        .filter(|report| matches!(report.ipinfo, crate::geo::SourceOutcome::Answered(_)))
        .and_then(|report| report.ip.as_deref());
    if let Some(groups) = crate::ip_service::ipinfo_disagreement(check, ipinfo_address) {
        lines.extend(address_group_rows(&groups));
        lines.push(StatusLine {
            key: "Проверено".to_string(),
            value: checked_at.to_string(),
        });
        return lines;
    }

    match check.outcome() {
        AddressOutcome::Agreed(address) => {
            lines.push(StatusLine {
                key: "IP".to_string(),
                value: address,
            });
            let answered: Vec<&str> = check
                .answers
                .iter()
                .filter(|answer| answer.result.is_ok())
                .map(|answer| answer.name.as_str())
                .collect();
            let mut value = answered.join(", ");
            if let Some(silent_text) = silent_text {
                value = format!("{value}; {silent_text}");
            }
            lines.push(StatusLine {
                key: "Адрес".to_string(),
                value,
            });
            lines.extend(report_rows(report));
        }
        AddressOutcome::Disagreed(groups) => {
            lines.extend(address_group_rows(&groups));
            lines.push(StatusLine {
                key: "ipinfo".to_string(),
                value: report
                    .map(|report| outcome_text(&report.ipinfo))
                    .unwrap_or_else(|| MISSING_VALUE.to_string()),
            });
        }
        AddressOutcome::Insufficient => {
            if let Some(report) = report {
                if let (Some(ip), crate::geo::SourceOutcome::Answered(_)) =
                    (&report.ip, &report.ipinfo)
                {
                    lines.push(StatusLine {
                        key: "IP".to_string(),
                        value: format!("{ip} — ipinfo"),
                    });
                }
            }
            lines.push(StatusLine {
                key: "Адрес".to_string(),
                value: silent_text.unwrap_or_else(|| "нет согласия".to_string()),
            });
            lines.extend(report_rows(report));
        }
    }

    lines.push(StatusLine {
        key: "Проверено".to_string(),
        value: checked_at.to_string(),
    });
    lines
}

/// Строка на адрес: первая с ключом `IP`, следующие без ключа.
fn address_group_rows(groups: &[crate::ip_service::AddressGroup]) -> Vec<StatusLine> {
    groups
        .iter()
        .enumerate()
        .map(|(index, group)| StatusLine {
            key: if index == 0 { "IP" } else { "" }.to_string(),
            value: format!("{} — {}", group.address, group.services.join(", ")),
        })
        .collect()
}

/// Строки ipinfo и подтверждения по последней полной пробе; про сеть — только
/// когда проба не сложилась, как и у `status_lines`.
fn report_rows(report: Option<&crate::geo::GeoProbeReport>) -> Vec<StatusLine> {
    let Some(report) = report else {
        return vec![
            StatusLine {
                key: "ipinfo".to_string(),
                value: MISSING_VALUE.to_string(),
            },
            StatusLine {
                key: CONFIRMATION_LABEL.to_string(),
                value: MISSING_VALUE.to_string(),
            },
        ];
    };
    let mut rows = vec![
        StatusLine {
            key: "ipinfo".to_string(),
            value: outcome_text(&report.ipinfo),
        },
        StatusLine {
            key: report
                .confirm_source
                .map(|source| source.name().to_string())
                .unwrap_or_else(|| CONFIRMATION_LABEL.to_string()),
            value: outcome_text(&report.confirmation),
        },
    ];
    if !report.is_fully_answered() {
        rows.push(StatusLine {
            key: "сеть".to_string(),
            value: if report.has_network_path {
                "есть"
            } else {
                "нет"
            }
            .to_string(),
        });
    }
    rows
}

/// Пробы ещё не было — холодный старт или VPN не поднят.
pub fn status_lines_without_report() -> Vec<StatusLine> {
    vec![
        StatusLine {
            key: "IP".to_string(),
            value: UNKNOWN_IP.to_string(),
        },
        StatusLine {
            key: "ipinfo".to_string(),
            value: MISSING_VALUE.to_string(),
        },
        StatusLine {
            key: CONFIRMATION_LABEL.to_string(),
            value: MISSING_VALUE.to_string(),
        },
    ]
}

fn outcome_text(outcome: &crate::geo::SourceOutcome) -> String {
    match outcome {
        crate::geo::SourceOutcome::Answered(value) => value.clone(),
        crate::geo::SourceOutcome::Failed(failure) => failure.display_text(),
        crate::geo::SourceOutcome::NotRequested => "не запрашивалось".to_string(),
    }
}

/// Что стоит за целью — и почему её не нашли, если не нашли. Порт
/// `GuardVM.resolvedDescription`, тексты дословно оттуда.
///
/// `found` — путь того, что запустится, если граница его нашла на диске;
/// `None` — не нашла. Сама граница «не найдено» не сообщает: цель, которой
/// на машине нет, для неё не ошибка, а цель, которую ещё не установили, —
/// поэтому вопрос задаёт экран, а отвечают ему здесь.
///
/// Одного «не найдено в системе» мало: имя ищется по списку каталогов,
/// и не найтись оно может просто потому, что инструмент лежит в своём.
/// Подсказка про полный путь — единственный выход, который у пользователя
/// есть прямо сейчас. Вида `appBundle` на Linux нет, поэтому и строки
/// «приложение:» здесь не бывает.
pub fn target_description(entry: &str, kind: TargetKind, found: Option<&str>) -> String {
    let Some(path) = found else {
        return if crate::path_text::file_name(entry) != entry {
            "не найдено: по этому пути нет исполняемого файла".to_string()
        } else if cfg!(windows) && kind == TargetKind::Binary {
            // Процесс узнаётся по имени программы (`path_text::names_program`).
            format!(
                "по имени программы: {}.exe",
                crate::path_text::program_stem(entry)
            )
        } else {
            "не найдено по имени — укажите полный путь к файлу".to_string()
        };
    };
    match kind {
        TargetKind::Binary => format!("бинарник: {path}"),
        TargetKind::Script => format!("скрипт: {path}"),
    }
}

/// Имя цели, у которой нет ярлыка: введённое имя или последний сегмент
/// введённого пути — как `TargetResolver` на macOS.
///
/// Развёрнутый путь для имени не годится: у инструментов из версионного
/// каталога (`~/.local/share/claude/versions/2.1.241`) последний сегмент —
/// номер версии, и цель подписывалась бы им.
pub fn target_fallback_name(entry: &str) -> String {
    crate::path_text::file_name(entry).to_string()
}

/// Диалог: заголовок, текст и подписи кнопок. Тексты диалогов удаления общие
/// для платформ (macOS `MaintenanceCard`), поэтому живут здесь.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DialogText {
    pub title: String,
    pub message: String,
    pub confirm: String,
    pub cancel: String,
}

/// Подтверждение удаления.
pub fn uninstall_confirmation() -> DialogText {
    DialogText {
        title: "Удалить Weto?".to_string(),
        message: "Будут удалены приложение, автозапуск, настройки, журнал и токен ipinfo. \
                  Действие необратимо."
            .to_string(),
        confirm: "Удалить".to_string(),
        cancel: "Отмена".to_string(),
    }
}

/// Кто остался стоять после выхода охраны, когда удаление уже решено: имена
/// и pid (имя — из пути учёта: цель, снятую с охраны, по имени не найти).
/// Второй исход — выход, а не «ничего не делать»: охрана к этому моменту
/// остановлена необратимо, тумблера у неё нет.
///
/// Совет, как вернуть программы без Weto, зависит от системы: на Linux и macOS —
/// `fg` в их терминале, на Windows job control нет, и приостановленный процесс
/// возобновляет Монитор ресурсов. Остальное дословно общее.
pub fn standing_after_uninstall(standing: &[(String, i32)]) -> DialogText {
    let list = standing
        .iter()
        .map(|(path, pid)| format!("{} (pid {pid})", crate::path_text::file_name(path)))
        .collect::<Vec<String>>()
        .join(", ");
    let advice = if cfg!(windows) {
        "только через «Возобновить процесс» в Мониторе ресурсов"
    } else {
        "только командой fg в их терминале"
    };
    DialogText {
        title: "Эти программы Weto поставил на паузу, и они ещё не продолжились:".to_string(),
        message: format!(
            "{list}\n\nОхрана уже остановлена и обратно не включится: Weto придётся \
             запустить заново.\n\nЕсли удалить Weto сейчас, вернуть эти программы \
             будет некому — {advice}. Если не удалять, \
             их разберёт следующий запуск: учёт остановленных цел."
        ),
        confirm: "Удалить всё равно".to_string(),
        cancel: "Не удалять и закрыть Weto".to_string(),
    }
}

/// Текст уведомления: заголовок и тело.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotificationText {
    pub title: String,
    pub body: String,
}

/// Уведомление о завершении — дословно как на macOS
/// (`UserNotificationGuardNotifier.notifyTerminated` с текстом из
/// `GuardVM.terminateTargets`): заголовок общий, а цели, причина и число —
/// в теле. Число — процессы, а не цели: «claude ×34» — тридцать четыре
/// завершённых процесса. Одно на Linux и Windows.
pub fn terminated_notification(
    target_names: &[String],
    reason: &str,
    killed_count: usize,
) -> NotificationText {
    NotificationText {
        title: "Weto: процессы завершены".to_string(),
        body: format!(
            "{}: {reason}. Завершено процессов: {killed_count}.",
            target_names.join(", ")
        ),
    }
}

/// Терминальная цель под паузой потеряла терминал (только там, где есть job
/// control). Порт macOS `GuardNotifying.notifyBackgrounded`.
pub fn backgrounded_notification(target_name: &str) -> NotificationText {
    NotificationText {
        title: format!("Weto: {target_name} вернулся в фон"),
        body: "Процесс на паузе потерял терминал. Когда пауза снимется, Weto вернёт его сам или подскажет, что ввести.".to_string(),
    }
}

/// Подтверждение «Закрыть Weto?» — одно на два входа: кнопку «Закрыть
/// приложение» в «Обслуживании» и пункт «Выход» в трее. Дословно как на macOS
/// (`MaintenanceCard.confirmClose`).
pub fn close_confirmation() -> DialogText {
    DialogText {
        title: "Закрыть Weto?".to_string(),
        message: "Приложение завершится и перестанет охранять цели. Настройки, журнал \
                  и автозапуск сохранятся: если автозапуск включён, Weto вернётся \
                  при следующем входе в систему."
            .to_string(),
        confirm: "Закрыть".to_string(),
        cancel: "Отмена".to_string(),
    }
}

/// Пояснение к формату ввода цели. Примеры — свои у системы: на Windows нет
/// ни `nano`, ни `/usr/bin`.
pub const TARGET_ENTRY_HINT: &str = if cfg!(windows) {
    "Имя команды (claude) или путь (C:\\Program Files\\Git\\bin\\git.exe). \
     Дочерние процессы завершаются вместе с родителем."
} else {
    "Имя команды (nano) или путь (/usr/bin/curl). \
     Дочерние процессы завершаются вместе с родителем."
};

/// Пояснение к формату записи чёрного и белого списков.
pub const GEO_ENTRY_HINT: &str = "Код страны из двух букв (RU), IP-адрес (203.0.113.7) \
     или диапазон CIDR (203.0.113.0/24).";

/// Пояснение к токену ipinfo.
pub const TOKEN_HINT: &str =
    "Ключ ipinfo.io — единственного сервиса, который называет адрес выхода. \
     Без ключа проверять нечем: цели встают на паузу и по таймауту завершаются. \
     Ключ бесплатный: ipinfo.io → Sign Up → Dashboard → API Token. \
     Хранится отдельно от настроек и в выгрузку журнала не попадает.";

/// Пояснение к таймауту паузы.
pub const TIMEOUT_HINT: &str =
    "Сколько цели стоят на паузе, если сервисы не подтвердили безопасный выход. \
     Подтверждение пришло — цели продолжают работу, не пришло за это время — \
     завершаются. Отсчёт идёт от начала паузы, новое значение действует сразу, \
     в том числе на текущую паузу.";

/// Знак маски токена.
pub const MASK_DOT: char = '•';

/// Что стоит в поле токена. В фокусе — сам токен: его правят, и правка
/// маски сохраняла бы точки. Вне фокуса — маска: хвост токена, а не сам
/// токен, — подтвердить «тот ли ключ» так можно, а подсмотреть через плечо
/// нет. Порт `onChange(of: isTokenFocused)` из `NetworkSettingsCard`.
pub fn token_field_text(stored: &str, focused: bool) -> String {
    if focused {
        stored.to_string()
    } else {
        mask(stored)
    }
}

/// Что сохранить из поля токена, если сохранять есть что.
///
/// Точка маски в настоящем токене не встречается, поэтому текст с ней — маска
/// или её обломок, а не ввод: так маска не уходит в хранилище ни целой,
/// ни правленой. Совпавший с записанным текст — показ токена при входе
/// в поле, а не правка.
pub fn token_to_save(text: &str, stored: &str) -> Option<String> {
    if text.contains(MASK_DOT) {
        return None;
    }
    let value = text.trim();
    (value != stored).then(|| value.to_string())
}

fn mask(token: &str) -> String {
    let length = token.chars().count();
    if length == 0 {
        return String::new();
    }
    let dots = |count: usize| MASK_DOT.to_string().repeat(count);
    if length <= 4 {
        return dots(length);
    }
    let tail: String = token.chars().skip(length - 4).collect();
    format!("{}{tail}", dots(length - 4))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Текст на Linux — дословно прежний, macOS-овский; имя — последний сегмент
    /// пути любой из двух форм.
    #[test]
    fn the_standing_dialog_names_programs_and_keeps_the_shared_wording() {
        let dialog = standing_after_uninstall(&[
            ("/home/me/.local/bin/claude".to_string(), 4200),
            (r"C:\tools\codex.exe".to_string(), 4300),
        ]);

        assert!(dialog
            .message
            .starts_with("claude (pid 4200), codex.exe (pid 4300)\n\n"));
        assert_eq!(dialog.confirm, "Удалить всё равно");
        assert_eq!(dialog.cancel, "Не удалять и закрыть Weto");
        if !cfg!(windows) {
            assert!(dialog
                .message
                .contains("только командой fg в их терминале. Если не удалять"));
        }
    }

    /// Путь Windows — тоже путь: подсказка «укажите полный путь» к нему
    /// не относится.
    #[test]
    fn a_missing_windows_path_is_described_as_a_path() {
        assert_eq!(
            target_description(r"C:\tools\claude.exe", TargetKind::Binary, None),
            "не найдено: по этому пути нет исполняемого файла"
        );
    }

    /// Голое имя, которого нет в `PATH`, на Windows — имя программы: процесс
    /// узнаётся по нему, и подсказка про полный путь там была бы неправдой.
    #[cfg(windows)]
    #[test]
    fn a_bare_windows_name_is_described_as_a_program_name() {
        assert_eq!(
            target_description("Claude", TargetKind::Binary, None),
            "по имени программы: Claude.exe"
        );
        assert_eq!(
            target_description("claude.exe", TargetKind::Binary, None),
            "по имени программы: claude.exe"
        );
    }
    use crate::diagnostics::StalenessCause;
    use crate::geo::{ConfirmSource, GeoReading};
    use crate::policy::UnsafeEvidence;
    use std::time::Duration;
    use std::time::UNIX_EPOCH;

    fn reading() -> GeoReading {
        GeoReading {
            ip: "203.0.113.28".to_string(),
            primary_country: "KZ".to_string(),
            confirmed_country: Some("KZ".to_string()),
            confirm_source: Some(ConfirmSource::Freeipapi),
        }
    }

    fn t0() -> std::time::SystemTime {
        UNIX_EPOCH + Duration::from_secs(1_000_000)
    }

    /// Тексты обязаны совпадать с macOS дословно: это один продукт,
    /// а не два похожих.
    #[test]
    fn whitelist_reasons_speak_russian() {
        assert_eq!(
            UnsafeEvidence::NotWhitelistedIp("203.0.113.28".to_string()).display_text(),
            "Адрес 203.0.113.28 не входит в белый список"
        );
        assert_eq!(
            UnsafeEvidence::NotWhitelistedCountry("DE".to_string()).display_text(),
            "Страна DE не входит в белый список"
        );
    }

    /// Цвет щита — шесть фаз, четыре цвета: `verifying` красит серым, как
    /// и `disabled` — это не тревога, а отсутствие данных.
    #[test]
    fn shield_colour_follows_the_six_phases() {
        assert_eq!(shield_color(&GuardPhase::Disabled), GuardStatusColor::Grey);
        assert_eq!(
            shield_color(&GuardPhase::Verifying {
                cause: StalenessCause::ColdStart
            }),
            GuardStatusColor::Grey,
            "рабочая фаза, а не тревога"
        );
        assert_eq!(
            shield_color(&GuardPhase::Protected(reading())),
            GuardStatusColor::Green
        );
        assert_eq!(
            shield_color(&GuardPhase::Interference {
                reading: reading(),
                reason: UnprovenReason::ConfirmationUnavailable
            }),
            GuardStatusColor::Yellow
        );
        assert_eq!(
            shield_color(&GuardPhase::Paused {
                since: t0(),
                reason: UnprovenReason::ConfirmationUnavailable
            }),
            GuardStatusColor::Yellow
        );
        assert_eq!(
            shield_color(&GuardPhase::Danger(UnsafeEvidence::PauseExpired(
                Duration::from_secs(60)
            ))),
            GuardStatusColor::Red
        );
    }

    /// Тексты улик туннеля — дословно те же, что на macOS: журнал и статус
    /// терминальной версии читают их на обеих платформах.
    #[test]
    fn tunnel_evidence_names_the_tunnel_and_the_carrier() {
        assert_eq!(
            UnsafeEvidence::VpnTunnelDown("wg0".to_string()).display_text(),
            "VPN-туннель wg0 не поднят"
        );
        assert_eq!(
            UnsafeEvidence::TrafficBypassesTunnel {
                tunnel: "wg0".to_string(),
                via: "eth0".to_string(),
            }
            .display_text(),
            "трафик идёт мимо туннеля wg0 — через eth0"
        );
    }

    /// Таблица «состояние × причина» без пустых клеток: каждая фаза с каждой
    /// уликой даёт три непустые строки, а заголовок — ровно `GuardPhase::title`.
    #[test]
    fn every_phase_and_reason_combination_has_three_lines() {
        let reasons = [
            UnprovenReason::GeoUnavailable("таймаут запроса".to_string()),
            UnprovenReason::AddressChanged {
                observed: "198.51.100.7".to_string(),
            },
            UnprovenReason::ConfirmationUnavailable,
        ];
        let evidence = [
            UnsafeEvidence::VpnAppNotRunning,
            UnsafeEvidence::VpnTunnelDown("wg0".to_string()),
            UnsafeEvidence::TrafficBypassesTunnel {
                tunnel: "wg0".to_string(),
                via: "eth0".to_string(),
            },
            UnsafeEvidence::BlacklistedIp("203.0.113.28".to_string()),
            UnsafeEvidence::BlockedCountry {
                code: "RU".to_string(),
                source: "ipinfo".to_string(),
            },
            UnsafeEvidence::CountryConflict {
                primary: "KZ".to_string(),
                confirmed: "DE".to_string(),
            },
            UnsafeEvidence::NotWhitelistedIp("203.0.113.28".to_string()),
            UnsafeEvidence::NotWhitelistedCountry("KZ".to_string()),
            UnsafeEvidence::PauseExpired(Duration::from_secs(60)),
        ];

        let mut phases = vec![GuardPhase::Disabled, GuardPhase::Protected(reading())];
        phases.push(GuardPhase::Verifying {
            cause: StalenessCause::ConfigurationChanged,
        });
        // Пауза, ждущая ответа, — у каждой причины несвежести, кроме правки одних
        // настроек: та до паузы не доводит.
        for cause in [
            StalenessCause::ColdStart,
            StalenessCause::NetworkChanged,
            StalenessCause::ConfigurationAndNetworkChanged,
        ] {
            phases.push(GuardPhase::Paused {
                since: t0(),
                reason: UnprovenReason::ExitNotVerified(cause),
            });
        }
        for reason in &reasons {
            phases.push(GuardPhase::Paused {
                since: t0(),
                reason: reason.clone(),
            });
            phases.push(GuardPhase::Interference {
                reading: reading(),
                reason: reason.clone(),
            });
        }
        for evidence in &evidence {
            phases.push(GuardPhase::Danger(evidence.clone()));
        }

        for phase in phases {
            let text = explanation(&phase);
            for value in [&text.title, &text.action, &text.evidence, &text.next] {
                assert!(!value.is_empty(), "пустая клетка у {phase:?}");
            }
            assert_eq!(text.title, phase.title());
        }
    }

    /// «Проверка» осталась только у правки одних настроек: про выход она
    /// не говорит ничего, и цели работают.
    #[test]
    fn verifying_explains_the_lost_verdict_while_targets_keep_running() {
        let phase = GuardPhase::Verifying {
            cause: StalenessCause::ConfigurationChanged,
        };
        let text = explanation(&phase);
        assert_eq!(text.title, "Проверяю выход");
        assert_eq!(text.action, "Цели работают");
        assert_eq!(
            text.evidence,
            "Прежний вердикт не годится: изменились настройки"
        );
        assert_eq!(text.next, "Жду ответа сервисов о безопасности выхода");
    }

    /// Пауза, ждущая первого ответа, — та же проверка в заголовке, но цели
    /// стоят, и строка улики называет, чем прежний вердикт перестал годиться.
    /// Тексты дословно с macOS (`UnprovenReason.displayText`).
    #[test]
    fn a_pause_awaiting_the_answer_is_a_check_while_targets_stand() {
        let phase = GuardPhase::Paused {
            since: t0(),
            reason: UnprovenReason::ExitNotVerified(StalenessCause::NetworkChanged),
        };
        let text = explanation(&phase);
        assert_eq!(text.title, "Проверяю выход");
        assert_eq!(text.action, "Цели остановлены");
        assert_eq!(
            text.evidence,
            "Выход ещё не проверен: сменился выход в сеть"
        );
        assert_eq!(shield_color(&phase), GuardStatusColor::Yellow);
        assert_eq!(
            UnprovenReason::ExitNotVerified(StalenessCause::ColdStart).display_text(),
            "Выход ещё не проверен: вердикта ещё не было"
        );
    }

    #[test]
    fn protected_names_the_exit() {
        let text = explanation(&GuardPhase::Protected(reading()));
        assert_eq!(text.action, "Цели работают");
        assert_eq!(
            text.evidence,
            "Выход 203.0.113.28, страна KZ подтверждена freeipapi"
        );
        assert_eq!(text.next, "Дальше ничего делать не нужно");
    }

    #[test]
    fn interference_names_the_evidence_and_the_proven_address() {
        let detail = "таймаут запроса".to_string();
        let phase = GuardPhase::Interference {
            reading: reading(),
            reason: UnprovenReason::GeoUnavailable(detail.clone()),
        };
        let text = explanation(&phase);
        assert_eq!(text.title, "На страже");
        assert_eq!(text.action, "Цели работают");
        assert_eq!(
            text.evidence,
            "Сервисы адреса не ответили, ipinfo назвал прежний адрес 203.0.113.28"
        );
        assert_eq!(
            text.next,
            "Адрес 203.0.113.28 доказанно тот же — жду ответа сервисов адреса"
        );
    }

    #[test]
    fn paused_explains_the_ceiling() {
        let phase = GuardPhase::Paused {
            since: t0(),
            reason: UnprovenReason::ConfirmationUnavailable,
        };
        let text = explanation(&phase);
        assert_eq!(text.title, "Выход не подтверждён");
        assert_eq!(text.action, "Цели остановлены");
        assert_eq!(text.evidence, "Подтверждающие сервисы недоступны");
        assert_eq!(
            text.next,
            "Ждём ответа сервисов; возобновятся при подтверждении безопасного выхода, \
             без него завершатся по истечении отсчёта"
        );
    }

    #[test]
    fn danger_forbids_launch() {
        let phase = GuardPhase::Danger(UnsafeEvidence::BlockedCountry {
            code: "RU".to_string(),
            source: "ipinfo".to_string(),
        });
        let text = explanation(&phase);
        assert_eq!(text.action, "Цели завершены");
        assert_eq!(text.evidence, "Обнаружена страна RU по данным ipinfo");
        assert_eq!(
            text.next,
            "Запуск запрещён до подтверждения безопасного выхода"
        );
    }

    #[test]
    fn disabled_tells_what_to_do() {
        let text = explanation(&GuardPhase::Disabled);
        assert_eq!(text.action, "Цели работают");
        assert_eq!(
            text.evidence,
            "Цели не выбраны — охрана ничего не завершает"
        );
        assert_eq!(text.next, "Добавьте приложение или команду в настройках");
    }

    #[test]
    fn the_expired_evidence_names_its_own_ceiling() {
        assert_eq!(
            UnsafeEvidence::PauseExpired(Duration::from_secs(300)).display_text(),
            "Подтверждение не получено за 5 мин"
        );
        assert_eq!(
            UnsafeEvidence::PauseExpired(Duration::from_secs(60)).display_text(),
            "Подтверждение не получено за 1 мин"
        );
    }

    /// Отсчёт до завершения стоит на пилюле каждой стоящей цели — в строке «что
    /// дальше» он только повторял их: два одинаковых таймера на одном экране.
    #[test]
    fn paused_does_not_repeat_the_countdown_the_pills_show() {
        let phase = GuardPhase::Paused {
            since: t0(),
            reason: UnprovenReason::ConfirmationUnavailable,
        };
        let text = explanation(&phase);
        assert!(!text.next.contains(" с "), "секунд в объяснении нет");
        assert!(!text.next.contains(':'), "минут в объяснении нет");
    }

    /// Там, где охрана ничего не сделала с целями — целей нет (`Disabled`) или
    /// они работают штатно (`Protected`) — попап не объясняет ничего. Остальные
    /// четыре фазы объясняют себя всегда.
    #[test]
    fn explanation_is_shown_only_where_something_happened_to_targets() {
        assert!(!should_explain(&GuardPhase::Disabled));
        assert!(!should_explain(&GuardPhase::Protected(reading())));

        assert!(should_explain(&GuardPhase::Verifying {
            cause: StalenessCause::ColdStart
        }));
        assert!(should_explain(&GuardPhase::Interference {
            reading: reading(),
            reason: UnprovenReason::ConfirmationUnavailable
        }));
        assert!(should_explain(&GuardPhase::Paused {
            since: t0(),
            reason: UnprovenReason::ConfirmationUnavailable
        }));
        assert!(should_explain(&GuardPhase::Danger(
            UnsafeEvidence::PauseExpired(Duration::from_secs(60))
        )));
    }

    /// Совет «VPN можно выключать» имеет смысл ровно в одном состоянии — когда
    /// охрана на страже и подтвердила безопасность.
    #[test]
    fn idle_targets_hint_offers_to_disconnect_only_when_protected() {
        let notice = idle_targets(&GuardPhase::Protected(reading()));
        assert_eq!(notice.text, "Цели не запущены");
        assert_eq!(notice.hint.as_deref(), Some("— VPN можно выключать"));
    }

    /// После срабатывания охраны цели молчат не потому, что всё хорошо:
    /// VPN уже выключен, и советовать выключить его — ложь.
    #[test]
    fn idle_targets_hint_is_silent_after_the_kill_switch() {
        let notice = idle_targets(&GuardPhase::Danger(UnsafeEvidence::VpnAppNotRunning));
        assert_eq!(notice.text, "Цели не запущены");
        assert_eq!(notice.hint, None);
    }

    #[test]
    fn idle_targets_hint_is_silent_while_paused_or_verifying() {
        assert_eq!(
            idle_targets(&GuardPhase::Paused {
                since: t0(),
                reason: UnprovenReason::ConfirmationUnavailable
            })
            .hint,
            None
        );
        assert_eq!(
            idle_targets(&GuardPhase::Verifying {
                cause: StalenessCause::ColdStart
            })
            .hint,
            None
        );
    }

    /// Метка `terminal` — у всякой цели, кроме ярлыка `.desktop`: ярлык здесь
    /// и есть приложение (на macOS — бандл `.app`), а бинарник, скрипт или
    /// команда — то, что живёт в терминале. Порт `isCommandLine: kind != .appBundle`.
    #[test]
    fn only_a_desktop_entry_is_not_a_command_line_target() {
        assert!(!is_command_line_target(
            "/usr/share/applications/firefox.desktop"
        ));
        assert!(is_command_line_target("claude"));
        assert!(is_command_line_target("/usr/bin/nano"));
        assert!(is_command_line_target("/home/me/.local/bin/qwen"));
        // Слово в середине пути ярлыком цель не делает.
        assert!(is_command_line_target("/opt/app.desktop/bin/run"));
    }

    #[test]
    fn idle_targets_hint_is_silent_when_guard_is_off() {
        assert_eq!(idle_targets(&GuardPhase::Disabled).hint, None);
    }

    /// Подпись строки — имя сервиса, который реально ответил: подтверждающих
    /// два, и показывать чужое имя было бы ложью.
    #[test]
    fn the_confirming_service_is_named_by_its_own_name() {
        let report = crate::geo::GeoProbeReport {
            ip: Some("1.2.3.4".into()),
            ipinfo: crate::geo::SourceOutcome::Answered("NL".into()),
            confirmation: crate::geo::SourceOutcome::Answered("NL".into()),
            confirm_source: Some(crate::geo::ConfirmSource::Geojs),
            has_network_path: true,
            checked_at: std::time::SystemTime::UNIX_EPOCH,
            traces: Vec::new(),
        };

        let lines = status_lines(&report, "12:00:00");
        let keys: Vec<&str> = lines.iter().map(|l| l.key.as_str()).collect();

        assert_eq!(keys, ["IP", "ipinfo", "geojs", "Проверено"]);
        assert_eq!(lines[3].value, "12:00:00");
    }

    /// Отказ ipinfo не должен выглядеть пустыми прочерками: адреса нет вовсе,
    /// причина названа словами, и появляется строка про сеть — это ответ
    /// на «мой VPN виноват или сервис?».
    #[test]
    fn a_failed_probe_names_the_reason_and_reports_the_network() {
        let report = crate::geo::GeoProbeReport {
            ip: None,
            ipinfo: crate::geo::SourceOutcome::Failed(crate::geo::GeoFailure::RateLimited(429)),
            confirmation: crate::geo::SourceOutcome::NotRequested,
            confirm_source: None,
            has_network_path: false,
            checked_at: std::time::SystemTime::UNIX_EPOCH,
            traces: Vec::new(),
        };

        let lines = status_lines(&report, "12:00:00");
        let keys: Vec<&str> = lines.iter().map(|l| l.key.as_str()).collect();

        assert_eq!(keys, ["ipinfo", "подтверждение", "сеть", "Проверено"]);
        assert!(lines[0].value.contains("лимит запросов"));
        assert_eq!(lines[1].value, "не запрашивалось");
        assert_eq!(lines[2].value, "нет");
    }

    fn full_report(ip: &str) -> crate::geo::GeoProbeReport {
        crate::geo::GeoProbeReport {
            ip: Some(ip.into()),
            ipinfo: crate::geo::SourceOutcome::Answered("KZ".into()),
            confirmation: crate::geo::SourceOutcome::Answered("KZ".into()),
            confirm_source: Some(crate::geo::ConfirmSource::Freeipapi),
            has_network_path: true,
            checked_at: std::time::SystemTime::UNIX_EPOCH,
            traces: Vec::new(),
        }
    }

    fn check_of(answers: &[(&str, Option<&str>)]) -> crate::ip_service::AddressCheck {
        crate::ip_service::AddressCheck {
            answers: answers
                .iter()
                .map(|(name, address)| crate::ip_service::ServiceAnswer {
                    name: name.to_string(),
                    result: address.map(str::to_string).ok_or(
                        crate::ip_service::AddressFailure::Network("таймаут запроса".into()),
                    ),
                })
                .collect(),
            traces: Vec::new(),
            checked_at: std::time::SystemTime::UNIX_EPOCH,
        }
    }

    fn pairs(lines: &[StatusLine]) -> Vec<(&str, &str)> {
        lines
            .iter()
            .map(|line| (line.key.as_str(), line.value.as_str()))
            .collect()
    }

    #[test]
    fn an_agreed_address_shows_who_named_it_and_the_country_from_the_full_probe() {
        let check = check_of(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
        ]);
        let lines = address_status_lines(Some(&full_report("203.0.113.28")), &check, "14:02:11");
        assert_eq!(
            pairs(&lines),
            [
                ("IP", "203.0.113.28"),
                ("Адрес", "geojs, myip"),
                ("ipinfo", "KZ"),
                ("freeipapi", "KZ"),
                ("Проверено", "14:02:11"),
            ]
        );
    }

    #[test]
    fn silent_services_are_named_after_the_ones_that_answered() {
        let one = check_of(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
            ("ifconfig", None),
        ]);
        let lines = address_status_lines(Some(&full_report("203.0.113.28")), &one, "14:02:11");
        assert_eq!(lines[1].value, "geojs, myip; ifconfig не ответил");

        let two = check_of(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
            ("ifconfig", None),
            ("whoami", None),
        ]);
        let lines = address_status_lines(Some(&full_report("203.0.113.28")), &two, "14:02:11");
        assert_eq!(lines[1].value, "geojs, myip; ifconfig, whoami не ответили");
    }

    #[test]
    fn a_disagreement_lists_every_address_with_its_services() {
        let check = check_of(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
            ("ifconfig", Some("198.51.100.7")),
        ]);
        let lines = address_status_lines(None, &check, "14:02:11");
        assert_eq!(
            pairs(&lines),
            [
                ("IP", "203.0.113.28 — geojs, myip"),
                ("", "198.51.100.7 — ifconfig"),
                ("ipinfo", "—"),
                ("Проверено", "14:02:11"),
            ]
        );
    }

    /// Сервисы согласились на A, а ipinfo назвал B: пауза `ipServicesDisagree`
    /// показывает оба адреса теми же строками, что и расхождение самих сервисов, —
    /// ipinfo отдельной группой. Страна ipinfo про чужой адрес в строки не идёт.
    #[test]
    fn an_ipinfo_address_that_differs_from_the_agreed_one_is_listed_as_its_own_group() {
        let check = check_of(&[
            ("geojs", Some("203.0.113.28")),
            ("myip", Some("203.0.113.28")),
        ]);
        let lines = address_status_lines(Some(&full_report("198.51.100.7")), &check, "14:02:11");
        assert_eq!(
            pairs(&lines),
            [
                ("IP", "203.0.113.28 — geojs, myip"),
                ("", "198.51.100.7 — ipinfo"),
                ("Проверено", "14:02:11"),
            ]
        );
    }

    #[test]
    fn insufficient_answers_with_ipinfo_naming_the_address() {
        let check = check_of(&[("geojs", None), ("myip", None)]);
        let lines = address_status_lines(Some(&full_report("203.0.113.28")), &check, "14:02:11");
        assert_eq!(
            pairs(&lines),
            [
                ("IP", "203.0.113.28 — ipinfo"),
                ("Адрес", "geojs, myip не ответили"),
                ("ipinfo", "KZ"),
                ("freeipapi", "KZ"),
                ("Проверено", "14:02:11"),
            ]
        );
    }

    #[test]
    fn without_a_probe_the_address_is_unknown_not_blank() {
        let lines = status_lines_without_report();
        assert_eq!(lines[0].value, "неизвестен");
        assert_eq!(lines[1].value, "—");
    }

    /// Тексты описания цели — дословно `GuardVM.resolvedDescription` с macOS.
    /// Не нашлась цель по пути и по имени — разные беды и разные выходы:
    /// путь можно поправить, а имя ищется по списку каталогов, и подсказка
    /// про полный путь — единственный выход, который у пользователя есть.
    #[test]
    fn target_description_names_what_runs_and_why_it_was_not_found() {
        assert_eq!(
            target_description("nano", TargetKind::Binary, Some("/usr/bin/pico")),
            "бинарник: /usr/bin/pico"
        );
        assert_eq!(
            target_description("qwen", TargetKind::Script, Some("/opt/qwen/cli.js")),
            "скрипт: /opt/qwen/cli.js"
        );
        assert_eq!(
            target_description("/opt/нет/такого", TargetKind::Binary, None),
            "не найдено: по этому пути нет исполняемого файла"
        );
        // На Windows голое имя — имя программы (тест рядом).
        #[cfg(not(windows))]
        assert_eq!(
            target_description("never-installed", TargetKind::Binary, None),
            "не найдено по имени — укажите полный путь к файлу"
        );
    }

    /// Имя цели без ярлыка берётся из того, что ввёл пользователь, а не из
    /// развёрнутого пути: у инструментов из версионного каталога последний
    /// сегмент — номер версии, и цель «claude» подписывалась «2.1.241».
    /// Порт `TargetResolver.rule(forEntry:at:)`.
    #[test]
    fn a_target_without_a_shortcut_is_named_by_what_was_typed() {
        assert_eq!(target_fallback_name("claude"), "claude");
        assert_eq!(target_fallback_name("/usr/local/bin/qwen"), "qwen");
    }
}

#[cfg(test)]
mod token_field_tests {
    use super::{token_field_text, token_to_save};

    /// В фокусе поле показывает сам токен — его правят, — а вне фокуса маску:
    /// подтвердить «тот ли ключ» по хвосту можно, подсмотреть через плечо — нет.
    /// Как `onChange(of: isTokenFocused)` в `NetworkSettingsCard` на macOS.
    #[test]
    fn the_field_shows_the_token_only_while_focused() {
        assert_eq!(token_field_text("abcd1234efgh", true), "abcd1234efgh");
        assert_eq!(token_field_text("abcd1234efgh", false), "••••••••efgh");
        assert_eq!(token_field_text("abc", false), "•••");
        assert_eq!(token_field_text("", false), "");
        assert_eq!(token_field_text("", true), "");
    }

    /// Маска — не ввод: ни она сама, ни правленая маска не сохраняются. Раньше
    /// маска стояла в поле и в фокусе, и дописанный к ней символ уходил в файл
    /// токеном из точек — ipinfo отвечал отказом, а цели вставали на паузу.
    #[test]
    fn the_mask_is_never_saved() {
        let stored = "abcd1234efgh";
        assert_eq!(token_to_save("••••••••efgh", stored), None);
        assert_eq!(token_to_save("••••••••efghX", stored), None);
        assert_eq!(token_to_save("••••••••efg", stored), None);
    }

    /// Сохраняется только настоящая правка: показ токена при входе в поле
    /// записью не является, а пробелы по краям — частая добыча копирования.
    #[test]
    fn only_a_real_edit_is_saved() {
        let stored = "abcd1234efgh";
        assert_eq!(token_to_save(stored, stored), None);
        assert_eq!(
            token_to_save(" newtoken42 ", stored),
            Some("newtoken42".to_string())
        );
        // Стёртое поле — тоже правка: пользователь убирает ключ.
        assert_eq!(token_to_save("", stored), Some(String::new()));
        // Пустое поле при пустом токене — нечего сохранять.
        assert_eq!(token_to_save("", ""), None);
    }
}

#[cfg(test)]
mod shortcut_tests {
    use super::is_command_line_target;

    /// Ярлык — приложение, как `.desktop` на Linux; команда и путь — терминал.
    #[test]
    fn a_shortcut_is_an_app_and_a_path_is_a_command() {
        assert!(!is_command_line_target(
            r"C:\Users\u\Start Menu\Programs\Happ.lnk"
        ));
        assert!(!is_command_line_target(r"C:\Users\u\Desktop\Happ.LNK"));
        assert!(!is_command_line_target(
            "/usr/share/applications/firefox.desktop"
        ));
        assert!(is_command_line_target(r"C:\tools\claude.exe"));
        assert!(is_command_line_target("claude"));
    }
}

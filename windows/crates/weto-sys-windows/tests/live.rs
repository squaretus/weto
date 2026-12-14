//! Адаптеры на настоящей Windows: процессы, сигналы, сеть, учётные данные,
//! реестр. Подделать здесь нечего — именно эти вызовы решают судьбу целей,
//! поэтому тесты идут к живому ядру и порождают настоящие процессы.
//!
//! Идут на раннерах Windows в CI; на других системах файла нет.
#![cfg(windows)]

use std::collections::BTreeMap;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use weto_core::path_text::same_path;
use weto_core::process::{ProcessSnapshot, TargetKind};
use weto_sys::header_secrets::HeaderSecretStore;
use weto_sys::network_snapshot::{InterfaceListing, KernelRouteProbe};
use weto_sys::process_registry::ProcessRegistryReading;
use weto_sys::process_signaler::{ProcessSignal, ProcessSignaling, PROCESS_GONE};
use weto_sys::secret_store::SecretStoring;
use weto_sys::target_resolver::TargetResolving;
use weto_sys_windows::autostart::RunKeyAutostart;
use weto_sys_windows::interfaces::AdapterInterfaces;
use weto_sys_windows::process_registry::{query_processes, NtProcessRegistry};
use weto_sys_windows::process_signaler::WindowsProcessSignaler;
use weto_sys_windows::process_table::{
    RawThread, THREAD_STATE_WAITING, WAIT_REASON_SUSPENDED, WAIT_REASON_WR_SUSPENDED,
};
use weto_sys_windows::secret_store::{CredentialStore, IPINFO_TARGET, IP_SERVICE_SECRETS_TARGET};
use weto_sys_windows::target_resolver::{without_verbatim_prefix, WindowsTargetResolver};

/// Долгий консольный процесс: `ping` на петлю — есть на любой Windows.
fn pinging(seconds: u32) -> Child {
    Command::new("ping")
        .args(["-n", &seconds.to_string(), "127.0.0.1"])
        .stdout(Stdio::null())
        .spawn()
        .expect("ping не запустился")
}

fn find(registry: &NtProcessRegistry, pid: u32) -> Option<ProcessSnapshot> {
    registry
        .snapshot()
        .into_iter()
        .find(|process| process.pid == pid as i32)
}

/// Ждать, пока состояние процесса станет нужным: приостановка доходит до потоков
/// не мгновенно.
fn eventually_stopped(registry: &NtProcessRegistry, pid: u32, stopped: bool) -> bool {
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        if find(registry, pid).is_some_and(|process| process.is_stopped == stopped) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

/// Стоп так, как его шлёт охрана: повтор раз в 250 мс, пока ядро не покажет
/// процесс стоящим. Одного стопа мало не по вине сигналера: Windows сама рождает
/// потоки в приостановленном процессе — фабрика пула потоков в ядре поднимает
/// исполнителя под завершение I/O, — и приостановку они не наследуют. Охрана
/// дозамораживает их следующим проходом (повторный стоп своему процессу —
/// `suspend_running_threads`), тест обязан делать то же: прежде один стоп
/// и три секунды ожидания падали на раннерах то на x86_64, то на aarch64.
///
/// Не встал — сообщение называет потоки, которые не стоят, и сколько потоков
/// было до первого стопа: родившийся поток и отказ приостановки различимы.
fn stop_as_the_guard_does(
    registry: &NtProcessRegistry,
    signaler: &WindowsProcessSignaler,
    pid: u32,
) -> Result<(), String> {
    let threads_before = threads_of(pid).len();
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        let sent = signaler.send(ProcessSignal::Stop, &[pid as i32]);
        if let Some(code) = sent[0].error_code {
            return Err(format!("стоп отказан: код {code}"));
        }
        let observed = Instant::now() + Duration::from_millis(250);
        while Instant::now() < observed {
            if find(registry, pid).is_some_and(|process| process.is_stopped) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    let threads = threads_of(pid);
    let running: Vec<_> = threads
        .iter()
        .filter(|thread| {
            !(thread.state == THREAD_STATE_WAITING
                && (thread.wait_reason == WAIT_REASON_SUSPENDED
                    || thread.wait_reason == WAIT_REASON_WR_SUSPENDED))
        })
        .collect();
    Err(format!(
        "потоков до стопа {threads_before}, сейчас {}; не стоят (state, wait_reason): {:?}",
        threads.len(),
        running
            .iter()
            .map(|thread| (thread.state, thread.wait_reason))
            .collect::<Vec<_>>()
    ))
}

fn threads_of(pid: u32) -> Vec<RawThread> {
    query_processes()
        .into_iter()
        .find(|process| process.pid == pid as i32)
        .map(|process| process.threads)
        .unwrap_or_default()
}

/// Урок macOS: обход отдавал четверть списка — свежую, и все тесты, порождавшие
/// процесс за миг до обхода, проходили. Здесь проверяется процесс, живущий
/// дольше теста, — сам раннер тестов и его родитель. Заодно сверяется раскладка
/// структур: pid, родитель и путь своего процесса обязаны прочитаться верно.
#[test]
fn the_snapshot_holds_processes_older_than_the_test() {
    let registry = NtProcessRegistry::new();
    let processes = registry.snapshot();
    let me = processes
        .iter()
        .find(|process| process.pid == std::process::id() as i32)
        .expect("своего процесса в снимке нет");

    let exe = std::env::current_exe().unwrap();
    let exe = without_verbatim_prefix(&std::fs::canonicalize(exe).unwrap().to_string_lossy());
    assert!(
        same_path(&me.executable_path, &exe),
        "{} != {exe}",
        me.executable_path
    );
    assert!(me.parent_pid > 0, "родитель раннера тестов обязан найтись");
    assert!(
        processes.iter().any(|process| process.pid == me.parent_pid),
        "родитель старше теста, и его нет в снимке"
    );
    assert!(
        processes.len() > 20,
        "подозрительно мало процессов: {}",
        processes.len()
    );
    assert!(processes.iter().all(|p| p.terminal_foreground_group == 0));
}

#[test]
fn the_command_line_and_the_parent_are_read() {
    let registry = NtProcessRegistry::new();
    let mut child = pinging(30);

    let process = find(&registry, child.id()).expect("ping не найден");
    child.kill().ok();
    child.wait().ok();

    assert!(process
        .executable_path
        .to_ascii_lowercase()
        .ends_with(r"\ping.exe"));
    assert_eq!(process.parent_pid, std::process::id() as i32);
    let arguments = process.arguments.expect("командная строка не прочиталась");
    assert_eq!(&arguments[1..], ["-n", "30", "127.0.0.1"]);
    assert!(!process.is_stopped);
}

/// Пауза, продолжение и завершение — с наблюдением за ядром, а не по коду
/// возврата: `NtSuspendProcess` вернул бы успех и тогда, когда стоять процесс
/// не стал.
#[test]
fn a_process_is_paused_resumed_and_terminated() {
    let registry = NtProcessRegistry::new();
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(60);
    let pid = child.id() as i32;

    if let Err(why) = stop_as_the_guard_does(&registry, &signaler, child.id()) {
        panic!("не встал: {why}");
    }

    let resume = signaler.send(ProcessSignal::Resume, &[pid]);
    assert_eq!(resume[0].error_code, None);
    assert!(eventually_stopped(&registry, child.id(), false), "не пошёл");

    // Стоящий процесс завершается так же, как идущий: обработчика у него нет.
    signaler.send(ProcessSignal::Stop, &[pid]);
    let kill = signaler.send(ProcessSignal::Kill, &[pid]);
    assert_eq!(kill[0].error_code, None);
    let status = child.wait().unwrap();
    assert!(!status.success());
}

/// Консольная программа после паузы доделывает своё и выходит с успехом:
/// консоль её не теряет (на Linux тут ловушки tmux и SIGTTIN, здесь их нет).
#[test]
fn a_console_program_finishes_normally_after_a_pause() {
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(3);
    let pid = child.id() as i32;

    signaler.send(ProcessSignal::Stop, &[pid]);
    std::thread::sleep(Duration::from_secs(2));
    signaler.send(ProcessSignal::Resume, &[pid]);

    assert!(child.wait().unwrap().success());
}

/// Процесс доработал и вышел с успехом за отведённое время. Замороженный
/// навсегда не выйдет никогда, и `wait()` повесил бы тест вместо отказа.
fn finishes_within(child: &mut Child, seconds: u64) -> bool {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < deadline {
        if let Some(status) = child.try_wait().unwrap() {
            return status.success();
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    child.kill().ok();
    child.wait().ok();
    false
}

/// Поток, родившийся в стоящем процессе, — то, что делает сама Windows, когда VPN
/// выключается и рвёт соединения цели: пул поднимает исполнителя под завершения
/// I/O, и приостановку процесса тот не наследует. Здесь поток ждёт в `Sleep`
/// бесконечно, этого довольно: процесс перестаёт выглядеть стоящим.
fn start_thread_in(pid: u32) {
    use std::ffi::c_void;
    use windows_sys::Win32::Foundation::{CloseHandle, GetLastError};
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleA, GetProcAddress};
    use windows_sys::Win32::System::Threading::{
        CreateRemoteThread, OpenProcess, INFINITE, PROCESS_ALL_ACCESS,
    };

    // SAFETY: имена — C-строки; kernel32 загружен по одному адресу
    // во всех процессах сеанса, поэтому адрес `Sleep` годится и в чужом —
    // пока тест и `ping` одной архитектуры (тесты собираются нативно; x64-тест
    // под эмуляцией на ARM64 взял бы адрес не того kernel32).
    unsafe {
        let kernel32 = GetModuleHandleA(c"kernel32.dll".as_ptr().cast());
        let sleep = GetProcAddress(kernel32, c"Sleep".as_ptr().cast()).expect("нет Sleep");
        let start: unsafe extern "system" fn(*mut c_void) -> u32 = std::mem::transmute(sleep);
        let process = OpenProcess(PROCESS_ALL_ACCESS, 0, pid);
        assert!(
            !process.is_null(),
            "процесс не открылся: {}",
            GetLastError()
        );
        let thread = CreateRemoteThread(
            process,
            std::ptr::null(),
            0,
            Some(start),
            INFINITE as usize as *const c_void,
            0,
            std::ptr::null_mut(),
        );
        assert!(!thread.is_null(), "поток не создан: {}", GetLastError());
        CloseHandle(thread);
        CloseHandle(process);
    }
}

/// Повторный стоп уже стоящему — не вторая заморозка: одно продолжение
/// поднимает процесс, и он доделывает своё.
#[test]
fn a_repeated_stop_is_undone_by_one_resume() {
    let registry = NtProcessRegistry::new();
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(3);
    let pid = child.id() as i32;

    for _ in 0..3 {
        assert_eq!(
            signaler.send(ProcessSignal::Stop, &[pid])[0].error_code,
            None
        );
    }
    if let Err(why) = stop_as_the_guard_does(&registry, &signaler, child.id()) {
        panic!("не встал: {why}");
    }
    assert_eq!(
        signaler.send(ProcessSignal::Resume, &[pid])[0].error_code,
        None
    );

    assert!(
        finishes_within(&mut child, 15),
        "после одного продолжения процесс стоит: стопы накопились"
    );
}

/// Зависание цели после выключения VPN. Посреди паузы в процессе рождается
/// идущий поток, охрана видит цель идущей и шлёт стоп снова. Прежде это был
/// второй `NtSuspendProcess`: старые потоки получали второй слой, одно продолжение
/// снимало один, а живой новый поток убеждал учёт, что цель пошла, — запись
/// уходила, цель стояла навсегда. Теперь повторный стоп дозамораживает только
/// новый поток, и одного продолжения хватает всем.
#[test]
fn a_thread_born_during_the_pause_does_not_freeze_the_target_forever() {
    let registry = NtProcessRegistry::new();
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(4);
    let pid = child.id() as i32;

    if let Err(why) = stop_as_the_guard_does(&registry, &signaler, child.id()) {
        panic!("не встал: {why}");
    }

    start_thread_in(child.id());
    assert!(
        eventually_stopped(&registry, child.id(), false),
        "новый поток не виден: процесс всё ещё выглядит стоящим"
    );

    if let Err(why) = stop_as_the_guard_does(&registry, &signaler, child.id()) {
        panic!("повторный стоп не остановил новый поток: {why}");
    }

    assert_eq!(
        signaler.send(ProcessSignal::Resume, &[pid])[0].error_code,
        None
    );
    assert!(
        finishes_within(&mut child, 15),
        "после продолжения цель заморожена: слои приостановки накопились"
    );
}

/// Продолжение снимает нашу приостановку целиком: следующая пауза того же
/// процесса — снова настоящая, а не «уже стоит».
#[test]
fn a_resumed_process_is_paused_again() {
    let registry = NtProcessRegistry::new();
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(60);
    let pid = child.id() as i32;

    for round in 0..2 {
        if let Err(why) = stop_as_the_guard_does(&registry, &signaler, child.id()) {
            panic!("круг {round}: не встал: {why}");
        }
        signaler.send(ProcessSignal::Resume, &[pid]);
        assert!(
            eventually_stopped(&registry, child.id(), false),
            "круг {round}: не пошёл"
        );
    }
    child.kill().ok();
    child.wait().ok();
}

/// Процесса нет — сигнал считается доставленным: цель достигнута. Отказ вызова
/// (pid 0) — не доставка.
#[test]
fn a_vanished_process_counts_as_delivered_and_pid_zero_is_refused() {
    let signaler = WindowsProcessSignaler::default();
    let mut child = pinging(1);
    let pid = child.id() as i32;
    child.wait().unwrap();
    drop(child);

    let gone = signaler.send(ProcessSignal::Stop, &[pid]);
    assert!(
        gone[0].is_delivered(),
        "ожидался код {PROCESS_GONE}, пришёл {:?}",
        gone[0].error_code
    );
    assert!(!signaler.send(ProcessSignal::Kill, &[0])[0].is_delivered());
}

/// Проба маршрута называет тот же интерфейс, что сама Windows, а список поднятых
/// интерфейсов называет его тем же именем.
#[test]
fn the_route_probe_agrees_with_windows() {
    let Some(probed) = KernelRouteProbe::default().route_to("1.1.1.1") else {
        return;
    };
    let output = Command::new("powershell")
        .args([
            "-NoProfile",
            "-Command",
            "(Find-NetRoute -RemoteIPAddress 1.1.1.1 | Select-Object -First 1).InterfaceAlias",
        ])
        .output()
        .unwrap();
    let expected = String::from_utf8_lossy(&output.stdout).trim().to_string();

    assert_eq!(probed.interface, expected);
    assert!(
        AdapterInterfaces
            .up_interfaces()
            .contains(&probed.interface),
        "{} нет среди поднятых: {:?}",
        probed.interface,
        AdapterInterfaces.up_interfaces()
    );
}

#[test]
fn a_token_round_trips_through_the_credential_manager() {
    let store = CredentialStore::new(&format!("com.weto.test.{}", std::process::id()));

    store.save("секрет-123").unwrap();
    assert_eq!(store.load().unwrap().as_deref(), Some("секрет-123"));
    store.delete().unwrap();
    assert_eq!(store.load().unwrap(), None);
    store.delete().expect("удалить отсутствующее — не ошибка");
}

/// Секретные заголовки сервисов адреса — одна запись Credential Manager со своим
/// именем: токен ipinfo лежит рядом и затронут быть не должен.
#[test]
fn header_secrets_live_in_their_own_credential_next_to_the_token() {
    let pid = std::process::id();
    let token = CredentialStore::new(&format!("com.weto.test.token.{pid}"));
    let headers = HeaderSecretStore::new(Box::new(CredentialStore::new(&format!(
        "com.weto.test.headers.{pid}"
    ))));
    assert_ne!(IP_SERVICE_SECRETS_TARGET, IPINFO_TARGET);
    token.save("токен").unwrap();

    headers
        .put(
            "abc",
            BTreeMap::from([("X-Api-Key".to_string(), "секрет-123".to_string())]),
        )
        .unwrap();
    assert_eq!(
        headers
            .values_of("abc")
            .get("X-Api-Key")
            .map(String::as_str),
        Some("секрет-123")
    );
    headers.forget("abc").unwrap();
    assert!(headers.values_of("abc").is_empty());
    headers.delete_all().expect("стереть пустое — не ошибка");

    assert_eq!(token.load().unwrap().as_deref(), Some("токен"));
    token.delete().unwrap();
}

#[test]
fn autostart_is_one_value_in_the_run_key() {
    let autostart = RunKeyAutostart::new(&format!("WetoTest{}", std::process::id()));
    let launcher =
        std::path::Path::new(r"C:\Users\Тест Пользователь\AppData\Local\Programs\weto\Weto.exe");

    autostart.enable(launcher).unwrap();
    assert_eq!(
        autostart.command().as_deref(),
        Some(r#""C:\Users\Тест Пользователь\AppData\Local\Programs\weto\Weto.exe""#)
    );
    autostart.disable().unwrap();
    assert_eq!(autostart.command(), None);
    autostart
        .disable()
        .expect("выключить выключенное — не ошибка");
}

#[test]
fn the_process_opts_out_of_power_throttling() {
    weto_sys_windows::power::keep_full_speed().unwrap();
}

#[test]
fn a_bare_system_command_is_found_by_path_and_pathext() {
    let located = WindowsTargetResolver.locate("cmd").expect("cmd не найден");

    assert_eq!(located.kind, TargetKind::Binary);
    assert!(located
        .path
        .to_ascii_lowercase()
        .ends_with(r"\system32\cmd.exe"));
    assert_eq!(
        WindowsTargetResolver.kind_of(&located.path),
        Some(TargetKind::Binary)
    );
}

/// Ярлык, созданный самой оболочкой (`WScript.Shell`), разрешается в свою
/// программу, а имя цели по умолчанию — имя ярлыка, как `Name=` у `.desktop`.
#[test]
fn a_start_menu_shortcut_resolves_to_its_program() {
    let dir = std::env::temp_dir().join(format!("weto-shortcut-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    // Имя латиницей: WScript.Shell передаёт путь через кодовую страницу ANSI,
    // и кириллица становится «???». Unicode-путь проверяет юнит-тест разбора.
    let link = dir.join("My ping.lnk");
    let target = r"C:\Windows\System32\PING.EXE";
    let script = format!(
        "$s = (New-Object -ComObject WScript.Shell).CreateShortcut('{}'); $s.TargetPath = '{}'; $s.Save()",
        link.display(),
        target
    );
    let status = Command::new("powershell")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .status()
        .unwrap();
    assert!(status.success(), "ярлык не создан");

    let entry = link.to_string_lossy().into_owned();
    let located = WindowsTargetResolver
        .locate(&entry)
        .expect("ярлык не разрешился");
    assert!(
        same_path(&located.path, target),
        "ярлык привёл к {}",
        located.path
    );
    assert_eq!(located.kind, TargetKind::Binary);

    let setting = weto_sys_windows::target_resolver::settings_target_now(&entry, None);
    assert_eq!(setting.display_name, "My ping");
    assert_eq!(setting.entry, entry);
}

/// npm-цель целиком: настоящий шим `cmd-shim`, настоящий node, разрешение
/// записи в правило и совпадение с живым процессом. Шим передаёт node путь
/// `"%dp0%\node_modules\…"`, а `%~dp0` уже кончается разделителем — в командной
/// строке node оказывается `npm\\node_modules\…`, и правило с обычной записью
/// пути не совпадало: цель `claude` из npm не охранялась, а юнит-тесты разбора
/// шима этого не видели.
#[test]
fn an_npm_shim_target_matches_its_running_node_script() {
    let base = std::env::temp_dir().join(format!("weto-npm-{}", std::process::id()));
    std::fs::create_dir_all(&base).unwrap();
    // Длинное имя каталога: у раннера TEMP — короткое (`RUNNER~1`), а npm
    // ставит шимы по длинному пути, и правило хранит длинный.
    let npm = std::fs::canonicalize(&base).unwrap();
    let npm = std::path::PathBuf::from(without_verbatim_prefix(&npm.to_string_lossy())).join("npm");
    let script = npm.join(r"node_modules\@weto\tool\cli.js");
    std::fs::create_dir_all(script.parent().unwrap()).unwrap();
    std::fs::write(&script, "setInterval(() => {}, 1000);\n").unwrap();
    let shim = npm.join("tool.cmd");
    std::fs::write(
        &shim,
        "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\n\r\n\
         IF EXIST \"%dp0%\\node.exe\" (\r\n  SET \"_prog=%dp0%\\node.exe\"\r\n) ELSE (\r\n  SET \"_prog=node\"\r\n  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n)\r\n\r\n\
         endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\@weto\\tool\\cli.js\" %*\r\n",
    )
    .unwrap();

    let entry = shim.to_string_lossy().into_owned();
    let located = WindowsTargetResolver
        .locate(&entry)
        .expect("шим не разрешился");
    assert_eq!(located.kind, TargetKind::Script);
    assert!(
        same_path(&located.path, &script.to_string_lossy()),
        "шим привёл к {}",
        located.path
    );

    let mut shell = Command::new("cmd")
        .args(["/c", &entry])
        .stdout(Stdio::null())
        .spawn()
        .expect("cmd не запустился");
    let registry = NtProcessRegistry::default();
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut matched = Vec::new();
    let mut seen = String::new();
    while Instant::now() < deadline && matched.is_empty() {
        let snapshot = registry.snapshot();
        let rule =
            weto_core::process::TargetRule::new(&entry, "tool", located.kind, &located.path, &[]);
        matched = weto_core::process::matches(&snapshot, &[rule])
            .into_iter()
            .filter(|process| {
                snapshot.iter().any(|p| {
                    p.pid == process.pid
                        && weto_core::path_text::program_stem(&p.executable_path)
                            .eq_ignore_ascii_case("node")
                })
            })
            .collect();
        seen = snapshot
            .iter()
            .filter(|p| {
                weto_core::path_text::program_stem(&p.executable_path).eq_ignore_ascii_case("node")
            })
            .map(|p| format!("{:?}", p.arguments))
            .collect::<Vec<_>>()
            .join("; ");
        std::thread::sleep(Duration::from_millis(200));
    }
    let _ = Command::new("taskkill")
        .args(["/T", "/F", "/PID", &shell.id().to_string()])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = shell.wait();

    assert!(
        !matched.is_empty(),
        "node под шимом не совпал с правилом {}; процессы node: {seen}",
        located.path
    );
}

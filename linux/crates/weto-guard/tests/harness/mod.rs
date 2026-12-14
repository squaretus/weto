//! Сборка охраны на подменённых границах.
//!
//! Подменяются ровно границы: снимок сети, гео-проба, реестр процессов, сигналы,
//! хранилище секрета. Внутренние типы — никогда: и политика, и редьюсер, и план
//! паузы, и учёт остановленных работают настоящие.
//!
//! Мир процессов один на реестр и на сигналы: иначе «остановлено» и «наблюдено
//! стоящим» были бы двумя независимыми выдумками теста, а весь смысл паузы —
//! в том, что обязательство снимает наблюдение, а не отправка сигнала.

#![allow(dead_code)]

use std::collections::HashSet;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::SystemTime;

use weto_config::settings::{Settings, Target};
use weto_core::check::CheckEvent;
use weto_core::diagnostics::KillContext;
use weto_core::geo::{ConfirmSource, GeoFailure, GeoProbeReport, SourceOutcome};
use weto_core::guard_machine::GuardPhase;
use weto_core::network::{NetworkSnapshot, OutgoingRoute};
use weto_core::pause_plan::RecoveredProcess;
use weto_core::process::{MatchedProcess, ProcessSnapshot, TargetKind};
use weto_guard::controller::{
    CheckReporting, GuardController, KillReporting, OutcomeException, SettingsProviding,
};
use weto_guard::enforcer::ProcessEnforcer;
use weto_sys::background::BackgroundDispatching;
use weto_sys::geo_probe::GeoProbing;
use weto_sys::network_snapshot::NetworkSnapshotReading;
use weto_sys::process_registry::ProcessRegistryReading;
use weto_sys::process_signaler::{ProcessSignal, ProcessSignaling, SignalResult};
use weto_sys::secret_store::{SecretError, SecretStoring};
use weto_sys::target_resolver::{LocatedTarget, TargetResolving};
use weto_sys::terminal_mode::{TerminalMode, TerminalModeError, TerminalModeKeeping};
use weto_sys::terminal_return::{TerminalForegroundReturning, TerminalReturnError};

// --- сеть -------------------------------------------------------------------

#[derive(Clone)]
pub struct FakeNetwork(Arc<Mutex<NetworkSnapshot>>);

impl FakeNetwork {
    pub fn healthy_tunnel() -> FakeNetwork {
        FakeNetwork(Arc::new(Mutex::new(NetworkSnapshot {
            outgoing: Some(OutgoingRoute {
                interface: "wg0".to_string(),
                address: "10.7.0.2".to_string(),
            }),
            up_interfaces: vec!["lo".to_string(), "eth0".to_string(), "wg0".to_string()],
        })))
    }

    /// Интерфейс туннеля пропал из поднятых, а носитель по пробе маршрута тот же:
    /// несущая моргнула раньше, чем ядро пересчитало маршрут.
    pub fn tunnel_interface_flaps(&self) {
        self.0
            .lock()
            .unwrap()
            .up_interfaces
            .retain(|name| name != "wg0");
    }

    /// И вернулся.
    pub fn tunnel_interface_returns(&self) {
        let mut snapshot = self.0.lock().unwrap();
        if !snapshot.up_interfaces.iter().any(|name| name == "wg0") {
            snapshot.up_interfaces.push("wg0".to_string());
        }
    }

    /// `wg-quick down`: интерфейса нет, трафик пошёл напрямую.
    pub fn tunnel_interface_removed(&self) {
        self.tunnel_interface_flaps();
        self.tunnel_goes_down();
    }

    pub fn route_moves_to(&self, name: &str) {
        self.0.lock().unwrap().outgoing = Some(OutgoingRoute {
            interface: name.to_string(),
            address: "10.7.0.2".to_string(),
        });
    }

    /// Туннель упал: трафик пошёл напрямую.
    pub fn tunnel_goes_down(&self) {
        self.0.lock().unwrap().outgoing = Some(OutgoingRoute {
            interface: "eth0".to_string(),
            address: "192.168.1.10".to_string(),
        });
    }
}

impl NetworkSnapshotReading for FakeNetwork {
    fn snapshot(&self) -> NetworkSnapshot {
        self.0.lock().unwrap().clone()
    }
}

// --- гео --------------------------------------------------------------------

/// Выход, каким его видит мир: адрес, страна и жива ли сеть. Один на гео-пробу и на
/// сервисы адреса — оба ходят в один и тот же интернет, и расходиться им нечем.
#[derive(Clone)]
pub struct Exit(Arc<Mutex<ExitState>>);

struct ExitState {
    address: String,
    country: String,
    /// Сети нет вовсе: молчат и ipinfo, и сервисы адреса.
    dead: bool,
}

/// Адрес выхода по умолчанию — и у `FakeGeo` до появления сервисов адреса он был тем же.
pub const DEFAULT_ADDRESS: &str = "203.0.113.7";

impl Exit {
    pub fn new() -> Exit {
        Exit(Arc::new(Mutex::new(ExitState {
            address: DEFAULT_ADDRESS.to_string(),
            country: "NL".to_string(),
            dead: false,
        })))
    }

    fn address(&self) -> String {
        self.0.lock().unwrap().address.clone()
    }

    fn country(&self) -> String {
        self.0.lock().unwrap().country.clone()
    }

    fn is_dead(&self) -> bool {
        self.0.lock().unwrap().dead
    }
}

/// Адрес, под которым выход этой страны виден миру: у каждой страны свой, потому что
/// страна у выхода меняется только вместе с адресом.
fn address_of(country: &str) -> &'static str {
    match country {
        "NL" => DEFAULT_ADDRESS,
        "KZ" => "203.0.113.177",
        "RU" => "198.51.100.77",
        _ => "198.51.100.200",
    }
}

#[derive(Clone)]
pub struct FakeGeo {
    exit: Exit,
    calls: Arc<AtomicUsize>,
    /// Подтверждающие сервисы молчат: чтение выходит неполным.
    silent_confirmation: Arc<Mutex<bool>>,
    /// Адрес, который называет резервный сервис, когда ipinfo молчит.
    silent_ipinfo: Arc<Mutex<Option<String>>>,
    /// Молчат оба: ни адреса, ни страны.
    silent_everything: Arc<Mutex<bool>>,
    /// Запрос, который тест держит: ушёл и не вернулся, пока его не отпустят.
    /// Так выглядит ipinfo на мёртвом канале — пять секунд до таймаута.
    held: Arc<(Mutex<bool>, Condvar)>,
    /// Запрос дошёл до сервисов: тест дожидается этого, а не спит на случай.
    asked: Arc<(Mutex<bool>, Condvar)>,
    /// Отчёт несёт трассу ipinfo: тесты журнала отличают её от трасс сервисов адреса.
    traced: Arc<Mutex<bool>>,
    /// Адрес, который называет сам ipinfo, пока сервисы адреса называют адрес выхода:
    /// провайдер выпустил один из них другим выходом.
    ipinfo_address: Arc<Mutex<Option<String>>>,
}

impl FakeGeo {
    pub fn over(exit: Exit) -> FakeGeo {
        FakeGeo {
            exit,
            traced: Arc::new(Mutex::new(false)),
            ipinfo_address: Arc::new(Mutex::new(None)),
            calls: Arc::new(AtomicUsize::new(0)),
            silent_confirmation: Arc::new(Mutex::new(false)),
            silent_ipinfo: Arc::new(Mutex::new(None)),
            silent_everything: Arc::new(Mutex::new(false)),
            held: Arc::new((Mutex::new(false), Condvar::new())),
            asked: Arc::new((Mutex::new(false), Condvar::new())),
        }
    }

    pub fn safe() -> FakeGeo {
        FakeGeo::over(Exit::new())
    }

    /// Отчёты пробы отныне несут трассу ipinfo.
    pub fn reports_traces(&self) {
        *self.traced.lock().unwrap() = true;
    }

    /// ipinfo называет этот адрес, хотя сервисы адреса называют адрес выхода.
    pub fn ipinfo_names(&self, address: &str) {
        *self.ipinfo_address.lock().unwrap() = Some(address.to_string());
    }

    /// ipinfo снова называет адрес выхода, как и сервисы адреса.
    pub fn ipinfo_agrees(&self) {
        *self.ipinfo_address.lock().unwrap() = None;
    }

    /// Подтверждающие сервисы молчат — ipinfo ответил, а подтверждения нет.
    pub fn confirmation_goes_silent(&self) {
        *self.silent_confirmation.lock().unwrap() = true;
    }

    pub fn confirmation_answers_again(&self) {
        *self.silent_confirmation.lock().unwrap() = false;
    }

    /// Следующий запрос повиснет внутри границы — как ipinfo на мёртвом канале.
    pub fn holds_the_request(&self) {
        *self.held.0.lock().unwrap() = true;
        *self.asked.0.lock().unwrap() = false;
    }

    /// Дождаться, пока запрос дойдёт до сервисов.
    pub fn wait_until_asked(&self) {
        let (lock, cv) = &*self.asked;
        let mut asked = lock.lock().unwrap();
        while !*asked {
            let (guard, timeout) = cv
                .wait_timeout(asked, std::time::Duration::from_secs(10))
                .expect("ожидание запроса");
            assert!(!timeout.timed_out(), "запрос так и не ушёл");
            asked = guard;
        }
    }

    /// Сервисы ответили: висевший запрос возвращается.
    pub fn answers(&self) {
        let (lock, cv) = &*self.held;
        *lock.lock().unwrap() = false;
        cv.notify_all();
    }

    /// Выход теперь в этой стране — и под её адресом: страна меняется только вместе
    /// с адресом, поэтому сервисы адреса это увидят.
    pub fn now_reports(&self, country: &str) {
        let mut exit = self.exit.0.lock().unwrap();
        exit.country = country.to_string();
        exit.address = address_of(country).to_string();
    }

    /// Выход сменил адрес, оставшись в той же стране.
    pub fn moves_to_address(&self, address: &str) {
        self.exit.0.lock().unwrap().address = address.to_string();
    }

    /// ipinfo молчит, а адрес называет резервный сервис — та самая форма отчёта,
    /// которую отдаёт проба при 429 от ipinfo.
    pub fn ipinfo_goes_silent(&self, address_from_reference: &str) {
        *self.silent_ipinfo.lock().unwrap() = Some(address_from_reference.to_string());
    }

    /// Молчат все: ни адреса, ни страны, сети нет — вердикта нет, это `unproven`.
    pub fn everything_goes_silent(&self) {
        *self.silent_everything.lock().unwrap() = true;
        self.exit.0.lock().unwrap().dead = true;
    }

    pub fn everything_answers_again(&self) {
        *self.silent_everything.lock().unwrap() = false;
        *self.silent_ipinfo.lock().unwrap() = None;
        *self.silent_confirmation.lock().unwrap() = false;
        self.exit.0.lock().unwrap().dead = false;
    }

    pub fn call_count(&self) -> usize {
        self.calls.load(Ordering::SeqCst)
    }
}

impl GeoProbing for FakeGeo {
    fn probe(&self, _token: Option<&str>) -> GeoProbeReport {
        let mut report = self.answer();
        if *self.traced.lock().unwrap() {
            report.traces = vec![weto_core::diagnostics::GeoServiceTrace {
                service: "ipinfo".to_string(),
                url: "https://v4.api.ipinfo.io/lite/me".to_string(),
                http_status: Some(200),
                duration_milliseconds: Some(11),
                body: report.ip.clone(),
                failure: None,
                phases: None,
                from_cache: false,
                cache_age_seconds: None,
            }];
        }
        report
    }
}

impl FakeGeo {
    fn answer(&self) -> GeoProbeReport {
        self.calls.fetch_add(1, Ordering::SeqCst);

        // Запрос ушёл и висит: ровно то состояние, в котором проверяется, что
        // проход его не ждёт.
        {
            let (lock, cv) = &*self.asked;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        }
        {
            let (lock, cv) = &*self.held;
            let mut held = lock.lock().unwrap();
            while *held {
                held = cv.wait(held).unwrap();
            }
        }

        let country = self.exit.country();
        let address = self
            .ipinfo_address
            .lock()
            .unwrap()
            .clone()
            .unwrap_or_else(|| self.exit.address());

        if *self.silent_everything.lock().unwrap() {
            return GeoProbeReport {
                ip: None,
                ipinfo: SourceOutcome::Failed(GeoFailure::TimedOut),
                confirmation: SourceOutcome::Failed(GeoFailure::TimedOut),
                confirm_source: None,
                has_network_path: true,
                checked_at: SystemTime::now(),
                traces: Vec::new(),
            };
        }

        if let Some(address) = self.silent_ipinfo.lock().unwrap().clone() {
            return GeoProbeReport {
                ip: Some(address),
                ipinfo: SourceOutcome::Failed(GeoFailure::RateLimited(429)),
                confirmation: SourceOutcome::Answered(country),
                confirm_source: Some(ConfirmSource::Geojs),
                has_network_path: true,
                checked_at: SystemTime::now(),
                traces: Vec::new(),
            };
        }

        if *self.silent_confirmation.lock().unwrap() {
            return GeoProbeReport {
                ip: Some(address),
                ipinfo: SourceOutcome::Answered(country),
                confirmation: SourceOutcome::Failed(GeoFailure::RateLimited(429)),
                confirm_source: None,
                has_network_path: true,
                checked_at: SystemTime::now(),
                traces: Vec::new(),
            };
        }

        GeoProbeReport {
            ip: Some(address),
            ipinfo: SourceOutcome::Answered(country.clone()),
            confirmation: SourceOutcome::Answered(country),
            confirm_source: Some(ConfirmSource::Freeipapi),
            has_network_path: true,
            checked_at: SystemTime::now(),
            traces: Vec::new(),
        }
    }
}

// --- сервисы адреса ----------------------------------------------------------

/// Сервисы адреса: каждый называет адрес выхода, пока тест не скажет иначе.
/// Спрашиваются ровно те сервисы, что передал охрана, — и их имена запоминаются.
#[derive(Clone)]
pub struct FakeIp {
    exit: Exit,
    calls: Arc<AtomicUsize>,
    /// Что у сервиса вместо адреса выхода: `None` в значении — молчит.
    overrides: Arc<Mutex<std::collections::HashMap<String, Option<String>>>>,
    asked: Arc<Mutex<Vec<Vec<String>>>>,
}

impl FakeIp {
    pub fn over(exit: Exit) -> FakeIp {
        FakeIp {
            exit,
            calls: Arc::new(AtomicUsize::new(0)),
            overrides: Arc::default(),
            asked: Arc::default(),
        }
    }

    /// Этот сервис называет другой адрес.
    pub fn service_names(&self, name: &str, address: &str) {
        self.overrides
            .lock()
            .unwrap()
            .insert(name.to_string(), Some(address.to_string()));
    }

    /// Этот сервис молчит.
    pub fn service_is_silent(&self, name: &str) {
        self.overrides
            .lock()
            .unwrap()
            .insert(name.to_string(), None);
    }

    /// Все сервисы адреса отвечают как обычно — про выход.
    pub fn services_answer_again(&self) {
        self.overrides.lock().unwrap().clear();
    }

    /// Сколько проверок адреса было.
    pub fn call_count(&self) -> usize {
        self.calls.load(Ordering::SeqCst)
    }

    /// Кого спрашивали в последней проверке, по порядку списка.
    pub fn last_asked(&self) -> Vec<String> {
        self.asked
            .lock()
            .unwrap()
            .last()
            .cloned()
            .unwrap_or_default()
    }
}

impl weto_sys::ip_check::IpChecking for FakeIp {
    fn check(
        &self,
        services: &[weto_core::ip_service::IpService],
    ) -> weto_core::ip_service::AddressCheck {
        use weto_core::diagnostics::GeoServiceTrace;
        use weto_core::ip_service::{AddressCheck, AddressFailure, ServiceAnswer};

        self.calls.fetch_add(1, Ordering::SeqCst);
        self.asked
            .lock()
            .unwrap()
            .push(services.iter().map(|s| s.name.clone()).collect());

        let dead = self.exit.is_dead();
        let overrides = self.overrides.lock().unwrap().clone();
        let mut answers = Vec::new();
        let mut traces = Vec::new();
        for service in services {
            let said = match overrides.get(&service.name) {
                _ if dead => None,
                Some(over) => over.clone(),
                None => Some(self.exit.address()),
            };
            traces.push(GeoServiceTrace {
                service: service.name.clone(),
                url: service.url.clone(),
                http_status: said.as_ref().map(|_| 200),
                duration_milliseconds: Some(7),
                body: said.clone(),
                failure: said.is_none().then(|| "таймаут запроса".to_string()),
                phases: None,
                from_cache: false,
                cache_age_seconds: None,
            });
            answers.push(ServiceAnswer {
                name: service.name.clone(),
                result: said.ok_or(AddressFailure::Network("таймаут запроса".to_string())),
            });
        }
        AddressCheck {
            answers,
            traces,
            checked_at: SystemTime::now(),
        }
    }

    fn fetch(
        &self,
        _service: &weto_core::ip_service::IpService,
        _secrets: Option<&std::collections::BTreeMap<String, String>>,
    ) -> weto_core::ip_service::ServiceReply {
        unreachable!("охране одиночный запрос не нужен")
    }
}

// --- мир процессов ----------------------------------------------------------

/// Таблица процессов вместе с тем, что с ней делают сигналы.
///
/// Один объект на реестр и на сигналы намеренно: SIGSTOP обязан быть виден
/// следующему обходу, SIGCONT — снимать стояние, SIGKILL — убирать процесс.
/// Иначе проверять «обязательство снимает наблюдение» было бы нечем.
#[derive(Clone, Default)]
pub struct World(Arc<Mutex<WorldInner>>);

#[derive(Default)]
struct WorldInner {
    processes: Vec<ProcessSnapshot>,
    /// Сколько раз у мира спросили список процессов. Обход `/proc` — самое
    /// дорогое, что делает такт, и канон обещает его один на применение:
    /// считать это можно только на границе реестра.
    walks: usize,
    /// Порядок фактических вызовов `kill(2)`.
    signals: Vec<(ProcessSignal, i32)>,
    /// Кому ядро отказывает (EPERM).
    refused: HashSet<i32>,
    /// Фоновые задания: SIGCONT их будит, но tty тут же возвращает их в стоп
    /// по SIGTTIN — ровно то, ради чего обязательство держится до наблюдения.
    background: HashSet<i32>,
}

impl World {
    pub fn of(processes: Vec<ProcessSnapshot>) -> World {
        World(Arc::new(Mutex::new(WorldInner {
            processes,
            ..WorldInner::default()
        })))
    }

    pub fn add(&self, process: ProcessSnapshot) {
        self.0.lock().unwrap().processes.push(process);
    }

    pub fn remove(&self, pid: i32) {
        self.0.lock().unwrap().processes.retain(|p| p.pid != pid);
    }

    /// Пользователь закрыл VPN-клиент.
    pub fn vpn_app_closes(&self) {
        self.remove(77);
    }

    /// И открыл его снова: вердикт при этом никуда не делся, и охрана обязана
    /// переоценить его без пробы.
    pub fn vpn_app_returns(&self) {
        self.add(ProcessSnapshot {
            pid: 77,
            parent_pid: 1,
            executable_path: "/usr/bin/happ".to_string(),
            arguments: Some(vec!["happ".to_string()]),
            ..ProcessSnapshot::default()
        });
    }

    pub fn refuses(&self, pid: i32) {
        self.0.lock().unwrap().refused.insert(pid);
    }

    /// Задание фоновое: на каждый SIGCONT оно отвечает новым стопом.
    pub fn is_background_job(&self, pid: i32) {
        self.0.lock().unwrap().background.insert(pid);
    }

    /// Пользователь ввёл `fg`: шелл вернул заданию терминал и снял его со стопа.
    /// Сигнала от weto тут нет вовсе — и именно поэтому обязательство обязано
    /// сниматься наблюдением.
    pub fn brought_to_foreground(&self, pid: i32) {
        let mut world = self.0.lock().unwrap();
        world.background.remove(&pid);
        if let Some(process) = world.processes.iter_mut().find(|p| p.pid == pid) {
            process.is_stopped = false;
        }
    }

    /// Процесс продолжил кто-то кроме weto: сервер tmux — свой шелл панели,
    /// остановленный ради терминала цели.
    pub fn continues(&self, pid: i32) {
        if let Some(process) = self
            .0
            .lock()
            .unwrap()
            .processes
            .iter_mut()
            .find(|p| p.pid == pid)
        {
            process.is_stopped = false;
        }
    }

    /// Передний план терминала перешёл к группе `group`: шелл забрал его себе
    /// или пользователь вернул заданию (`fg`). У всех, кто на терминале.
    pub fn terminal_goes_to(&self, group: i32) {
        for process in self.0.lock().unwrap().processes.iter_mut() {
            if process.terminal_foreground_group != 0 {
                process.terminal_foreground_group = group;
            }
        }
    }

    pub fn is_stopped(&self, pid: i32) -> bool {
        self.0
            .lock()
            .unwrap()
            .processes
            .iter()
            .any(|p| p.pid == pid && p.is_stopped)
    }

    pub fn is_alive(&self, pid: i32) -> bool {
        self.0
            .lock()
            .unwrap()
            .processes
            .iter()
            .any(|p| p.pid == pid)
    }

    /// Все вызовы ядра в порядке отправки.
    pub fn signals(&self) -> Vec<(ProcessSignal, i32)> {
        self.0.lock().unwrap().signals.clone()
    }

    /// pid, получившие этот сигнал, в порядке отправки.
    pub fn signalled(&self, signal: ProcessSignal) -> Vec<i32> {
        self.0
            .lock()
            .unwrap()
            .signals
            .iter()
            .filter(|(kind, _)| *kind == signal)
            .map(|(_, pid)| *pid)
            .collect()
    }

    pub fn forget_signals(&self) {
        self.0.lock().unwrap().signals.clear();
    }

    /// Сколько обходов процессов случилось с начала жизни мира.
    pub fn walks(&self) -> usize {
        self.0.lock().unwrap().walks
    }
}

impl ProcessRegistryReading for World {
    fn snapshot(&self) -> Vec<ProcessSnapshot> {
        let mut world = self.0.lock().unwrap();
        world.walks += 1;
        world.processes.clone()
    }
}

impl ProcessSignaling for World {
    fn send(&self, signal: ProcessSignal, pids: &[i32]) -> Vec<SignalResult> {
        let mut world = self.0.lock().unwrap();
        let mut results = Vec::new();
        for pid in pids {
            world.signals.push((signal, *pid));
            if world.refused.contains(pid) {
                results.push(SignalResult {
                    pid: *pid,
                    error_code: Some(libc::EPERM),
                });
                continue;
            }
            let background = world.background.contains(pid);
            match signal {
                ProcessSignal::Stop => {
                    if let Some(process) = world.processes.iter_mut().find(|p| p.pid == *pid) {
                        process.is_stopped = true;
                    }
                }
                ProcessSignal::Resume => {
                    if let Some(process) = world.processes.iter_mut().find(|p| p.pid == *pid) {
                        // Фоновое задание просыпается, читает tty, получает
                        // SIGTTIN и встаёт обратно — к следующему обходу оно
                        // снова стоит.
                        process.is_stopped = background;
                    }
                }
                ProcessSignal::Kill => {
                    world.processes.retain(|p| p.pid != *pid);
                }
            }
            results.push(SignalResult {
                pid: *pid,
                error_code: None,
            });
        }
        results
    }
}

// --- дорожка пробы ----------------------------------------------------------

/// Фоновая дорожка, которой управляет тест.
///
/// Проба уходит с прохода и возвращается своим — но «возвращается» обязано быть
/// местом в тексте теста, а не гонкой с планировщиком потоков. Работа копится
/// здесь, пока тест не скажет `settle`.
/// Работа, ждущая ответа.
type Pending = Box<dyn FnOnce() + Send + 'static>;

#[derive(Clone, Default)]
pub struct QueuedProbes(Arc<Mutex<Vec<Pending>>>);

impl QueuedProbes {
    /// Ответить всем пробам, ожидающим ответа, в порядке их отправки.
    pub fn settle(&self) {
        loop {
            let next = {
                let mut queue = self.0.lock().unwrap();
                if queue.is_empty() {
                    return;
                }
                queue.remove(0)
            };
            // Работа выполняется без захваченной очереди: проход ответа ходит
            // и в охрану, и в мир процессов.
            next();
        }
    }

    /// Сколько проб дожидаются ответа.
    pub fn pending(&self) -> usize {
        self.0.lock().unwrap().len()
    }
}

impl BackgroundDispatching for QueuedProbes {
    fn dispatch(&self, job: Pending) {
        self.0.lock().unwrap().push(job);
    }
}

// --- секрет и настройки -----------------------------------------------------

pub struct NoSecret;

impl SecretStoring for NoSecret {
    fn load(&self) -> Result<Option<String>, SecretError> {
        Ok(Some("token".to_string()))
    }
    fn save(&self, _token: &str) -> Result<(), SecretError> {
        Ok(())
    }
    fn delete(&self) -> Result<(), SecretError> {
        Ok(())
    }
}

/// Разрешение целей: какой файл стоит за записью сейчас.
///
/// По умолчанию не знает ничего, и охрана живёт на путях из настроек — ровно
/// то, что видят все тесты, не про обновление целей. Обновление инструмента
/// здесь — перевешенный ответ, а не симлинк на диске.
#[derive(Clone, Default)]
pub struct FakeResolver(Arc<Mutex<ResolverInner>>);

#[derive(Default)]
struct ResolverInner {
    answers: std::collections::HashMap<String, LocatedTarget>,
    /// Вид файлов по пути: всё, на что указывала запись, плюс отмеченное явно.
    kinds: std::collections::HashMap<String, TargetKind>,
    calls: usize,
}

impl FakeResolver {
    /// Запись теперь ведёт сюда — как симлинк, перевешенный обновлением.
    pub fn points(&self, entry: &str, path: &str) {
        self.answers(entry, path, TargetKind::Binary);
    }

    /// Запись ведёт к файлу с шебангом — так граница отвечает про `qwen`
    /// из npm, чей `cli.js` начинается с `#!/usr/bin/env node`.
    pub fn points_to_script(&self, entry: &str, path: &str) {
        self.answers(entry, path, TargetKind::Script);
    }

    fn answers(&self, entry: &str, path: &str, kind: TargetKind) {
        let mut inner = self.0.lock().unwrap();
        inner.kinds.insert(path.to_string(), kind);
        inner.answers.insert(
            entry.to_string(),
            LocatedTarget {
                path: path.to_string(),
                kind,
            },
        );
    }

    /// Файл — ELF: так граница отвечает про интерпретатор (`/usr/bin/node`).
    pub fn is_elf(&self, path: &str) {
        self.0
            .lock()
            .unwrap()
            .kinds
            .insert(path.to_string(), TargetKind::Binary);
    }

    /// Запись ни во что не разрешается: файл как раз подменяют.
    pub fn loses(&self, entry: &str) {
        self.0.lock().unwrap().answers.remove(entry);
    }

    /// Сколько раз охрана спросила диск.
    pub fn calls(&self) -> usize {
        self.0.lock().unwrap().calls
    }
}

impl TargetResolving for FakeResolver {
    fn locate(&self, entry: &str) -> Option<LocatedTarget> {
        let mut inner = self.0.lock().unwrap();
        inner.calls += 1;
        inner.answers.get(entry).cloned()
    }

    fn kind_of(&self, path: &str) -> Option<TargetKind> {
        self.0.lock().unwrap().kinds.get(path).copied()
    }
}

#[derive(Clone)]
pub struct FakeSettings(pub Arc<Mutex<Settings>>);

impl FakeSettings {
    pub fn armed() -> FakeSettings {
        FakeSettings::guarding(&["/usr/bin/nano"])
    }

    pub fn guarding(paths: &[&str]) -> FakeSettings {
        let settings = Settings {
            vpn_app: Some(target("/usr/bin/happ")),
            blocked_countries: vec!["RU".to_string()],
            targets: paths.iter().map(|path| target(path)).collect(),
            ..Default::default()
        };
        FakeSettings(Arc::new(Mutex::new(settings)))
    }

    /// VPN задан туннелем, а не приложением — так настраивает терминальная версия.
    pub fn through_tunnel(name: &str) -> FakeSettings {
        let settings = FakeSettings::armed();
        settings
            .0
            .lock()
            .unwrap()
            .set_vpn_tunnel(Some(name.to_string()));
        settings
    }

    pub fn edit(&self, change: impl FnOnce(&mut Settings)) {
        let mut settings = self.0.lock().unwrap();
        change(&mut settings);
        settings.revision += 1;
    }

    /// Правка мимо ревизии — как у потолка паузы и списка сервисов адреса:
    /// вердикт она не обесценивает.
    pub fn edit_untracked(&self, change: impl FnOnce(&mut Settings)) {
        change(&mut self.0.lock().unwrap());
    }
}

pub fn target(path: &str) -> Target {
    Target {
        entry: path.to_string(),
        display_name: path.rsplit('/').next().unwrap_or(path).to_string(),
        kind: TargetKind::Binary,
        path: path.to_string(),
        launch_paths: vec![],
    }
}

impl SettingsProviding for FakeSettings {
    fn settings(&self) -> Settings {
        self.0.lock().unwrap().clone()
    }
}

// --- приёмники --------------------------------------------------------------

/// Приёмник проверок: тесты смотрят, что записалось про попытки — включая те,
/// где запрос так и не ушёл.
#[derive(Clone, Default)]
pub struct RecordingChecks(pub Arc<Mutex<Vec<CheckEvent>>>);

impl RecordingChecks {
    pub fn events(&self) -> Vec<CheckEvent> {
        self.0.lock().unwrap().clone()
    }
}

impl CheckReporting for RecordingChecks {
    fn record(&self, event: CheckEvent) {
        self.0.lock().unwrap().push(event);
    }
}

/// Одна запись журнала глазами теста: кто, по какой причине и каким основанием.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub pid: i32,
    pub target_name: String,
    pub reason: String,
    pub matched_by: weto_core::process::MatchBasis,
}

#[derive(Clone, Default)]
pub struct RecordingReporter(Arc<Mutex<Recorded>>);

#[derive(Default)]
pub struct Recorded {
    /// Причины завершений в порядке поступления.
    pub kill_reasons: Vec<String>,
    /// Завершённые процессы: про них уходит уведомление.
    pub killed: Vec<i32>,
    /// Те из них, про кого заводится запись журнала: стоявшую цель эпизод паузы
    /// уже описал, и второй записи про тот же pid не бывает.
    pub recordable: Vec<i32>,
    /// Контексты завершений: по ним проверяется диагностика, а не только текст.
    pub kill_contexts: Vec<KillContext>,
    /// Сколько раз эпизод объявлен законченным.
    pub finished: usize,
    /// Записи «на паузе»: цели, потомки и шеллы.
    pub paused: Vec<Entry>,
    /// Записи эпизода восстановления.
    pub recovered: Vec<Entry>,
    /// Исходы стояния: (общий, исход записей шелла).
    pub resolutions: Vec<(String, Option<String>)>,
    /// Исходы отдельных процессов, расходящиеся с общим исходом эпизода.
    pub outcome_of: std::collections::HashMap<i32, String>,
    /// Записи, отпущенные снятием цели с охраны: (pid, свой исход) в порядке
    /// поступления. Исход у них приходит раньше эпизодного и своим проходом.
    pub released: Vec<(Vec<i32>, String)>,
    /// Контексты записей паузы: разбор свежести живёт здесь.
    pub pause_contexts: Vec<KillContext>,
    /// Причины, названные эпизоду паузы ответом пробы вместо «Выход ещё
    /// не проверен»: в журнале ими переписываются все записи эпизода.
    pub named_reasons: Vec<String>,
    /// Цели, о потере терминала которых уведомили: порт `notifyBackgrounded`.
    pub backgrounded: Vec<String>,
}

impl RecordingReporter {
    pub fn recorded(&self) -> std::sync::MutexGuard<'_, Recorded> {
        self.0.lock().unwrap()
    }

    /// Забыть записанное — как `World::forget_signals` для сигналов.
    pub fn forget(&self) {
        *self.0.lock().unwrap() = Recorded::default();
    }

    pub fn paused_pids(&self) -> Vec<i32> {
        self.recorded().paused.iter().map(|e| e.pid).collect()
    }

    /// Исход процесса, если он расходится с общим исходом эпизода.
    pub fn outcome_of(&self, pid: i32) -> Option<String> {
        self.recorded().outcome_of.get(&pid).cloned()
    }

    pub fn resolutions(&self) -> Vec<String> {
        self.recorded()
            .resolutions
            .iter()
            .map(|(outcome, _)| outcome.clone())
            .collect()
    }
}

fn entries(processes: &[MatchedProcess], reason: &str) -> Vec<Entry> {
    processes
        .iter()
        .map(|process| Entry {
            pid: process.pid,
            target_name: process.target_name.clone(),
            reason: reason.to_string(),
            matched_by: process.matched_by,
        })
        .collect()
}

impl KillReporting for RecordingReporter {
    fn report(
        &self,
        killed: &[MatchedProcess],
        recordable: &[MatchedProcess],
        context: &KillContext,
    ) {
        let mut recorded = self.0.lock().unwrap();
        recorded.kill_reasons.push(context.reason.clone());
        recorded.kill_contexts.push(context.clone());
        recorded.killed.extend(killed.iter().map(|p| p.pid));
        recorded.recordable.extend(recordable.iter().map(|p| p.pid));
    }

    fn episode_finished(&self, _context: &KillContext) {
        self.0.lock().unwrap().finished += 1;
    }

    fn paused(&self, stopped: &[MatchedProcess], context: &KillContext) {
        let mut recorded = self.0.lock().unwrap();
        recorded.paused.extend(entries(stopped, &context.reason));
        recorded.pause_contexts.push(context.clone());
    }

    fn recovered(&self, standing: &[RecoveredProcess], context: &KillContext) {
        let processes: Vec<MatchedProcess> = standing
            .iter()
            .map(|recovered| recovered.process.clone())
            .collect();
        let mut recorded = self.0.lock().unwrap();
        recorded
            .recovered
            .extend(entries(&processes, &context.reason));
        recorded.pause_contexts.push(context.clone());
    }

    fn pause_reason_named(&self, reason: &str) {
        self.0
            .lock()
            .unwrap()
            .named_reasons
            .push(reason.to_string());
    }

    fn released(&self, pids: &[i32], outcome: &str, _context: &KillContext) {
        self.0
            .lock()
            .unwrap()
            .released
            .push((pids.to_vec(), outcome.to_string()));
    }

    fn pause_resolved(
        &self,
        outcome: &str,
        shell_outcome: Option<&str>,
        exceptions: &[OutcomeException],
        _context: &KillContext,
    ) {
        let mut recorded = self.0.lock().unwrap();
        recorded
            .resolutions
            .push((outcome.to_string(), shell_outcome.map(str::to_string)));
        for exception in exceptions {
            for pid in &exception.pids {
                recorded.outcome_of.insert(*pid, exception.text.clone());
            }
        }
    }

    fn backgrounded(&self, target_name: &str) {
        self.0
            .lock()
            .unwrap()
            .backgrounded
            .push(target_name.to_string());
    }
}

// --- сборка -----------------------------------------------------------------

pub struct Harness {
    pub controller: Arc<GuardController>,
    /// Пробы, ожидающие ответа: тест сам решает, когда он приходит.
    pub probes: QueuedProbes,
    pub network: FakeNetwork,
    pub geo: FakeGeo,
    /// Сервисы адреса: плановая проверка ходит к ним, а не к ipinfo.
    pub ip: FakeIp,
    pub settings: FakeSettings,
    pub world: World,
    pub reporter: RecordingReporter,
    pub checks: RecordingChecks,
    pub resolver: FakeResolver,
    pub terminal_modes: RecordingTerminalModes,
    /// Кому и через какой шелл ввели `fg`.
    pub returner: RecordingReturner,
    /// Ввод `fg`, ожидающий своего потока: как и у пробы, порядок задаёт тест.
    pub returns: QueuedProbes,
    pub ledger_path: std::path::PathBuf,
    /// Каталог живёт ровно столько, сколько стенд: учёт остановленных пишется
    /// настоящим файлом, а не выдумкой.
    _home: tempfile::TempDir,
}

impl Harness {
    /// Такт вместе с ответом пробы, которую он запустил.
    ///
    /// Проходов тут два: сперва такт — он применяет к целям известное сейчас
    /// и отпускает пробу, — а следом проход ответа. В приложении между ними
    /// проходит время запроса; тесту нужен только порядок, и он здесь явный.
    pub fn tick(&self) -> GuardPhase {
        self.controller.tick();
        self.settle()
    }

    /// То же для кнопки.
    pub fn probe_now(&self) -> GuardPhase {
        self.controller.probe_now();
        self.settle()
    }

    /// Довести охрану до «На страже» и забыть вступление.
    ///
    /// Холодный старт ставит цели до первого ответа, ответ их возвращает, а снимает
    /// обязательство следующий проход — по наблюдению. Это история своего эпизода:
    /// тестам дальше нужна чистая доска — ни сигналов, ни записей, ни режимов
    /// терминала вступления. Сама эта история проверяется отдельно, без забывания.
    pub fn guarded(&self) -> GuardPhase {
        self.tick();
        let phase = self.controller.tick();
        self.settle();
        self.world.forget_signals();
        self.reporter.forget();
        self.terminal_modes.forget();
        phase
    }

    /// Ответ пришёл: фаза после того, как проход ответа применил его к целям.
    pub fn settle(&self) -> GuardPhase {
        self.probes.settle();
        self.controller.phase()
    }

    /// Процессы по умолчанию: цель `nano` и живой VPN-клиент. Без клиента
    /// локальное основание — «приложение не запущено», и до гео дело не дойдёт.
    pub fn default_world() -> Vec<ProcessSnapshot> {
        vec![
            ProcessSnapshot {
                pid: 42,
                parent_pid: 1,
                executable_path: "/usr/bin/nano".to_string(),
                arguments: Some(vec!["nano".to_string()]),
                ..ProcessSnapshot::default()
            },
            ProcessSnapshot {
                pid: 77,
                parent_pid: 1,
                executable_path: "/usr/bin/happ".to_string(),
                arguments: Some(vec!["happ".to_string()]),
                ..ProcessSnapshot::default()
            },
        ]
    }
}

/// Без окна коалесценции: почти всем случаям оно только мешает, а проверяется
/// оно отдельным тестом.
pub fn harness() -> Harness {
    build(
        std::time::Duration::ZERO,
        FakeSettings::armed(),
        World::of(Harness::default_world()),
        &[],
    )
}

pub fn harness_with_window(window: std::time::Duration) -> Harness {
    build(
        window,
        FakeSettings::armed(),
        World::of(Harness::default_world()),
        &[],
    )
}

/// Стенд со своим миром процессов и своим учётом остановленных.
pub fn build(
    window: std::time::Duration,
    settings: FakeSettings,
    world: World,
    ledger: &[weto_config::stopped::StoppedProcess],
) -> Harness {
    let home = tempfile::tempdir().expect("временный каталог");
    let ledger_path = home.path().join("stopped.json");
    if !ledger.is_empty() {
        let mut store = weto_config::stopped::StoppedLedger::default();
        store.add(ledger);
        store.save(&ledger_path).expect("учёт записался");
    }
    let signaler = Box::new(world.clone());
    build_over(window, settings, world, signaler, home, ledger_path)
}

/// Стенд, у которого сигналы идут через свою границу поверх того же мира.
///
/// Нужен ровно там, где тесту надо замереть внутри прохода — например, поймать
/// такт на отправке SIGSTOP и позвать штатный выход, пока такт ещё идёт.
/// Подменяется при этом та же граница, что и всегда, а не внутренности охраны.
pub fn build_with_signaler(
    settings: FakeSettings,
    world: World,
    signaler: Box<dyn ProcessSignaling>,
) -> Harness {
    let home = tempfile::tempdir().expect("временный каталог");
    let ledger_path = home.path().join("stopped.json");
    build_over(
        std::time::Duration::ZERO,
        settings,
        world,
        signaler,
        home,
        ledger_path,
    )
}

/// Стенд поверх испорченного файла учёта. Отдельной сборкой, потому что учёт
/// читается границей один раз — при создании: подложить сломанный файл позже
/// значило бы проверять не тот случай.
pub fn build_with_broken_ledger(settings: FakeSettings, world: World) -> Harness {
    let home = tempfile::tempdir().expect("временный каталог");
    let ledger_path = home.path().join("stopped.json");
    std::fs::write(&ledger_path, "{ это не json").expect("файл записался");
    let signaler = Box::new(world.clone());
    build_over(
        std::time::Duration::ZERO,
        settings,
        world,
        signaler,
        home,
        ledger_path,
    )
}

fn build_over(
    window: std::time::Duration,
    settings: FakeSettings,
    world: World,
    signaler: Box<dyn ProcessSignaling>,
    home: tempfile::TempDir,
    ledger_path: std::path::PathBuf,
) -> Harness {
    let network = FakeNetwork::healthy_tunnel();
    let exit = Exit::new();
    let geo = FakeGeo::over(exit.clone());
    let ip = FakeIp::over(exit);
    let reporter = RecordingReporter::default();
    let checks = RecordingChecks::default();

    let probes = QueuedProbes::default();
    let resolver = FakeResolver::default();
    let terminal_modes = RecordingTerminalModes::default();
    let returner = RecordingReturner::default();
    let returns = QueuedProbes::default();

    let controller = Arc::new(
        // Разрешение целей — с подменой границы, а не с умолчанием Linux:
        // стенд обязан собираться и под Windows, где умолчания нет.
        GuardController::with_target_resolution(
            Box::new(network.clone()),
            Box::new(geo.clone()),
            Box::new(NoSecret),
            Box::new(settings.clone()),
            ProcessEnforcer::new(Box::new(world.clone()), signaler, ledger_path.clone())
                .with_terminal_modes(Box::new(terminal_modes.clone())),
            Box::new(reporter.clone()),
            Box::new(checks.clone()),
            Box::new(resolver.clone()),
        )
        .with_ip_checker(Box::new(ip.clone()))
        .with_coalesce_window(window)
        .with_probes(Box::new(probes.clone()))
        .with_returns(Box::new(returns.clone()))
        .with_terminal_returner(Box::new(returner.clone())),
    );

    Harness {
        controller,
        probes,
        network,
        geo,
        ip,
        settings,
        world,
        reporter,
        checks,
        resolver,
        terminal_modes,
        returner,
        returns,
        ledger_path,
        _home: home,
    }
}

/// Процесс с терминалом: группа и передняя группа tty задаются явно.
pub fn process(
    pid: i32,
    parent_pid: i32,
    executable_path: &str,
    process_group: i32,
    terminal_foreground_group: i32,
) -> ProcessSnapshot {
    ProcessSnapshot {
        pid,
        parent_pid,
        executable_path: executable_path.to_string(),
        arguments: Some(vec![executable_path.to_string()]),
        process_group,
        terminal_foreground_group,
        terminal_device: 0,
        is_stopped: false,
    }
}

/// Тот же процесс на терминале с номером `device` (`tty_nr`).
pub fn on_terminal(process: ProcessSnapshot, device: i32) -> ProcessSnapshot {
    ProcessSnapshot {
        terminal_device: device,
        ..process
    }
}

// --- режим терминала --------------------------------------------------------

/// Режим терминала без терминала: что сняли и что вернули — ровно то, что нужно
/// доказать. Настоящая граница трогала бы настоящие терминалы по выдуманным номерам.
#[derive(Clone, Default)]
pub struct RecordingTerminalModes(Arc<Mutex<(Vec<i32>, Vec<TerminalMode>)>>);

impl RecordingTerminalModes {
    pub fn captured(&self) -> Vec<i32> {
        self.0.lock().unwrap().0.clone()
    }

    pub fn restored(&self) -> Vec<i32> {
        self.0
            .lock()
            .unwrap()
            .1
            .iter()
            .map(|mode| mode.device)
            .collect()
    }

    /// Забыть снятые и возвращённые режимы — как `World::forget_signals`.
    pub fn forget(&self) {
        let mut modes = self.0.lock().unwrap();
        modes.0.clear();
        modes.1.clear();
    }
}

impl TerminalModeKeeping for RecordingTerminalModes {
    fn capture(&self, device: i32) -> Result<TerminalMode, TerminalModeError> {
        self.0.lock().unwrap().0.push(device);
        Ok(TerminalMode {
            device,
            path: "/dev/pts/3".into(),
            attributes: b"raw".to_vec(),
        })
    }

    fn restore(&self, mode: &TerminalMode) -> Result<(), TerminalModeError> {
        self.0.lock().unwrap().1.push(mode.clone());
        Ok(())
    }
}

// --- ввод `fg` ---------------------------------------------------------------

type ReturnHook = Box<dyn Fn() + Send + Sync>;

#[derive(Default)]
struct ReturnerInner {
    /// Пары «цель, шелл» в порядке ввода.
    calls: Vec<(i32, i32)>,
    refuses: bool,
    /// Что делает с миром введённый `fg`.
    on_return: Option<ReturnHook>,
}

/// Ввод `fg` без tmux: кому ввели и через какой шелл. Настоящая граница запускала бы
/// настоящий tmux по выдуманным номерам терминалов.
#[derive(Clone, Default)]
pub struct RecordingReturner(Arc<Mutex<ReturnerInner>>);

impl RecordingReturner {
    pub fn calls(&self) -> Vec<(i32, i32)> {
        self.0.lock().unwrap().calls.clone()
    }

    /// Вводить нечем: не tmux или tmux не отвечает.
    pub fn refuses(&self) {
        self.0.lock().unwrap().refuses = true;
    }

    pub fn on_return(&self, hook: impl Fn() + Send + Sync + 'static) {
        self.0.lock().unwrap().on_return = Some(Box::new(hook));
    }
}

impl TerminalForegroundReturning for RecordingReturner {
    fn return_to_foreground(
        &self,
        target: &ProcessSnapshot,
        shell: &ProcessSnapshot,
        _processes: &[ProcessSnapshot],
    ) -> Result<(), TerminalReturnError> {
        let inner = &mut *self.0.lock().unwrap();
        inner.calls.push((target.pid, shell.pid));
        if inner.refuses {
            return Err(TerminalReturnError::NoWayToType);
        }
        if let Some(hook) = &inner.on_return {
            hook();
        }
        Ok(())
    }
}

/// Процесс без управляющего терминала: демон или GUI.
pub fn detached(pid: i32, parent_pid: i32, executable_path: &str) -> ProcessSnapshot {
    process(pid, parent_pid, executable_path, 0, 0)
}

//! Проверка адреса сервисами адреса — на локальном HTTP-сервере, как проба гео:
//! настоящий клиент, настоящий сокет, записанные ответы.

use std::collections::{BTreeMap, HashMap};
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use weto_core::ip_service::{
    answer_from_reply, trace_of, AddressFailure, AddressOutcome, HeaderSecrets, IpService,
    IpServiceHeader, ServiceReply,
};
use weto_sys::header_secrets::HeaderSecretStore;
use weto_sys::ip_check::{HttpIpChecker, IpChecking};
use weto_sys::secret_store::{SecretError, SecretStoring};

#[derive(Clone)]
struct Canned {
    status: u16,
    body: String,
    delay: Duration,
    location: Option<String>,
}

/// Одно принятое обращение: путь вместе с параметрами и заголовки.
#[derive(Clone, Debug)]
struct Seen {
    target: String,
    headers: HashMap<String, String>,
}

struct Server {
    port: u16,
    routes: Arc<Mutex<HashMap<String, Canned>>>,
    seen: Arc<Mutex<Vec<Seen>>>,
}

impl Server {
    fn start() -> Server {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let routes: Arc<Mutex<HashMap<String, Canned>>> = Arc::default();
        let seen: Arc<Mutex<Vec<Seen>>> = Arc::default();
        let (served, noted) = (routes.clone(), seen.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let (served, noted) = (served.clone(), noted.clone());
                // Своя нить на соединение: медленный ответ не должен держать остальных —
                // сервисы спрашиваются параллельно, и это проверяется временем.
                std::thread::spawn(move || serve(stream, &served, &noted));
            }
        });
        Server { port, routes, seen }
    }

    fn answers(self, path: &str, status: u16, body: &str) -> Server {
        self.routes.lock().unwrap().insert(
            path.to_string(),
            Canned {
                status,
                body: body.to_string(),
                delay: Duration::ZERO,
                location: None,
            },
        );
        self
    }

    fn redirects(self, path: &str, status: u16, location: &str) -> Server {
        self.routes.lock().unwrap().insert(
            path.to_string(),
            Canned {
                status,
                body: String::new(),
                delay: Duration::ZERO,
                location: Some(location.to_string()),
            },
        );
        self
    }

    fn answers_slowly(self, path: &str, body: &str, delay: Duration) -> Server {
        self.routes.lock().unwrap().insert(
            path.to_string(),
            Canned {
                status: 200,
                body: body.to_string(),
                delay,
                location: None,
            },
        );
        self
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    fn requests(&self) -> Vec<Seen> {
        self.seen.lock().unwrap().clone()
    }
}

fn serve(
    mut stream: TcpStream,
    routes: &Arc<Mutex<HashMap<String, Canned>>>,
    seen: &Arc<Mutex<Vec<Seen>>>,
) {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).is_err() {
        return;
    }
    let mut headers = HashMap::new();
    let mut line = String::new();
    while reader.read_line(&mut line).map(|n| n > 0).unwrap_or(false) {
        if line.trim().is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_lowercase(), value.trim().to_string());
        }
        line.clear();
    }

    let target = request_line
        .split_whitespace()
        .nth(1)
        .unwrap_or("/")
        .to_string();
    let path = target.split('?').next().unwrap_or("/").to_string();
    seen.lock().unwrap().push(Seen { target, headers });
    let canned = routes.lock().unwrap().get(&path).cloned();

    let response = match canned {
        Some(canned) => {
            std::thread::sleep(canned.delay);
            let location = canned
                .location
                .map(|target| format!("Location: {target}\r\n"))
                .unwrap_or_default();
            format!(
                "HTTP/1.1 {} X\r\n{location}Content-Length: {}\r\nConnection: close\r\n\r\n{}",
                canned.status,
                canned.body.len(),
                canned.body
            )
        }
        None => {
            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string()
        }
    };
    let _ = stream.write_all(response.as_bytes());
}

fn service(name: &str, url: String, field: Option<&str>) -> IpService {
    IpService {
        id: format!("id-{name}"),
        name: name.to_string(),
        url,
        json_field: field.map(str::to_string),
        headers: Vec::new(),
        enabled: true,
        builtin: false,
    }
}

/// Хранилище в памяти: граница `SecretStoring` — единственное, что здесь подменяется.
#[derive(Clone, Default)]
struct MemorySecret(Arc<Mutex<Option<String>>>);

impl SecretStoring for MemorySecret {
    fn load(&self) -> Result<Option<String>, SecretError> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn save(&self, token: &str) -> Result<(), SecretError> {
        *self.0.lock().unwrap() = Some(token.to_string());
        Ok(())
    }
    fn delete(&self) -> Result<(), SecretError> {
        *self.0.lock().unwrap() = None;
        Ok(())
    }
}

fn checker(memory: &MemorySecret) -> HttpIpChecker {
    HttpIpChecker::new(HeaderSecretStore::new(Box::new(memory.clone())))
        .with_timeout(Duration::from_secs(2))
}

#[test]
fn every_active_service_is_asked_and_agreeing_answers_make_the_address() {
    let server = Server::start()
        .answers("/json", 200, r#"{"data":{"ip":"203.0.113.28"}}"#)
        .answers("/text", 200, "203.0.113.28\n");
    let services = [
        service("geojs", server.url("/json"), Some("data.ip")),
        service("myip", server.url("/text"), None),
    ];

    let check = checker(&MemorySecret::default()).check(&services);

    assert_eq!(
        check.outcome(),
        AddressOutcome::Agreed("203.0.113.28".to_string())
    );
    assert_eq!(check.answers.len(), 2);
    assert_eq!(check.answers[0].name, "geojs");
    assert_eq!(server.requests().len(), 2);
}

/// В трассе — имя сервиса, URL целиком с параметрами, код, время и сырое тело.
#[test]
fn the_trace_carries_the_full_url_the_code_and_the_raw_body() {
    let server = Server::start().answers("/ip", 200, "203.0.113.28");
    let url = server.url("/ip?format=text&mark=public");

    let check = checker(&MemorySecret::default()).check(&[service("myip", url.clone(), None)]);

    let trace = &check.traces[0];
    assert_eq!(trace.service, "myip");
    assert_eq!(trace.url, url);
    assert_eq!(server.requests()[0].target, "/ip?format=text&mark=public");
    assert_eq!(trace.http_status, Some(200));
    assert_eq!(trace.body.as_deref(), Some("203.0.113.28"));
    assert!(trace.duration_milliseconds.is_some());
    assert_eq!(trace.failure, None);
}

#[test]
fn services_are_asked_in_parallel_and_a_slow_one_does_not_hold_the_rest() {
    let server = Server::start()
        .answers_slowly("/a", "203.0.113.28", Duration::from_millis(700))
        .answers_slowly("/b", "203.0.113.28", Duration::from_millis(700))
        .answers_slowly("/c", "203.0.113.28", Duration::from_millis(700));
    let services = [
        service("a", server.url("/a"), None),
        service("b", server.url("/b"), None),
        service("c", server.url("/c"), None),
    ];

    let started = Instant::now();
    let check = checker(&MemorySecret::default()).check(&services);

    assert!(
        started.elapsed() < Duration::from_millis(1800),
        "три запроса по 0,7 с подряд дали бы больше двух секунд: {:?}",
        started.elapsed()
    );
    assert_eq!(
        check.outcome(),
        AddressOutcome::Agreed("203.0.113.28".into())
    );
}

#[test]
fn a_service_that_outlives_the_timeout_is_a_failure_with_a_trace() {
    let server = Server::start().answers_slowly("/slow", "203.0.113.28", Duration::from_secs(3));
    let checker = HttpIpChecker::new(HeaderSecretStore::new(Box::new(MemorySecret::default())))
        .with_timeout(Duration::from_millis(300));

    let check = checker.check(&[service("slow", server.url("/slow"), None)]);

    assert!(matches!(
        check.answers[0].result,
        Err(AddressFailure::Network(_))
    ));
    assert_eq!(check.traces[0].http_status, None);
    assert!(check.traces[0].failure.is_some());
    assert_eq!(check.outcome(), AddressOutcome::Insufficient);
}

#[test]
fn http_errors_and_bad_bodies_are_failures_of_their_own_kind() {
    let server = Server::start()
        .answers("/denied", 401, "no key")
        .answers("/v6", 200, "2001:db8::1")
        .answers("/page", 200, "<html>")
        .answers("/nofield", 200, r#"{"ip":"203.0.113.28"}"#);
    let services = [
        service("denied", server.url("/denied"), None),
        service("v6", server.url("/v6"), None),
        service("page", server.url("/page"), None),
        service("nofield", server.url("/nofield"), Some("data.ip")),
        service("gone", server.url("/missing"), None),
    ];

    let check = checker(&MemorySecret::default()).check(&services);

    let results: Vec<_> = check.answers.iter().map(|a| a.result.clone()).collect();
    assert_eq!(results[0], Err(AddressFailure::Http(401)));
    assert_eq!(results[1], Err(AddressFailure::Ipv6));
    assert_eq!(results[2], Err(AddressFailure::NotAnAddress));
    assert_eq!(
        results[3],
        Err(AddressFailure::MissingField("data.ip".to_string()))
    );
    assert_eq!(results[4], Err(AddressFailure::Http(404)));
    // Тело отказа остаётся в трассе: оно и объясняет отказ.
    assert_eq!(check.traces[0].body.as_deref(), Some("no key"));
    assert_eq!(check.traces[0].http_status, Some(401));
}

/// Перенаправление — отказ с кодом, а не переход: иначе секретные заголовки ушли бы
/// на чужой хост. Второй сервер запроса не получает.
#[test]
fn a_redirect_is_a_refusal_and_is_never_followed() {
    let elsewhere = Server::start().answers("/ip", 200, "203.0.113.28");
    let origin = Server::start().redirects("/ip", 301, &elsewhere.url("/ip"));
    let mut secret = service("myip", origin.url("/ip"), None);
    secret.headers = vec![IpServiceHeader {
        name: "X-Key".to_string(),
        value: None,
        secret: true,
    }];
    let memory = MemorySecret::default();
    HeaderSecretStore::new(Box::new(memory.clone()))
        .put(
            &secret.id,
            BTreeMap::from([("X-Key".to_string(), "k-1".to_string())]),
        )
        .unwrap();

    let check = checker(&memory).check(&[secret]);

    assert_eq!(check.answers[0].result, Err(AddressFailure::Http(301)));
    assert_eq!(
        check.answers[0].result.clone().unwrap_err().display_text(),
        "Сервис отказал: 301"
    );
    assert_eq!(check.traces[0].http_status, Some(301));
    assert!(check.traces[0].failure.is_some());
    assert_eq!(origin.requests().len(), 1);
    assert!(
        elsewhere.requests().is_empty(),
        "на второй сервер запрос уйти не должен"
    );
}

#[test]
fn a_refused_connection_is_a_network_failure() {
    let port = {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.local_addr().unwrap().port()
    };

    let check = checker(&MemorySecret::default()).check(&[service(
        "down",
        format!("http://127.0.0.1:{port}/ip"),
        None,
    )]);

    assert!(matches!(
        check.answers[0].result,
        Err(AddressFailure::Network(_))
    ));
}

// --- заголовки ---------------------------------------------------------------

#[test]
fn plain_headers_come_from_settings_and_secret_ones_from_the_store() {
    let server = Server::start().answers("/ip", 200, "203.0.113.28");
    let memory = MemorySecret::default();
    let secrets = HeaderSecretStore::new(Box::new(memory.clone()));
    secrets
        .put(
            "id-private",
            BTreeMap::from([("Authorization".to_string(), "Bearer key-123".to_string())]),
        )
        .unwrap();
    let mut private = service("private", server.url("/ip"), None);
    private.headers = vec![
        IpServiceHeader {
            name: "Accept".to_string(),
            value: Some("text/plain".to_string()),
            secret: false,
        },
        IpServiceHeader {
            name: "Authorization".to_string(),
            value: None,
            secret: true,
        },
    ];

    let check = checker(&memory).check(&[private]);

    assert_eq!(
        check.outcome(),
        AddressOutcome::Agreed("203.0.113.28".into())
    );
    let seen = &server.requests()[0];
    assert_eq!(
        seen.headers.get("accept").map(String::as_str),
        Some("text/plain")
    );
    assert_eq!(
        seen.headers.get("authorization").map(String::as_str),
        Some("Bearer key-123")
    );
}

/// Заголовки в журнал не пишутся: ни имя, ни значение — тем более секретное.
#[test]
fn headers_never_reach_the_trace() {
    let server = Server::start().answers("/ip", 200, "203.0.113.28");
    let memory = MemorySecret::default();
    let secrets = HeaderSecretStore::new(Box::new(memory.clone()));
    secrets
        .put(
            "id-private",
            BTreeMap::from([("X-Key".to_string(), "very-secret".to_string())]),
        )
        .unwrap();
    let mut private = service("private", server.url("/ip"), None);
    private.headers = vec![IpServiceHeader {
        name: "X-Key".to_string(),
        value: None,
        secret: true,
    }];

    let check = checker(&memory).check(&[private]);

    let dumped = format!("{:?}", check.traces);
    assert!(!dumped.contains("very-secret"), "{dumped}");
    assert!(!dumped.contains("X-Key"), "{dumped}");
}

// --- одиночный запрос: проверка при добавлении ----------------------------------

#[test]
fn a_single_fetch_returns_the_raw_reply_with_code_time_and_body() {
    let server = Server::start().answers("/ip", 200, r#"{"data":{"ip":"203.0.113.28"}}"#);
    let candidate = service("new", server.url("/ip"), Some("data.ip"));

    let reply = checker(&MemorySecret::default()).fetch(&candidate, None);

    assert_eq!(reply.status, Some(200));
    assert_eq!(
        reply.body.as_deref(),
        Some(r#"{"data":{"ip":"203.0.113.28"}}"#)
    );
    assert_eq!(
        answer_from_reply(candidate.field(), &reply),
        Ok("203.0.113.28".to_string())
    );
    assert_eq!(trace_of(&candidate, &reply).url, candidate.url);
}

/// Проверка нового сервиса получает значения секретов от пользователя, а не из
/// хранилища: сервиса там ещё нет.
#[test]
fn a_single_fetch_takes_secret_values_given_by_the_caller() {
    let server = Server::start().answers("/ip", 200, "203.0.113.28");
    let mut candidate = service("new", server.url("/ip"), None);
    candidate.headers = vec![IpServiceHeader {
        name: "X-Key".to_string(),
        value: None,
        secret: true,
    }];
    let given = BTreeMap::from([("X-Key".to_string(), "given-value".to_string())]);

    let _: ServiceReply = checker(&MemorySecret::default()).fetch(&candidate, Some(&given));

    assert_eq!(
        server.requests()[0]
            .headers
            .get("x-key")
            .map(String::as_str),
        Some("given-value")
    );
}

// --- хранилище секретов заголовков ----------------------------------------------

#[test]
fn secrets_are_one_json_record_per_installation() {
    let memory = MemorySecret::default();
    let store = HeaderSecretStore::new(Box::new(memory.clone()));
    store
        .put(
            "a",
            BTreeMap::from([("X-Key".to_string(), "1".to_string())]),
        )
        .unwrap();
    store
        .put(
            "b",
            BTreeMap::from([("Authorization".to_string(), "2".to_string())]),
        )
        .unwrap();

    let raw = memory.load().unwrap().unwrap();
    assert_eq!(raw, r#"{"a":{"X-Key":"1"},"b":{"Authorization":"2"}}"#);
    assert_eq!(store.load().values_of("a")["X-Key"], "1");

    store.forget("a").unwrap();
    assert_eq!(store.load(), {
        let mut expected = HeaderSecrets::default();
        expected.set(
            "b",
            BTreeMap::from([("Authorization".to_string(), "2".to_string())]),
        );
        expected
    });
}

#[test]
fn a_broken_record_reads_as_no_secrets() {
    let memory = MemorySecret::default();
    memory.save("{ это не json").unwrap();
    let store = HeaderSecretStore::new(Box::new(memory));
    assert_eq!(store.load(), HeaderSecrets::default());
}

/// Для запроса испорченная запись — пустая, а пишущие пути не имеют права принять её
/// за пустую: `put` перезаписал бы чужие секреты, которые ещё можно починить руками.
#[test]
fn writes_refuse_a_broken_record_and_leave_it_untouched() {
    let memory = MemorySecret::default();
    memory.save("{ это не json").unwrap();
    let store = HeaderSecretStore::new(Box::new(memory.clone()));

    let put = store.put(
        "a",
        BTreeMap::from([("X-Key".to_string(), "1".to_string())]),
    );
    assert!(matches!(put, Err(SecretError::Read(_))), "{put:?}");
    assert!(matches!(store.forget("a"), Err(SecretError::Read(_))));

    assert_eq!(memory.load().unwrap().as_deref(), Some("{ это не json"));
}

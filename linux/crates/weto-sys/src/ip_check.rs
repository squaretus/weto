//! Проверка адреса: спрашивает у сервисов адреса, какой IPv4 они видят у нас.
//!
//! Все активные сервисы — параллельно, по одному запросу на каждый, с таймаутом
//! пять секунд. Ни ipinfo, ни подтверждение страны здесь не спрашиваются: это
//! дешёвая часть охраны, которая идёт раз в пять секунд. Блокирующий `ureq`,
//! как и у гео-пробы: у приложения уже есть свой цикл событий, а второй
//! планировщик ради нескольких запросов — цена без выгоды.

use std::collections::BTreeMap;
use std::time::{Duration, Instant, SystemTime};

use weto_core::geo::GeoFailure;
use weto_core::ip_service::{
    answer_from_reply, trace_of, AddressCheck, IpService, ServiceAnswer, ServiceReply,
    REQUEST_TIMEOUT_SECONDS,
};

use crate::geo_probe::translate_transport;
use crate::header_secrets::HeaderSecretStore;

pub trait IpChecking: Send + Sync {
    /// Проверка адреса: все переданные сервисы спрашиваются параллельно.
    /// Ответы идут в порядке списка — от него зависит порядок групп расхождения.
    fn check(&self, services: &[IpService]) -> AddressCheck;

    /// Один запрос как есть, без разбора, — проверка при добавлении и `weto ipservice test`:
    /// человеку нужен сырой ответ (код, время, тело). `secrets` — значения секретных
    /// заголовков от вызывающего (у нового сервиса в хранилище их ещё нет);
    /// `None` — взять из хранилища.
    fn fetch(
        &self,
        service: &IpService,
        secrets: Option<&BTreeMap<String, String>>,
    ) -> ServiceReply;
}

pub struct HttpIpChecker {
    timeout: Duration,
    secrets: HeaderSecretStore,
}

impl HttpIpChecker {
    pub fn new(secrets: HeaderSecretStore) -> HttpIpChecker {
        HttpIpChecker {
            timeout: Duration::from_secs(REQUEST_TIMEOUT_SECONDS),
            secrets,
        }
    }

    /// Таймаут задаётся снаружи только ради тестов: пять секунд на случай
    /// никто ждать не станет.
    pub fn with_timeout(mut self, timeout: Duration) -> HttpIpChecker {
        self.timeout = timeout;
        self
    }

    fn request(&self, service: &IpService, secrets: &BTreeMap<String, String>) -> ServiceReply {
        // Перенаправлениям не следуем: секретные заголовки не должны уходить на
        // чужой хост. Ответ 3xx — отказ с кодом, как любая HTTP-ошибка.
        let agent = ureq::AgentBuilder::new().redirects(0).build();
        let mut request = agent.get(&service.url).timeout(self.timeout);
        for header in &service.headers {
            let value = if header.secret {
                secrets.get(&header.name).map(String::as_str)
            } else {
                header.value.as_deref()
            };
            // Секретный заголовок без значения не уходит вовсе: сервис ответит
            // отказом, и это видно в трассе, а не подменяется пустой строкой.
            if let Some(value) = value {
                request = request.set(&header.name, value);
            }
        }

        let started = Instant::now();
        let outcome = request.call();
        let milliseconds = started.elapsed().as_millis() as u64;

        match outcome {
            // При `redirects(0)` ureq отдаёт 3xx как `Ok`: за отказ его принимаем сами.
            Ok(response) if (300..400).contains(&response.status()) => {
                let code = response.status();
                ServiceReply {
                    status: Some(code),
                    milliseconds,
                    body: response.into_string().ok(),
                    failure: Some(GeoFailure::from_http_status(code).display_text()),
                }
            }
            Ok(response) => {
                let status = response.status();
                match response.into_string() {
                    Ok(body) => ServiceReply {
                        status: Some(status),
                        milliseconds,
                        body: Some(body),
                        failure: None,
                    },
                    Err(_) => ServiceReply {
                        status: Some(status),
                        milliseconds,
                        body: None,
                        failure: Some(
                            GeoFailure::Other("ответ не прочитался".into()).display_text(),
                        ),
                    },
                }
            }
            // Тело отказа и объясняет отказ — как у гео-пробы.
            Err(ureq::Error::Status(code, response)) => ServiceReply {
                status: Some(code),
                milliseconds,
                body: response.into_string().ok(),
                failure: Some(GeoFailure::from_http_status(code).display_text()),
            },
            Err(ureq::Error::Transport(transport)) => ServiceReply {
                status: None,
                milliseconds,
                body: None,
                failure: Some(translate_transport(&transport).display_text()),
            },
        }
    }
}

impl IpChecking for HttpIpChecker {
    fn check(&self, services: &[IpService]) -> AddressCheck {
        // Хранилище читается один раз на проверку, а не по разу на сервис.
        let secrets = self.secrets.load();
        let replies: Vec<ServiceReply> = std::thread::scope(|scope| {
            let handles: Vec<_> = services
                .iter()
                .map(|service| {
                    let values = secrets.values_of(&service.id);
                    scope.spawn(move || self.request(service, &values))
                })
                .collect();
            handles
                .into_iter()
                .map(|handle| {
                    handle.join().unwrap_or_else(|_| ServiceReply {
                        status: None,
                        milliseconds: 0,
                        body: None,
                        failure: Some("запрос прерван".to_string()),
                    })
                })
                .collect()
        });

        let mut answers = Vec::with_capacity(services.len());
        let mut traces = Vec::with_capacity(services.len());
        for (service, reply) in services.iter().zip(&replies) {
            answers.push(ServiceAnswer {
                name: service.name.clone(),
                result: answer_from_reply(service.field(), reply),
            });
            traces.push(trace_of(service, reply));
        }
        AddressCheck {
            answers,
            traces,
            checked_at: SystemTime::now(),
        }
    }

    fn fetch(
        &self,
        service: &IpService,
        secrets: Option<&BTreeMap<String, String>>,
    ) -> ServiceReply {
        match secrets {
            Some(values) => self.request(service, values),
            None => self.request(service, &self.secrets.values_of(&service.id)),
        }
    }
}

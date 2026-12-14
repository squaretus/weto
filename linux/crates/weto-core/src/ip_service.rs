//! Сервисы адреса: кто и как называет наш внешний IPv4.
//!
//! Раз в пять секунд охрана спрашивает только их, а ipinfo со страной — лишь когда
//! адрес новый или чтение неполное. Здесь живёт всё, что решается вычислением:
//! настройка сервиса, извлечение адреса из тела ответа, правило согласия нескольких
//! сервисов и тексты для пользователя. Запросы идут на границе (`weto-sys`), сюда
//! приходят уже прочитанные тела и числа.

use std::collections::BTreeMap;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::str::FromStr;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};

use crate::diagnostics::GeoServiceTrace;

/// Идентификатор встроенного сервиса. У добавленных — UUID в нижнем регистре.
pub const BUILTIN_ID: &str = "geojs";
pub const BUILTIN_NAME: &str = "geojs";
pub const BUILTIN_URL: &str = "https://get.geojs.io/v1/ip.json";
pub const BUILTIN_JSON_FIELD: &str = "ip";

/// Значение секретного заголовка в выгрузке и везде, где его показывают.
pub const SECRET_MASK: &str = "••••";

/// Таймаут запроса к сервису адреса, секунды.
pub const REQUEST_TIMEOUT_SECONDS: u64 = 5;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IpServiceHeader {
    pub name: String,
    /// Обычный заголовок хранит значение в настройках; у секретного значения
    /// в настройках нет вовсе — оно лежит в защищённом хранилище.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default)]
    pub secret: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IpService {
    pub id: String,
    /// Уникально без учёта регистра.
    pub name: String,
    /// Полный адрес, параметры — его часть.
    pub url: String,
    /// Путь к полю через точку (`data.ip`, число — индекс массива). Нет или пусто —
    /// весь ответ и есть адрес.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub json_field: Option<String>,
    #[serde(default)]
    pub headers: Vec<IpServiceHeader>,
    #[serde(default = "enabled_by_default")]
    pub enabled: bool,
    /// Только у geojs: удалить нельзя, выключить можно.
    #[serde(default)]
    pub builtin: bool,
}

fn enabled_by_default() -> bool {
    true
}

impl IpService {
    pub fn builtin() -> IpService {
        IpService {
            id: BUILTIN_ID.to_string(),
            name: BUILTIN_NAME.to_string(),
            url: BUILTIN_URL.to_string(),
            json_field: Some(BUILTIN_JSON_FIELD.to_string()),
            headers: Vec::new(),
            enabled: true,
            builtin: true,
        }
    }

    /// Поле без пустых строк: «нет» и «пусто» значат одно и то же.
    pub fn field(&self) -> Option<&str> {
        self.json_field
            .as_deref()
            .map(str::trim)
            .filter(|field| !field.is_empty())
    }
}

/// Умолчание, оно же значение при отсутствии ключа в старых настройках.
pub fn default_ip_services() -> Vec<IpService> {
    vec![IpService::builtin()]
}

/// Приводит читаемый из настроек список к инвариантам — как `IPServiceList(stored:)`
/// на macOS: записи без имени отбрасываются; встроенный (по идентификатору) на месте
/// и помечен, а у остальных признак снят; пропавший возвращается в начало; активных
/// нет — включается встроенный. Пустой список даёт один встроенный.
pub fn normalize_ip_services(stored: Vec<IpService>) -> Vec<IpService> {
    let mut list: Vec<IpService> = stored
        .into_iter()
        .filter(|service| !service.name.is_empty())
        .collect();
    if list.iter().all(|service| service.id != BUILTIN_ID) {
        list.insert(0, IpService::builtin());
    }
    for service in &mut list {
        service.builtin = service.id == BUILTIN_ID;
    }
    if !list.iter().any(|service| service.enabled) {
        if let Some(builtin) = list.iter_mut().find(|service| service.builtin) {
            builtin.enabled = true;
        }
    }
    list
}

/// Адрес годен для запроса к сервису адреса: схема `https` (без учёта регистра),
/// хост обязателен, пробелов нет. Только https — решение владельца: ключ доступа
/// лежит в заголовке и не должен уходить открытым текстом.
pub fn is_valid_url(text: &str) -> bool {
    let text = text.trim();
    if text.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return false;
    }
    let Some(prefix) = text.get(..8) else {
        return false;
    };
    if !prefix.eq_ignore_ascii_case("https://") {
        return false;
    }
    let rest = &text[8..];
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host_and_port = authority.rsplit('@').next().unwrap_or_default();
    let host = if let Some(bracketed) = host_and_port.strip_prefix('[') {
        bracketed.split(']').next().unwrap_or_default()
    } else {
        host_and_port.split(':').next().unwrap_or_default()
    };
    !host.is_empty()
}

/// Идентификатор нового сервиса: UUID версии 4 в нижнем регистре. Случайность
/// берётся у `RandomState` — std засевает его у ОС, а отдельная зависимость ради
/// одного идентификатора ядру не положена.
pub fn new_service_id() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};

    let mut bytes = [0u8; 16];
    for half in bytes.chunks_mut(8) {
        let mut hasher = RandomState::new().build_hasher();
        hasher.write_u128(
            SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or_default(),
        );
        half.copy_from_slice(&hasher.finish().to_le_bytes());
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

// --- секреты заголовков ------------------------------------------------------

/// Значения секретных заголовков всех сервисов: одна защищённая запись на установку,
/// JSON `{"<id сервиса>": {"<имя заголовка>": "<значение>"}}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct HeaderSecrets(pub BTreeMap<String, BTreeMap<String, String>>);

impl HeaderSecrets {
    /// Испорченная запись читается как пустая: охрана продолжает работать,
    /// а секретный заголовок просто не уйдёт и сервис ответит отказом.
    /// Только для чтения под запрос — пишущие пути берут `try_decode`.
    pub fn decode(text: &str) -> HeaderSecrets {
        HeaderSecrets::try_decode(text).unwrap_or_default()
    }

    /// Разбор с ошибкой наружу: запись, которую не разобрать, нельзя молча
    /// перезаписывать — в ней могут лежать секреты соседних сервисов.
    pub fn try_decode(text: &str) -> Result<HeaderSecrets, String> {
        serde_json::from_str(text).map_err(|error| error.to_string())
    }

    pub fn encode(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn values_of(&self, service_id: &str) -> BTreeMap<String, String> {
        self.0.get(service_id).cloned().unwrap_or_default()
    }

    pub fn set(&mut self, service_id: &str, values: BTreeMap<String, String>) {
        if values.is_empty() {
            self.0.remove(service_id);
        } else {
            self.0.insert(service_id.to_string(), values);
        }
    }

    pub fn forget(&mut self, service_id: &str) {
        self.0.remove(service_id);
    }
}

// --- ответ сервиса -----------------------------------------------------------

/// Чем ответ одного сервиса не стал адресом IPv4.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AddressFailure {
    /// Код HTTP не из успешных.
    Http(u16),
    /// Сети нет или запрос не дошёл; текст — тот же, что в журнале.
    Network(String),
    /// В ответе нет указанного поля.
    MissingField(String),
    NotAnAddress,
    /// Адрес есть, но IPv6: охрана сравнивает адреса IPv4.
    Ipv6,
}

impl AddressFailure {
    pub fn display_text(&self) -> String {
        match self {
            AddressFailure::Http(code) => format!("Сервис отказал: {code}"),
            AddressFailure::Network(text) => format!("Сервис не ответил: {text}"),
            AddressFailure::MissingField(path) => format!("В ответе нет поля {path}"),
            AddressFailure::NotAnAddress => "Ответ не похож на адрес IPv4. Если сервис отвечает \
                                             JSON, укажите поле с адресом"
                .to_string(),
            AddressFailure::Ipv6 => "Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4. \
                                     У большинства сервисов есть отдельный адрес для IPv4 — \
                                     обычно поддомен v4 или ipv4, или параметр в URL"
                .to_string(),
        }
    }
}

/// Ответ как он пришёл с границы, до разбора.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceReply {
    pub status: Option<u16>,
    pub milliseconds: u64,
    pub body: Option<String>,
    /// Текст отказа, как он пишется в журнале.
    pub failure: Option<String>,
}

/// Трасса запроса для журнала: имя сервиса, URL **целиком, с параметрами**, код,
/// время и сырое тело. Заголовков в трассе нет: ни имён, ни значений.
pub fn trace_of(service: &IpService, reply: &ServiceReply) -> GeoServiceTrace {
    GeoServiceTrace {
        service: service.name.clone(),
        url: service.url.clone(),
        http_status: reply.status,
        duration_milliseconds: Some(reply.milliseconds),
        body: reply.body.as_deref().map(GeoServiceTrace::trimmed),
        failure: reply.failure.clone(),
        phases: None,
        from_cache: false,
        cache_age_seconds: None,
    }
}

/// Адрес из ответа: код, транспорт, тело — в таком порядке.
pub fn answer_from_reply(
    json_field: Option<&str>,
    reply: &ServiceReply,
) -> Result<String, AddressFailure> {
    if let Some(code) = reply.status {
        if !(200..300).contains(&code) {
            return Err(AddressFailure::Http(code));
        }
    }
    let Some(body) = &reply.body else {
        return Err(AddressFailure::Network(
            reply
                .failure
                .clone()
                .unwrap_or_else(|| "ответ не прочитался".to_string()),
        ));
    };
    extract_address(body, json_field)
}

/// Адрес IPv4 из тела ответа: из поля JSON по пути или целиком.
pub fn extract_address(body: &str, json_field: Option<&str>) -> Result<String, AddressFailure> {
    let field = json_field.map(str::trim).filter(|field| !field.is_empty());
    let Some(path) = field else {
        return parse_ipv4(body);
    };

    let missing = || AddressFailure::MissingField(path.to_string());
    let mut value: serde_json::Value = serde_json::from_str(body).map_err(|_| missing())?;
    for segment in path.split('.') {
        value = match value {
            serde_json::Value::Array(mut items) => {
                let index: usize = segment.parse().map_err(|_| missing())?;
                if index >= items.len() {
                    return Err(missing());
                }
                items.swap_remove(index)
            }
            serde_json::Value::Object(mut fields) => fields.remove(segment).ok_or_else(missing)?,
            _ => return Err(missing()),
        };
    }
    match value {
        serde_json::Value::Null => Err(missing()),
        serde_json::Value::String(text) => parse_ipv4(&text),
        _ => Err(AddressFailure::NotAnAddress),
    }
}

fn parse_ipv4(text: &str) -> Result<String, AddressFailure> {
    let text = text.trim();
    if let Ok(address) = Ipv4Addr::from_str(text) {
        return Ok(address.to_string());
    }
    if Ipv6Addr::from_str(text).is_ok() {
        return Err(AddressFailure::Ipv6);
    }
    Err(AddressFailure::NotAnAddress)
}

// --- согласие ----------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceAnswer {
    pub name: String,
    pub result: Result<String, AddressFailure>,
}

/// Имена сервисов, назвавших один адрес, — в порядке списка настроек.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AddressGroup {
    pub address: String,
    pub services: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AddressOutcome {
    Agreed(String),
    /// Ответившие назвали разные адреса. Группы — по числу сервисов по убыванию,
    /// при равенстве — по первому появлению в списке.
    Disagreed(Vec<AddressGroup>),
    /// Согласия нет, но и расхождения тоже: слишком мало ответов.
    Insufficient,
}

/// Правило согласия. N — число активных сервисов, A — ответившие адресом.
///
/// - N = 1: ответил — согласие, иначе «недостаточно».
/// - N = 2: оба и равны — согласие; оба и разные — расхождение; иначе «недостаточно».
/// - N ≥ 3: среди ответивших есть разные — расхождение; иначе ≥ 2 одинаковых — согласие;
///   иначе «недостаточно».
pub fn consensus(answers: &[ServiceAnswer]) -> AddressOutcome {
    let groups = group_by_address(answers);
    let answered: usize = groups.iter().map(|group| group.services.len()).sum();

    match answers.len() {
        0 => AddressOutcome::Insufficient,
        1 => match groups.into_iter().next() {
            Some(group) => AddressOutcome::Agreed(group.address),
            None => AddressOutcome::Insufficient,
        },
        2 => match (groups.len(), answered) {
            (1, 2) => AddressOutcome::Agreed(groups[0].address.clone()),
            (2, _) => AddressOutcome::Disagreed(groups),
            _ => AddressOutcome::Insufficient,
        },
        _ => {
            if groups.len() > 1 {
                AddressOutcome::Disagreed(groups)
            } else if answered >= 2 {
                AddressOutcome::Agreed(groups[0].address.clone())
            } else {
                AddressOutcome::Insufficient
            }
        }
    }
}

/// Адрес → имена ответивших. Порядок групп: по числу сервисов, затем по первому
/// появлению; сортировка устойчива, поэтому второе условие достаётся даром.
pub fn group_by_address(answers: &[ServiceAnswer]) -> Vec<AddressGroup> {
    let mut groups: Vec<AddressGroup> = Vec::new();
    for answer in answers {
        let Ok(address) = &answer.result else {
            continue;
        };
        match groups.iter_mut().find(|group| &group.address == address) {
            Some(group) => group.services.push(answer.name.clone()),
            None => groups.push(AddressGroup {
                address: address.clone(),
                services: vec![answer.name.clone()],
            }),
        }
    }
    groups.sort_by_key(|group| std::cmp::Reverse(group.services.len()));
    groups
}

/// Итог одной плановой проверки адреса: что ответил каждый активный сервис,
/// трассы запросов и момент.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AddressCheck {
    pub answers: Vec<ServiceAnswer>,
    pub traces: Vec<GeoServiceTrace>,
    pub checked_at: SystemTime,
}

impl AddressCheck {
    pub fn outcome(&self) -> AddressOutcome {
        consensus(&self.answers)
    }

    /// Имена сервисов, не назвавших адрес, — в порядке списка.
    pub fn silent(&self) -> Vec<String> {
        self.answers
            .iter()
            .filter(|answer| answer.result.is_err())
            .map(|answer| answer.name.clone())
            .collect()
    }

    /// Чем проверка кончилась — одной строкой для журнала проверок и статуса.
    /// «Недостаточно» — по каждому молчавшему `<имя> — <текст отказа>` через `; `:
    /// текст един на обеих платформах.
    pub fn summary(&self) -> String {
        match self.outcome() {
            AddressOutcome::Agreed(address) => format!("сервисы адреса назвали {address}"),
            AddressOutcome::Disagreed(groups) => disagreement_text(&groups),
            AddressOutcome::Insufficient => {
                let refusals: Vec<String> =
                    self.answers
                        .iter()
                        .filter_map(|answer| {
                            answer.result.as_ref().err().map(|failure| {
                                format!("{} — {}", answer.name, failure.display_text())
                            })
                        })
                        .collect();
                if refusals.is_empty() {
                    "сервисы адреса не дали согласия".to_string()
                } else {
                    refusals.join("; ")
                }
            }
        }
    }
}

/// Detail «Помех» в журнале проверок: ipinfo назвал прежний адрес, а сервисы адреса
/// согласия не дали. Единый текст обеих платформ.
pub const SERVICES_SILENT_TEXT: &str = "сервисы адреса не ответили";

/// «не ответил» / «не ответили».
pub fn not_answered(count: usize) -> &'static str {
    if count == 1 {
        "не ответил"
    } else {
        "не ответили"
    }
}

/// `geojs, myip — 203.0.113.28; ifconfig — 198.51.100.7`
pub fn groups_text(groups: &[AddressGroup]) -> String {
    groups
        .iter()
        .map(|group| format!("{} — {}", group.services.join(", "), group.address))
        .collect::<Vec<_>>()
        .join("; ")
}

/// Имя ipinfo среди групп расхождения: он не сервис адреса, но называет адрес так же.
pub const IPINFO_GROUP_NAME: &str = "ipinfo";

/// Сервисы согласились на A, а полная проба — ipinfo — назвала B ≠ A: какой адрес
/// наш, неизвестно. Группы расхождения — сервисы с A, затем `ipinfo` с B. `None` —
/// расхождения нет: адреса совпали, ipinfo не назвал адрес или сами сервисы
/// не согласились (тогда расходятся они, а не ipinfo).
pub fn ipinfo_disagreement(
    check: &AddressCheck,
    ipinfo_address: Option<&str>,
) -> Option<Vec<AddressGroup>> {
    let (AddressOutcome::Agreed(agreed), Some(ipinfo_address)) = (check.outcome(), ipinfo_address)
    else {
        return None;
    };
    if ipinfo_address == agreed {
        return None;
    }
    let mut groups = group_by_address(&check.answers);
    groups.push(AddressGroup {
        address: ipinfo_address.to_string(),
        services: vec![IPINFO_GROUP_NAME.to_string()],
    });
    Some(groups)
}

/// Текст причины паузы и подробности журнала.
pub fn disagreement_text(groups: &[AddressGroup]) -> String {
    format!("Сервисы адреса разошлись: {}", groups_text(groups))
}

// --- проверка при добавлении -------------------------------------------------

/// Вывод проверки нового сервиса и можно ли его сохранить.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TestVerdict {
    pub text: String,
    pub saveable: bool,
}

/// Проверка при добавлении ipinfo не касается: сравнивается с опорным адресом —
/// адресом запомненного чтения охраны, а без него — согласованным адресом
/// действующих сервисов. Опоры нет — сравнивать не с чем.
pub fn test_verdict(
    result: &Result<String, AddressFailure>,
    reference: Option<&str>,
) -> TestVerdict {
    match (result, reference) {
        (Ok(address), Some(reference)) if address == reference => TestVerdict {
            text: format!("Адрес {address} совпадает с текущим адресом выхода"),
            saveable: true,
        },
        (Ok(address), Some(reference)) => TestVerdict {
            text: format!(
                "Сервис назвал {address}, текущий адрес выхода — {reference}. Провайдер \
                 выпускает этот сервис другим выходом: с ним цели вставали бы на паузу \
                 при исправном VPN"
            ),
            saveable: false,
        },
        (Ok(address), None) => TestVerdict {
            text: format!("Адрес {address}. Сравнить не с чем — адрес выхода ещё не проверен"),
            saveable: true,
        },
        (Err(failure), _) => TestVerdict {
            text: failure.display_text(),
            saveable: false,
        },
    }
}

// --- тексты ------------------------------------------------------------------

pub const LAST_ACTIVE_TEXT: &str = "Последний активный сервис выключить нельзя";
pub const BUILTIN_REMOVAL_TEXT: &str =
    "Встроенный сервис geojs удалить нельзя — его можно выключить, когда активен другой сервис";
pub const DUPLICATE_NAME_TEXT: &str = "Сервис с таким именем уже есть";
pub const EMPTY_NAME_TEXT: &str = "Введите название сервиса";
pub const INVALID_URL_TEXT: &str = "Адрес сервиса должен начинаться с https://";

pub const CONSENT_HINT: &str = "Сколько сервисов адреса должны назвать один и тот же адрес. \
                                Если хотя бы один назвал другой адрес — цели встают на паузу \
                                до совпадения.";
pub const URL_HINT: &str = "Адрес сервиса, который отвечает внешним IPv4. Ключ доступа кладите \
                            в секретный заголовок, а не в URL: URL пишется в журнал целиком.";
pub const JSON_FIELD_HINT: &str = "Путь к полю с адресом через точку, например data.ip. \
                                   Пусто — весь ответ и есть адрес.";
pub const SECRET_LOCK_HINT: &str =
    "Секретное значение: хранится в защищённом хранилище, в выгрузке скрыто";

/// Строка «Согласие» карточки по числу активных сервисов.
pub fn consent_text(active: usize) -> String {
    match active {
        0 | 1 => "нужен ответ единственного сервиса".to_string(),
        2 => "оба сервиса, один и тот же адрес".to_string(),
        n => format!("два одинаковых ответа из {n}, без расхождений"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(name: &str, address: &str) -> ServiceAnswer {
        ServiceAnswer {
            name: name.to_string(),
            result: Ok(address.to_string()),
        }
    }

    fn silent(name: &str) -> ServiceAnswer {
        ServiceAnswer {
            name: name.to_string(),
            result: Err(AddressFailure::Network("таймаут запроса".to_string())),
        }
    }

    const A: &str = "203.0.113.28";
    const B: &str = "198.51.100.7";

    // --- извлечение адреса ---

    #[test]
    fn the_whole_body_is_the_address_when_no_field_is_set() {
        assert_eq!(extract_address(" 203.0.113.28\n", None), Ok(A.to_string()));
        assert_eq!(
            extract_address("203.0.113.28", Some("  ")),
            Ok(A.to_string())
        );
    }

    #[test]
    fn the_address_is_taken_from_a_dotted_json_path() {
        let body = r#"{"data":{"ip":"203.0.113.28"}}"#;
        assert_eq!(extract_address(body, Some("data.ip")), Ok(A.to_string()));
        assert_eq!(
            extract_address(r#"{"ip":"203.0.113.28"}"#, Some("ip")),
            Ok(A.to_string())
        );
    }

    #[test]
    fn a_numeric_segment_is_an_array_index() {
        let body = r#"{"addresses":["198.51.100.7","203.0.113.28"]}"#;
        assert_eq!(
            extract_address(body, Some("addresses.1")),
            Ok(A.to_string())
        );
        assert_eq!(
            extract_address(body, Some("addresses.5")),
            Err(AddressFailure::MissingField("addresses.5".to_string()))
        );
    }

    #[test]
    fn a_missing_field_names_the_path() {
        assert_eq!(
            extract_address(r#"{"ip":"203.0.113.28"}"#, Some("data.ip")),
            Err(AddressFailure::MissingField("data.ip".to_string()))
        );
        assert_eq!(
            extract_address(r#"{"data":{"ip":null}}"#, Some("data.ip")),
            Err(AddressFailure::MissingField("data.ip".to_string()))
        );
        assert_eq!(
            extract_address("<html>", Some("data.ip")),
            Err(AddressFailure::MissingField("data.ip".to_string()))
        );
    }

    #[test]
    fn ipv6_and_garbage_are_told_apart() {
        assert_eq!(
            extract_address("2001:db8::1", None),
            Err(AddressFailure::Ipv6)
        );
        assert_eq!(
            extract_address(r#"{"ip":"2001:db8::1"}"#, Some("ip")),
            Err(AddressFailure::Ipv6)
        );
        assert_eq!(
            extract_address("<html>nope</html>", None),
            Err(AddressFailure::NotAnAddress)
        );
        assert_eq!(
            extract_address(r#"{"ip":42}"#, Some("ip")),
            Err(AddressFailure::NotAnAddress)
        );
        assert_eq!(
            extract_address("203.0.113.028", None),
            Err(AddressFailure::NotAnAddress),
            "ведущие нули — не адрес"
        );
    }

    #[test]
    fn a_reply_with_an_error_code_is_a_refusal_whatever_the_body_says() {
        let reply = ServiceReply {
            status: Some(401),
            milliseconds: 10,
            body: Some("203.0.113.28".to_string()),
            failure: None,
        };
        assert_eq!(
            answer_from_reply(None, &reply),
            Err(AddressFailure::Http(401))
        );
    }

    #[test]
    fn a_reply_without_a_body_carries_the_network_failure() {
        let reply = ServiceReply {
            status: None,
            milliseconds: 5000,
            body: None,
            failure: Some("таймаут запроса".to_string()),
        };
        assert_eq!(
            answer_from_reply(None, &reply),
            Err(AddressFailure::Network("таймаут запроса".to_string()))
        );
    }

    // --- согласие ---

    #[test]
    fn one_service_agrees_with_itself_or_is_not_enough() {
        assert_eq!(
            consensus(&[said("geojs", A)]),
            AddressOutcome::Agreed(A.to_string())
        );
        assert_eq!(consensus(&[silent("geojs")]), AddressOutcome::Insufficient);
    }

    #[test]
    fn two_services_need_both_answers_and_the_same_address() {
        assert_eq!(
            consensus(&[said("geojs", A), said("myip", A)]),
            AddressOutcome::Agreed(A.to_string())
        );
        assert_eq!(
            consensus(&[said("geojs", A), silent("myip")]),
            AddressOutcome::Insufficient
        );
        assert_eq!(
            consensus(&[silent("geojs"), silent("myip")]),
            AddressOutcome::Insufficient
        );
        assert_eq!(
            consensus(&[said("geojs", A), said("myip", B)]),
            AddressOutcome::Disagreed(vec![
                AddressGroup {
                    address: A.to_string(),
                    services: vec!["geojs".to_string()]
                },
                AddressGroup {
                    address: B.to_string(),
                    services: vec!["myip".to_string()]
                },
            ])
        );
    }

    #[test]
    fn three_services_agree_on_two_equal_answers_without_dissent() {
        assert_eq!(
            consensus(&[said("a", A), said("b", A), silent("c")]),
            AddressOutcome::Agreed(A.to_string())
        );
        assert_eq!(
            consensus(&[said("a", A), silent("b"), silent("c")]),
            AddressOutcome::Insufficient
        );
        assert!(matches!(
            consensus(&[said("a", A), said("b", A), said("c", B)]),
            AddressOutcome::Disagreed(_)
        ));
        assert!(
            matches!(
                consensus(&[said("a", A), silent("b"), said("c", B)]),
                AddressOutcome::Disagreed(_)
            ),
            "два разных ответа — расхождение, молчание третьего его не отменяет"
        );
    }

    /// Пример владельца: выбрано четыре, двое назвали один адрес, один — другой,
    /// один молчит — это расхождение, а не согласие двух из четырёх.
    #[test]
    fn four_selected_with_a_pair_a_dissenter_and_a_silent_one_disagree() {
        let outcome = consensus(&[
            said("geojs", A),
            said("myip", A),
            said("ifconfig", B),
            silent("whoami"),
        ]);
        assert_eq!(
            outcome,
            AddressOutcome::Disagreed(vec![
                AddressGroup {
                    address: A.to_string(),
                    services: vec!["geojs".to_string(), "myip".to_string()]
                },
                AddressGroup {
                    address: B.to_string(),
                    services: vec!["ifconfig".to_string()]
                },
            ])
        );
    }

    #[test]
    fn four_services_agree_when_nobody_dissents() {
        assert_eq!(
            consensus(&[said("a", A), said("b", A), silent("c"), silent("d")]),
            AddressOutcome::Agreed(A.to_string())
        );
    }

    #[test]
    fn groups_are_ordered_by_size_then_by_first_appearance() {
        let groups = group_by_address(&[
            said("first", B),
            said("second", A),
            said("third", A),
            said("fourth", "192.0.2.1"),
        ]);
        let order: Vec<&str> = groups.iter().map(|g| g.address.as_str()).collect();
        assert_eq!(order, vec![A, B, "192.0.2.1"]);
    }

    fn check_of(answers: Vec<ServiceAnswer>) -> AddressCheck {
        AddressCheck {
            answers,
            traces: Vec::new(),
            checked_at: SystemTime::UNIX_EPOCH,
        }
    }

    /// Единый текст журнала на обеих платформах: «имя — текст отказа» по каждому
    /// молчавшему, через `; `.
    #[test]
    fn the_summary_of_an_insufficient_check_names_every_silent_service_with_its_refusal() {
        let insufficient = check_of(vec![
            ServiceAnswer {
                name: "myip".to_string(),
                result: Err(AddressFailure::Http(401)),
            },
            silent("ifconfig"),
            said("geojs", A),
        ]);
        assert_eq!(insufficient.outcome(), AddressOutcome::Insufficient);
        assert_eq!(
            insufficient.summary(),
            "myip — Сервис отказал: 401; ifconfig — Сервис не ответил: таймаут запроса"
        );
    }

    #[test]
    fn the_summary_of_a_disagreement_and_of_an_agreement() {
        let disagreed = check_of(vec![said("geojs", A), said("myip", B)]);
        assert_eq!(
            disagreed.summary(),
            "Сервисы адреса разошлись: geojs — 203.0.113.28; myip — 198.51.100.7"
        );
        let agreed = check_of(vec![said("geojs", A)]);
        assert_eq!(agreed.summary(), "сервисы адреса назвали 203.0.113.28");
    }

    /// Сервисы согласились на A, ipinfo назвал B: группы — сервисы с A, затем
    /// `ipinfo` с B. Совпали или ipinfo молчит — расхождения нет.
    #[test]
    fn ipinfo_naming_another_address_than_the_agreed_one_is_a_group_of_its_own() {
        let agreed = check_of(vec![said("geojs", A), said("myip", A), silent("whoami")]);

        let groups = ipinfo_disagreement(&agreed, Some(B)).expect("расхождение");

        assert_eq!(
            groups,
            vec![
                AddressGroup {
                    address: A.to_string(),
                    services: vec!["geojs".to_string(), "myip".to_string()]
                },
                AddressGroup {
                    address: B.to_string(),
                    services: vec!["ipinfo".to_string()]
                },
            ]
        );
        assert_eq!(
            disagreement_text(&groups),
            "Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ipinfo — 198.51.100.7"
        );
        assert_eq!(ipinfo_disagreement(&agreed, Some(A)), None);
        assert_eq!(ipinfo_disagreement(&agreed, None), None);
    }

    /// Расходятся сами сервисы или согласия нет — это не про ipinfo.
    #[test]
    fn without_an_agreement_there_is_nothing_to_compare_ipinfo_with() {
        let disagreed = check_of(vec![said("geojs", A), said("myip", B)]);
        let insufficient = check_of(vec![said("geojs", A), silent("myip")]);

        assert_eq!(ipinfo_disagreement(&disagreed, Some(B)), None);
        assert_eq!(ipinfo_disagreement(&insufficient, Some(B)), None);
    }

    #[test]
    fn the_disagreement_reads_as_the_owner_worded_it() {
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
        assert_eq!(
            disagreement_text(&groups),
            "Сервисы адреса разошлись: geojs, myip — 203.0.113.28; ifconfig — 198.51.100.7"
        );
    }

    // --- проверка при добавлении ---

    #[test]
    fn a_service_naming_the_reference_address_is_saveable() {
        let verdict = test_verdict(&Ok(A.to_string()), Some(A));
        assert_eq!(
            verdict.text,
            "Адрес 203.0.113.28 совпадает с текущим адресом выхода"
        );
        assert!(verdict.saveable);
    }

    #[test]
    fn without_a_reference_there_is_nothing_to_compare_with_but_it_is_saveable() {
        let verdict = test_verdict(&Ok(A.to_string()), None);
        assert_eq!(
            verdict.text,
            "Адрес 203.0.113.28. Сравнить не с чем — адрес выхода ещё не проверен"
        );
        assert!(verdict.saveable);
    }

    #[test]
    fn a_service_naming_another_address_is_not_saveable() {
        let verdict = test_verdict(&Ok(B.to_string()), Some(A));
        assert_eq!(
            verdict.text,
            "Сервис назвал 198.51.100.7, текущий адрес выхода — 203.0.113.28. Провайдер \
             выпускает этот сервис другим выходом: с ним цели вставали бы на паузу при \
             исправном VPN"
        );
        assert!(!verdict.saveable);
    }

    #[test]
    fn failures_have_their_own_texts_and_are_not_saveable() {
        let cases = [
            (AddressFailure::Http(401), "Сервис отказал: 401"),
            (
                AddressFailure::Network("таймаут запроса".to_string()),
                "Сервис не ответил: таймаут запроса",
            ),
            (
                AddressFailure::MissingField("data.ip".to_string()),
                "В ответе нет поля data.ip",
            ),
            (
                AddressFailure::NotAnAddress,
                "Ответ не похож на адрес IPv4. Если сервис отвечает JSON, укажите поле \
                 с адресом",
            ),
            (
                AddressFailure::Ipv6,
                "Сервис вернул адрес IPv6, а охрана сравнивает адреса IPv4. У большинства \
                 сервисов есть отдельный адрес для IPv4 — обычно поддомен v4 или ipv4, \
                 или параметр в URL",
            ),
        ];
        for (failure, text) in cases {
            let verdict = test_verdict(&Err(failure), Some(A));
            assert_eq!(verdict.text, text);
            assert!(!verdict.saveable);
        }
    }

    #[test]
    fn the_consent_row_follows_the_number_of_active_services() {
        assert_eq!(consent_text(1), "нужен ответ единственного сервиса");
        assert_eq!(consent_text(2), "оба сервиса, один и тот же адрес");
        assert_eq!(
            consent_text(3),
            "два одинаковых ответа из 3, без расхождений"
        );
        assert_eq!(
            consent_text(5),
            "два одинаковых ответа из 5, без расхождений"
        );
    }

    // --- секреты и идентификаторы ---

    #[test]
    fn header_secrets_round_trip_as_the_shared_json() {
        let mut secrets = HeaderSecrets::default();
        secrets.set(
            "abc",
            BTreeMap::from([("Authorization".to_string(), "Bearer x".to_string())]),
        );
        let text = secrets.encode();
        assert_eq!(text, r#"{"abc":{"Authorization":"Bearer x"}}"#);
        assert_eq!(HeaderSecrets::decode(&text), secrets);
        assert_eq!(HeaderSecrets::decode("не json"), HeaderSecrets::default());
    }

    #[test]
    fn a_new_service_id_is_a_lowercase_uuid_and_differs_every_time() {
        let first = new_service_id();
        let second = new_service_id();
        assert_ne!(first, second);
        assert_eq!(first.len(), 36);
        assert_eq!(first, first.to_lowercase());
        assert_eq!(first.matches('-').count(), 4);
        assert_eq!(&first[14..15], "4");
    }

    #[test]
    fn the_builtin_service_is_geojs_ip_json() {
        let builtin = IpService::builtin();
        assert_eq!(builtin.id, "geojs");
        assert_eq!(builtin.url, "https://get.geojs.io/v1/ip.json");
        assert_eq!(builtin.field(), Some("ip"));
        assert!(builtin.enabled && builtin.builtin && builtin.headers.is_empty());
    }
}

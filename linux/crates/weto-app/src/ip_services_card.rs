//! Карточка «Сервисы адреса» окна настроек — порт `IPServicesCard` с macOS,
//! вариант А мокапа: форма добавления раскрывается в самой карточке.
//!
//! Список сервисов с тумблерами и корзиной, строка «Согласие», поле URL с кнопкой
//! «Проверить» и под ним — по мере ввода — поле JSON, заголовки, сырой ответ, вывод
//! и «Сохранить». Сохранить можно только годную проверку (`test_verdict`).
//!
//! Запрос блокирующий (`ureq`), поэтому идёт на пуле GIO, а ответ возвращается
//! в главный цикл: окно не замирает на пять секунд таймаута. Список и инварианты
//! (последний активный, встроенный, дубликат имени) живут в настройках — здесь
//! они только вызываются. Секретные значения уходят в `HeaderSecretStore`
//! и в настройки не попадают никогда.
//!
//! Обработчики держат карточку слабо: её виджеты держат обработчики, и сильная
//! ссылка замкнула бы цикл. Сильная одна — у такта окна, он и снимается вместе с ним.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use gtk4::prelude::*;
use gtk4::{ApplicationWindow, Box as GtkBox, Button, Entry, Label, Orientation, SizeGroup};

use weto_config::settings::{IpServiceError, Settings};
use weto_core::guard_machine::GuardPhase;
use weto_core::ip_service::{
    self, answer_from_reply, consent_text, AddressCheck, AddressFailure, IpService,
    IpServiceHeader, ServiceReply, TestVerdict, CONSENT_HINT, JSON_FIELD_HINT, LAST_ACTIVE_TEXT,
    SECRET_LOCK_HINT, URL_HINT,
};
use weto_ui::components::{self as ui, NoteTone};

use crate::lifecycle::window_tick;
use crate::state::AppState;

const URL_PLACEHOLDER: &str = "URL сервиса адреса";
const FIELD_PLACEHOLDER: &str = "data.ip";
const NAME_PLACEHOLDER: &str = "Название";
const TEST_TITLE: &str = "Проверить";
const REMOVE_TOOLTIP: &str = "Удалить сервис";
const HEADER_REMOVE_TOOLTIP: &str = "Удалить заголовок";
const HEADER_NAME_PLACEHOLDER: &str = "X-Api-Key";
const HEADER_VALUE_PLACEHOLDER: &str = "Значение";
const ADD_HEADER_TITLE: &str = "Добавить заголовок";

/// Ширина поля имени заголовка: имя короткое, а значение забирает остаток.
const HEADER_NAME_WIDTH: i32 = 110;

// --- что говорит строка списка --------------------------------------------

/// Последний ответ сервиса в строке справа.
#[derive(Debug, Clone, PartialEq, Eq)]
enum LastAnswer {
    Address {
        address: String,
        milliseconds: Option<u64>,
    },
    Silent,
}

/// Строка списка, какой её видит пользователь. Строки пересобираются только
/// на смену этого значения: тумблер, пересозданный посреди нажатия, нажатия
/// не получил бы, а такт идёт дважды в секунду.
#[derive(Debug, Clone, PartialEq, Eq)]
struct ServiceRow {
    id: String,
    name: String,
    description: String,
    last: Option<LastAnswer>,
    enabled: bool,
    /// Единственный активный: выключить нельзя.
    locked: bool,
    /// У встроенного корзины нет.
    removable: bool,
}

fn service_rows(settings: &Settings, check: Option<&AddressCheck>) -> Vec<ServiceRow> {
    let active = settings.ip_services.iter().filter(|s| s.enabled).count();
    settings
        .ip_services
        .iter()
        .map(|service| ServiceRow {
            id: service.id.clone(),
            name: service.name.clone(),
            description: describe(service),
            last: check.and_then(|check| last_answer(check, &service.name)),
            enabled: service.enabled,
            locked: service.enabled && active == 1,
            removable: !service.builtin,
        })
        .collect()
}

/// `JSON, поле ip: <url>` или `текст: <url>`, плюс число заголовков.
fn describe(service: &IpService) -> String {
    let mut text = match service.field() {
        Some(field) => format!("JSON, поле {field}: {}", service.url),
        None => format!("текст: {}", service.url),
    };
    if !service.headers.is_empty() {
        text.push_str(&format!(" · заголовков: {}", service.headers.len()));
    }
    text
}

/// Что сервис ответил в последней проверке адреса. Сервиса там не было
/// (выключен, добавлен позже) — сказать нечего.
fn last_answer(check: &AddressCheck, name: &str) -> Option<LastAnswer> {
    let answer = check.answers.iter().find(|answer| answer.name == name)?;
    Some(match &answer.result {
        Ok(address) => LastAnswer::Address {
            address: address.clone(),
            milliseconds: check
                .traces
                .iter()
                .find(|trace| trace.service == name)
                .and_then(|trace| trace.duration_milliseconds),
        },
        Err(_) => LastAnswer::Silent,
    })
}

/// Опорный адрес проверки — адрес текущего проверенного чтения охраны.
/// Чтения нет — сравнивать не с чем.
fn reference_address(phase: &GuardPhase) -> Option<String> {
    phase.reading().map(|reading| reading.ip.clone())
}

/// Название по умолчанию из адреса: второй справа слог хоста
/// (`api.myip.example` → `myip`). Адрес по IP называется собой.
fn default_name(url: &str) -> String {
    let url = url.trim();
    let rest = url.split_once("://").map_or(url, |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit('@').next().unwrap_or("");
    let host = host.split(':').next().unwrap_or("");
    let labels: Vec<&str> = host.split('.').filter(|label| !label.is_empty()).collect();
    if labels
        .iter()
        .all(|label| label.chars().all(|c| c.is_ascii_digit()))
    {
        return host.to_string();
    }
    match labels.len() {
        0 => String::new(),
        1 => labels[0].to_string(),
        n => labels[n - 2].to_string(),
    }
}

/// Цвет вывода: зелёный — адрес сошёлся с выходом; янтарный — адрес годный,
/// но сравнить не с чем, и IPv6 (повод поискать адрес IPv4); красный — всё остальное.
fn tone_of(
    result: &Result<String, AddressFailure>,
    verdict: &TestVerdict,
    reference: Option<&str>,
) -> NoteTone {
    match result {
        Ok(_) if verdict.saveable && reference.is_some() => NoteTone::Ok,
        Ok(_) if verdict.saveable => NoteTone::Warn,
        Err(AddressFailure::Ipv6) => NoteTone::Warn,
        _ => NoteTone::Bad,
    }
}

/// `200 · 184 мс`, а когда ответа нет — `нет ответа · 5000 мс`.
fn reply_meta(reply: &ServiceReply) -> String {
    match reply.status {
        Some(code) => format!("{code} · {} мс", reply.milliseconds),
        None => format!("нет ответа · {} мс", reply.milliseconds),
    }
}

// --- форма -----------------------------------------------------------------

/// Строка заголовка в форме.
struct HeaderRow {
    row: GtkBox,
    name: Entry,
    value: Entry,
    secret: gtk4::ToggleButton,
}

/// Проверенное: ровно то, что будет сохранено, и то, что показано.
#[derive(Clone)]
struct Tested {
    service: IpService,
    /// Значения секретных заголовков по имени.
    secrets: BTreeMap<String, String>,
    verdict: TestVerdict,
}

struct Card {
    state: Arc<AppState>,

    list: GtkBox,
    shown_rows: RefCell<Option<Vec<ServiceRow>>>,
    consent: Label,

    url: Entry,
    test: Button,
    form: GtkBox,
    field: Entry,
    headers_box: GtkBox,
    headers: RefCell<Vec<HeaderRow>>,
    labels: SizeGroup,
    result: GtkBox,
    save_row: GtkBox,
    name: Entry,
    save: Button,
    error_row: GtkBox,
    error: Label,

    /// Запрос идёт: повторные нажатия «Проверить» игнорируются.
    busy: Cell<bool>,
    /// Растёт с каждой правкой формы: ответ на прежнюю правку не показывается.
    generation: Cell<u64>,
    tested: RefCell<Option<Tested>>,
}

pub fn card(window: &ApplicationWindow, state: Arc<AppState>) -> GtkBox {
    let holder = ui::card("Сервисы адреса");

    let list = GtkBox::new(Orientation::Vertical, 0);
    holder.append(&list);

    // «Согласие»: правило зависит от числа активных сервисов.
    let consent_row = ui::row(false);
    let consent_label = GtkBox::new(Orientation::Horizontal, ui::SPACE2);
    consent_label.append(&ui::label("Согласие"));
    consent_label.append(&ui::hint(CONSENT_HINT));
    consent_row.append(&consent_label);
    consent_row.append(&ui::spacer());
    let consent = ui::value("");
    consent_row.append(&consent);
    holder.append(&consent_row);

    // Строка добавления — как у целей и списков: поле и кнопка.
    let add_row = ui::row(false);
    let url = ui::entry(URL_PLACEHOLDER);
    ui::entry_hint(&url, URL_HINT);
    let test = ui::primary_button(TEST_TITLE);
    test.set_sensitive(false);
    add_row.append(&url);
    add_row.append(&test);
    holder.append(&add_row);

    // Форма раскрывается, как только в поле есть адрес.
    let form = GtkBox::new(Orientation::Vertical, 0);
    form.set_visible(false);
    holder.append(&form);

    let labels = SizeGroup::new(gtk4::SizeGroupMode::Horizontal);

    let field_row = ui::row(true);
    let field_label = GtkBox::new(Orientation::Horizontal, ui::SPACE2);
    field_label.append(&ui::label("Поле JSON"));
    field_label.append(&ui::hint(JSON_FIELD_HINT));
    field_label.set_margin_end(ui::SPACE5 - ui::SPACE3);
    labels.add_widget(&field_label);
    field_row.append(&field_label);
    let field = ui::entry(FIELD_PLACEHOLDER);
    field_row.append(&field);
    form.append(&field_row);

    let headers_box = GtkBox::new(Orientation::Vertical, 0);
    form.append(&headers_box);

    let link_row = ui::row(true);
    let add_header = ui::text_link_button(ADD_HEADER_TITLE);
    link_row.append(&add_header);
    form.append(&link_row);

    let result = GtkBox::new(Orientation::Vertical, 0);
    form.append(&result);

    let save_row = ui::row(true);
    let name = ui::entry(NAME_PLACEHOLDER);
    let cancel = ui::muted_button("Отменить");
    let save = ui::primary_button("Сохранить");
    save.set_sensitive(false);
    save_row.append(&name);
    save_row.append(&cancel);
    save_row.append(&save);
    save_row.set_visible(false);
    form.append(&save_row);

    let (error_row, error) = ui::error_row();
    holder.append(&error_row);

    let card = Rc::new(Card {
        state,
        list,
        shown_rows: RefCell::new(None),
        consent,
        url: url.clone(),
        test: test.clone(),
        form,
        field: field.clone(),
        headers_box,
        headers: RefCell::new(Vec::new()),
        labels,
        result,
        save_row,
        name,
        save: save.clone(),
        error_row,
        error,
        busy: Cell::new(false),
        generation: Cell::new(0),
        tested: RefCell::new(None),
    });
    card.redraw();

    connect(&url, &card, |card| {
        card.sync_form();
        card.invalidate();
    });
    connect(&field, &card, Card::invalidate);

    {
        let weak = Rc::downgrade(&card);
        test.connect_clicked(move |_| {
            if let Some(card) = weak.upgrade() {
                card.start_check();
            }
        });
    }
    {
        let weak = Rc::downgrade(&card);
        url.connect_activate(move |_| {
            if let Some(card) = weak.upgrade() {
                card.start_check();
            }
        });
    }
    {
        let weak = Rc::downgrade(&card);
        add_header.connect_clicked(move |_| {
            if let Some(card) = weak.upgrade() {
                card.add_header_row();
            }
        });
    }
    {
        let weak = Rc::downgrade(&card);
        cancel.connect_clicked(move |_| {
            if let Some(card) = weak.upgrade() {
                card.reset_form();
            }
        });
    }
    {
        let weak = Rc::downgrade(&card);
        save.connect_clicked(move |_| {
            if let Some(card) = weak.upgrade() {
                card.save();
            }
        });
    }

    // Последние ответы меняются сами по себе: проверка идёт раз в пять секунд.
    window_tick(window, Duration::from_millis(500), move || {
        card.redraw();
        gtk4::glib::ControlFlow::Continue
    });

    holder
}

/// Подписывает на изменение поля действие карточки; карточка — слабо.
fn connect(entry: &Entry, card: &Rc<Card>, action: impl Fn(&Card) + 'static) {
    let weak = Rc::downgrade(card);
    entry.connect_changed(move |_| {
        if let Some(card) = weak.upgrade() {
            action(&card);
        }
    });
}

impl Card {
    // --- список ---

    fn redraw(self: &Rc<Self>) {
        let settings = self.state.settings.current();
        let snapshot = self.state.snapshot();
        self.consent
            .set_text(&consent_text(settings.active_ip_services().len()));

        let rows = service_rows(&settings, snapshot.address_check.as_ref());
        if self.shown_rows.borrow().as_ref() == Some(&rows) {
            return;
        }
        clear(&self.list);
        for (index, row) in rows.iter().enumerate() {
            self.list.append(&self.service_row(row, index == 0));
        }
        *self.shown_rows.borrow_mut() = Some(rows);
    }

    fn service_row(self: &Rc<Self>, view: &ServiceRow, first: bool) -> GtkBox {
        let row = ui::row(first);

        let text = GtkBox::new(Orientation::Vertical, 2);
        text.set_hexpand(true);
        text.append(&ui::label(&view.name));
        let description = ui::caption(&view.description);
        description.set_selectable(true);
        description.set_wrap(true);
        description.set_wrap_mode(gtk4::pango::WrapMode::WordChar);
        description.set_xalign(0.0);
        text.append(&description);
        row.append(&text);

        let last = GtkBox::new(Orientation::Vertical, 2);
        last.set_valign(gtk4::Align::Center);
        last.set_size_request(96, -1);
        match &view.last {
            Some(LastAnswer::Address {
                address,
                milliseconds,
            }) => {
                last.append(&ui::data_value(address));
                if let Some(milliseconds) = milliseconds {
                    let time = ui::caption(&format!("{milliseconds} мс"));
                    time.set_halign(gtk4::Align::End);
                    last.append(&time);
                }
            }
            Some(LastAnswer::Silent) => last.append(&ui::warn_data_value("нет ответа")),
            None => {}
        }
        row.append(&last);

        let switch = ui::toggle();
        switch.set_active(view.enabled);
        switch.update_property(&[gtk4::accessible::Property::Label(&format!(
            "Использовать {}",
            view.name
        ))]);
        if view.locked {
            // Выключить последний активный нельзя: тумблер стоит, а причина — в подсказке.
            switch.set_sensitive(false);
            switch.set_tooltip_text(Some(LAST_ACTIVE_TEXT));
        }
        {
            let weak = Rc::downgrade(self);
            let id = view.id.clone();
            switch.connect_state_set(move |_, value| {
                if let Some(card) = weak.upgrade() {
                    card.set_enabled(&id, value);
                }
                gtk4::glib::Propagation::Proceed
            });
        }
        row.append(&switch);

        if view.removable {
            let remove = ui::icon_button("user-trash-symbolic");
            remove.set_tooltip_text(Some(REMOVE_TOOLTIP));
            let weak = Rc::downgrade(self);
            let id = view.id.clone();
            remove.connect_clicked(move |_| {
                if let Some(card) = weak.upgrade() {
                    card.remove(&id);
                }
            });
            row.append(&remove);
        } else {
            row.append(&ui::icon_button_gap());
        }
        row
    }

    /// Список сервисов цели не трогает и вердикт не обесценивает, как правка
    /// таймаута: правка идёт мимо ревизии.
    fn set_enabled(self: &Rc<Self>, id: &str, enabled: bool) {
        self.state.settings.edit_untracked(|settings| {
            // Отказ (последний активный) здесь недостижим: тумблер у него заблокирован.
            // Строка, пересобранная ниже из настроек, вернёт всё как было.
            let _ = settings.set_ip_service_enabled(id, enabled);
        });
        self.redraw_later();
    }

    fn remove(self: &Rc<Self>, id: &str) {
        let mut removed = None;
        self.state
            .settings
            .edit_untracked(|settings| removed = settings.remove_ip_service(id).ok());
        if let Some(removed) = removed {
            if removed.headers.iter().any(|header| header.secret) {
                if let Err(error) = self.state.header_secrets().forget(&removed.id) {
                    self.show_error(&format!("Секреты сервиса не стёрлись: {error}"));
                }
            }
        }
        self.redraw_later();
    }

    /// Строки пересобираются не из обработчика собственного виджета: тумблер,
    /// уничтоженный посреди сигнала, — это ожидание беды.
    fn redraw_later(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        gtk4::glib::idle_add_local_once(move || {
            if let Some(card) = weak.upgrade() {
                card.redraw();
            }
        });
    }

    // --- форма ---

    fn sync_form(&self) {
        let has_url = !self.url.text().trim().is_empty();
        self.form.set_visible(has_url);
        self.test.set_sensitive(has_url && !self.busy.get());
    }

    /// Любая правка проверяемого сбрасывает результат: сохраняться должно
    /// ровно то, что проверено. Летящий ответ на прежнюю правку отбрасывается.
    fn invalidate(&self) {
        self.generation.set(self.generation.get() + 1);
        *self.tested.borrow_mut() = None;
        clear(&self.result);
        self.save_row.set_visible(false);
        self.save.set_sensitive(false);
        self.hide_error();
        self.set_busy(false);
    }

    fn set_busy(&self, busy: bool) {
        self.busy.set(busy);
        if busy {
            let content = GtkBox::new(Orientation::Horizontal, ui::SPACE2);
            let spinner = gtk4::Spinner::new();
            spinner.set_spinning(true);
            content.append(&spinner);
            content.append(&Label::new(Some(TEST_TITLE)));
            self.test.set_child(Some(&content));
            self.test.set_sensitive(false);
        } else {
            self.test.set_label(TEST_TITLE);
            self.test.set_sensitive(!self.url.text().trim().is_empty());
        }
    }

    fn add_header_row(self: &Rc<Self>) {
        let row = ui::row(true);
        let label = GtkBox::new(Orientation::Horizontal, ui::SPACE2);
        label.append(&ui::label("Заголовок"));
        label.set_margin_end(ui::SPACE5 - ui::SPACE3);
        self.labels.add_widget(&label);
        row.append(&label);

        let name = ui::entry(HEADER_NAME_PLACEHOLDER);
        // Желаемая ширина поля ввода — около 20 знаков, и два таких поля в одной
        // строке делили бы остаток поровну, отнимая у значения место, которого
        // и так мало. Поэтому желание сведено к минимуму: имени — своя ширина,
        // значению — остаток строки.
        name.set_hexpand(false);
        name.set_width_chars(1);
        name.set_max_width_chars(1);
        name.set_size_request(HEADER_NAME_WIDTH, -1);
        let value = ui::entry(HEADER_VALUE_PLACEHOLDER);
        value.set_width_chars(1);
        value.set_max_width_chars(1);
        let secret = ui::icon_toggle("changes-allow-symbolic");
        secret.set_tooltip_text(Some(SECRET_LOCK_HINT));
        secret.update_property(&[gtk4::accessible::Property::Label(SECRET_LOCK_HINT)]);
        let remove = ui::icon_button("user-trash-symbolic");
        remove.set_tooltip_text(Some(HEADER_REMOVE_TOOLTIP));
        row.append(&name);
        row.append(&value);
        row.append(&secret);
        row.append(&remove);
        self.headers_box.append(&row);

        connect(&name, self, Card::invalidate);
        connect(&value, self, Card::invalidate);
        {
            // Секретное значение скрыто, как пароль; замок — признак, а не действие.
            let weak = Rc::downgrade(self);
            let value = value.downgrade();
            secret.connect_toggled(move |lock| {
                if let Some(value) = value.upgrade() {
                    value.set_visibility(!lock.is_active());
                }
                lock.set_icon_name(if lock.is_active() {
                    "changes-prevent-symbolic"
                } else {
                    "changes-allow-symbolic"
                });
                if let Some(card) = weak.upgrade() {
                    card.invalidate();
                }
            });
        }
        {
            let weak = Rc::downgrade(self);
            let row = row.downgrade();
            remove.connect_clicked(move |_| {
                let (Some(card), Some(row)) = (weak.upgrade(), row.upgrade()) else {
                    return;
                };
                card.headers.borrow_mut().retain(|header| header.row != row);
                card.labels
                    .remove_widget(&row.first_child().expect("в строке заголовка есть подпись"));
                card.headers_box.remove(&row);
                card.invalidate();
            });
        }

        self.headers.borrow_mut().push(HeaderRow {
            row,
            name,
            value,
            secret,
        });
        self.invalidate();
    }

    /// Сервис и секреты из формы. Имя — из поля, а пока его нет — из адреса:
    /// проверке имя не нужно, а сохранению пригодится.
    fn candidate(&self) -> (IpService, BTreeMap<String, String>) {
        let url = self.url.text().trim().to_string();
        let field = self.field.text().trim().to_string();

        let mut headers = Vec::new();
        let mut secrets = BTreeMap::new();
        for header in self.headers.borrow().iter() {
            let name = header.name.text().trim().to_string();
            if name.is_empty() {
                continue;
            }
            let value = header.value.text().to_string();
            if header.secret.is_active() {
                if !value.is_empty() {
                    secrets.insert(name.clone(), value);
                }
                headers.push(IpServiceHeader {
                    name,
                    value: None,
                    secret: true,
                });
            } else {
                headers.push(IpServiceHeader {
                    name,
                    value: Some(value),
                    secret: false,
                });
            }
        }

        let typed = self.name.text().trim().to_string();
        let service = IpService {
            id: String::new(),
            name: if typed.is_empty() {
                default_name(&url)
            } else {
                typed
            },
            url,
            json_field: (!field.is_empty()).then_some(field),
            headers,
            enabled: true,
            builtin: false,
        };
        (service, secrets)
    }

    fn start_check(self: &Rc<Self>) {
        if self.busy.get() || self.url.text().trim().is_empty() {
            return;
        }
        let (service, secrets) = self.candidate();

        // Адрес без схемы — отказ до запроса: сеть ради заведомого отказа не нужна.
        // Разбор и сам отказ живут в настройках, здесь он только показывается.
        let probe = IpService {
            name: "проверка".to_string(),
            ..service.clone()
        };
        if let Err(error @ IpServiceError::InvalidUrl) = Settings::default().add_ip_service(probe) {
            self.show_error(&error.to_string());
            return;
        }

        self.hide_error();
        clear(&self.result);
        self.save_row.set_visible(false);
        self.set_busy(true);
        let generation = self.generation.get();

        let checker = self.state.ip_checker();
        let reference = reference_address(&self.state.snapshot().phase);
        let weak = Rc::downgrade(self);
        gtk4::glib::spawn_future_local(async move {
            let request = (service.clone(), secrets.clone());
            let reply = gtk4::gio::spawn_blocking(move || {
                let (service, secrets) = request;
                checker.fetch(&service, Some(&secrets))
            })
            .await;
            let Some(card) = weak.upgrade() else { return };
            if card.generation.get() != generation {
                return;
            }
            card.set_busy(false);
            match reply {
                Ok(reply) => card.show_result(service, secrets, reply, reference.as_deref()),
                Err(_) => card.show_error("Проверка прервалась"),
            }
        });
    }

    fn show_result(
        &self,
        service: IpService,
        secrets: BTreeMap<String, String>,
        reply: ServiceReply,
        reference: Option<&str>,
    ) {
        let answer = answer_from_reply(service.field(), &reply);
        let verdict = ip_service::test_verdict(&answer, reference);
        let tone = tone_of(&answer, &verdict, reference);

        clear(&self.result);

        let meta_row = ui::row(true);
        meta_row.append(&ui::label("Ответ"));
        meta_row.append(&ui::spacer());
        meta_row.append(&ui::caption(&reply_meta(&reply)));
        self.result.append(&meta_row);

        if let Some(body) = reply.body.as_deref().filter(|body| !body.trim().is_empty()) {
            let block = ui::response_block(body, answer.as_deref().ok());
            block.set_margin_top(ui::SPACE1);
            self.result.append(&block);
        }

        let note_row = ui::row(true);
        note_row.append(&ui::note(&verdict.text, tone));
        self.result.append(&note_row);

        if self.name.text().trim().is_empty() {
            self.name.set_text(&default_name(&service.url));
        }
        self.save.set_sensitive(verdict.saveable);
        self.save_row.set_visible(true);
        *self.tested.borrow_mut() = Some(Tested {
            service,
            secrets,
            verdict,
        });
    }

    fn save(self: &Rc<Self>) {
        let Some(tested) = self.tested.borrow().clone() else {
            return;
        };
        if !tested.verdict.saveable {
            return;
        }
        let mut service = tested.service;
        service.name = self.name.text().trim().to_string();

        let mut outcome = Err(IpServiceError::Unknown);
        self.state
            .settings
            .edit_untracked(|settings| outcome = settings.add_ip_service(service));
        let id = match outcome {
            Ok(id) => id,
            Err(error) => {
                self.show_error(&error.to_string());
                return;
            }
        };

        if !tested.secrets.is_empty() {
            if let Err(error) = self.state.header_secrets().put(&id, tested.secrets) {
                // Сервис без своих секретов отвечал бы отказом на каждой проверке.
                self.state.settings.edit_untracked(|settings| {
                    let _ = settings.remove_ip_service(&id);
                });
                self.show_error(&format!("Секреты не сохранились: {error}"));
                return;
            }
        }
        self.reset_form();
        self.redraw();
    }

    /// «Отменить» и успешное сохранение: форма как новая.
    fn reset_form(&self) {
        for header in self.headers.borrow().iter() {
            self.labels.remove_widget(
                &header
                    .row
                    .first_child()
                    .expect("в строке заголовка есть подпись"),
            );
            self.headers_box.remove(&header.row);
        }
        self.headers.borrow_mut().clear();
        self.field.set_text("");
        self.name.set_text("");
        self.url.set_text("");
        self.invalidate();
        self.sync_form();
    }

    fn show_error(&self, text: &str) {
        ui::set_error(&self.error, Some(text));
    }

    fn hide_error(&self) {
        ui::set_error(&self.error, None);
        self.error_row.set_visible(false);
    }
}

fn clear(container: &GtkBox) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::SystemTime;
    use weto_core::diagnostics::GeoServiceTrace;
    use weto_core::ip_service::ServiceAnswer;

    const A: &str = "203.0.113.28";

    fn service(name: &str, url: &str, field: Option<&str>, enabled: bool) -> IpService {
        IpService {
            id: format!("id-{name}"),
            name: name.to_string(),
            url: url.to_string(),
            json_field: field.map(str::to_string),
            headers: Vec::new(),
            enabled,
            builtin: false,
        }
    }

    fn trace(name: &str, milliseconds: u64) -> GeoServiceTrace {
        ip_service::trace_of(
            &service(name, "https://x.example", None, true),
            &ServiceReply {
                status: Some(200),
                milliseconds,
                body: Some(A.to_string()),
                failure: None,
            },
        )
    }

    fn check(answers: Vec<(&str, Result<&str, ()>)>) -> AddressCheck {
        AddressCheck {
            traces: answers.iter().map(|(name, _)| trace(name, 142)).collect(),
            answers: answers
                .into_iter()
                .map(|(name, result)| ServiceAnswer {
                    name: name.to_string(),
                    result: result
                        .map(str::to_string)
                        .map_err(|_| AddressFailure::Network("таймаут запроса".to_string())),
                })
                .collect(),
            checked_at: SystemTime::UNIX_EPOCH,
        }
    }

    #[test]
    fn the_caption_says_how_the_answer_is_read_and_how_many_headers_go_with_it() {
        let json = service("myip", "https://api.myip.example/v4", Some("data.ip"), true);
        assert_eq!(
            describe(&json),
            "JSON, поле data.ip: https://api.myip.example/v4"
        );

        let mut text = service("ifconfig", "https://v4.ifconfig.example/ip", None, true);
        assert_eq!(describe(&text), "текст: https://v4.ifconfig.example/ip");
        text.headers.push(IpServiceHeader {
            name: "X-Api-Key".to_string(),
            value: None,
            secret: true,
        });
        assert_eq!(
            describe(&text),
            "текст: https://v4.ifconfig.example/ip · заголовков: 1"
        );

        let blank = service("x", "https://x.example", Some("  "), true);
        assert_eq!(describe(&blank), "текст: https://x.example");
    }

    #[test]
    fn rows_carry_the_last_answer_the_lock_and_the_trash() {
        let mut settings = Settings::default();
        settings
            .add_ip_service(service("myip", "https://a.example", Some("ip"), true))
            .unwrap();
        settings
            .add_ip_service(service("whoami", "https://b.example", None, false))
            .unwrap();
        let last = check(vec![("geojs", Ok(A)), ("myip", Err(()))]);

        let rows = service_rows(&settings, Some(&last));
        assert_eq!(rows.len(), 3);

        assert_eq!(rows[0].name, "geojs");
        assert_eq!(
            rows[0].last,
            Some(LastAnswer::Address {
                address: A.to_string(),
                milliseconds: Some(142)
            })
        );
        assert!(!rows[0].removable, "у встроенного корзины нет");
        assert!(!rows[0].locked, "активных двое");

        assert_eq!(rows[1].last, Some(LastAnswer::Silent));
        assert!(rows[1].removable);

        assert_eq!(rows[2].last, None, "выключенного в проверке не было");
        assert!(!rows[2].enabled);
    }

    #[test]
    fn the_only_active_service_is_locked() {
        let settings = Settings::default();
        let rows = service_rows(&settings, None);
        assert_eq!(rows.len(), 1);
        assert!(rows[0].enabled && rows[0].locked);
        assert_eq!(rows[0].last, None, "проверки ещё не было");

        // Выключенный не заперт: включить можно всегда.
        let mut two = Settings::default();
        two.add_ip_service(service("myip", "https://a.example", None, true))
            .unwrap();
        two.set_ip_service_enabled("myip", true).unwrap();
        two.set_ip_service_enabled("geojs", false).unwrap();
        let rows = service_rows(&two, None);
        assert!(!rows[0].enabled && !rows[0].locked);
        assert!(rows[1].enabled && rows[1].locked);
    }

    #[test]
    fn the_default_name_is_the_second_label_of_the_host() {
        assert_eq!(
            default_name("https://api.myip.example/v4?format=json"),
            "myip"
        );
        assert_eq!(default_name("https://v4.ifconfig.example/ip"), "ifconfig");
        assert_eq!(default_name("https://whoami.example/raw"), "whoami");
        assert_eq!(default_name("http://user:pass@host.example:8080/x"), "host");
        assert_eq!(default_name("https://localhost/x"), "localhost");
        assert_eq!(default_name("http://203.0.113.5/ip"), "203.0.113.5");
        assert_eq!(default_name("  "), "");
    }

    #[test]
    fn the_note_is_green_only_for_a_verified_address() {
        let ok: Result<String, AddressFailure> = Ok(A.to_string());
        let matched = ip_service::test_verdict(&ok, Some(A));
        assert_eq!(tone_of(&ok, &matched, Some(A)), NoteTone::Ok);

        let alone = ip_service::test_verdict(&ok, None);
        assert_eq!(
            tone_of(&ok, &alone, None),
            NoteTone::Warn,
            "сравнить не с чем — янтарный, но сохранить можно"
        );

        let other = ip_service::test_verdict(&ok, Some("198.51.100.7"));
        assert_eq!(tone_of(&ok, &other, Some("198.51.100.7")), NoteTone::Bad);

        let v6: Result<String, AddressFailure> = Err(AddressFailure::Ipv6);
        let verdict = ip_service::test_verdict(&v6, Some(A));
        assert_eq!(tone_of(&v6, &verdict, Some(A)), NoteTone::Warn);

        let refused: Result<String, AddressFailure> = Err(AddressFailure::Http(401));
        let verdict = ip_service::test_verdict(&refused, Some(A));
        assert_eq!(tone_of(&refused, &verdict, Some(A)), NoteTone::Bad);
    }

    #[test]
    fn the_response_meta_says_the_code_or_that_nobody_answered() {
        let answered = ServiceReply {
            status: Some(200),
            milliseconds: 184,
            body: None,
            failure: None,
        };
        assert_eq!(reply_meta(&answered), "200 · 184 мс");
        let silent = ServiceReply {
            status: None,
            milliseconds: 5000,
            body: None,
            failure: Some("таймаут запроса".to_string()),
        };
        assert_eq!(reply_meta(&silent), "нет ответа · 5000 мс");
    }
}

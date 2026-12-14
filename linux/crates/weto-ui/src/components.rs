//! Компоненты дизайн-системы.
//!
//! Сырых значений здесь нет: отступы и радиусы приходят из CSS, а размеры,
//! которые GTK умеет задавать только кодом, берутся из общих токенов.
//!
//! Компоненты не знают о состоянии приложения — то же правило, что у `WetoDesign`
//! на macOS. Им передают данные, они возвращают виджет.

use std::time::SystemTime;

use gtk4::prelude::*;
use gtk4::{
    Align, Box as GtkBox, Button, DropDown, Entry, Label, Orientation, Switch, ToggleButton,
};

use crate::theme::shield_class;
use weto_core::presentation::GuardStatusColor;

/// Шаг сетки — 3 pt. Значения совпадают с токенами `space*`; в CSS они тоже
/// есть, но зазоры между детьми GTK задаёт только кодом.
pub const SPACE1: i32 = 3;
pub const SPACE2: i32 = 6;
pub const SPACE3: i32 = 9;
pub const SPACE4: i32 = 12;
pub const SPACE5: i32 = 18;

pub const POPUP_WIDTH: i32 = 480;
pub const WINDOW_WIDTH: i32 = 500;
pub const WINDOW_HEIGHT: i32 = 640;

/// Карточка с обязательным капсом: карточка без заголовка каноном не предусмотрена.
pub fn card(title: &str) -> GtkBox {
    let card = GtkBox::new(Orientation::Vertical, 0);
    card.add_css_class("weto-card");

    let caps = Label::new(Some(&title.to_uppercase()));
    caps.add_css_class("weto-caps");
    caps.set_halign(Align::Start);
    card.append(&caps);

    card
}

/// Строка карточки. `first` убирает верхнюю линию: разделитель стоит между
/// строками, а не над первой.
pub fn row(first: bool) -> GtkBox {
    let row = GtkBox::new(Orientation::Horizontal, SPACE3);
    row.add_css_class("weto-row");
    if !first {
        row.add_css_class("divided");
    }
    row
}

/// Ставит или снимает линию над строкой, не пересобирая её. Строка ввода
/// под списком живёт дольше самого списка: тот перерисовывается, а линия
/// над вводом зависит от того, есть ли над ним записи.
pub fn set_divided(row: &GtkBox, divided: bool) {
    if divided {
        row.add_css_class("divided");
    } else {
        row.remove_css_class("divided");
    }
}

/// Нужна ли линия над строкой ввода под списком из `entries` записей.
///
/// Пустой список показывает одну строку-заглушку, и линия под ней отделяла бы
/// ввод от пустоты: на macOS (`TargetsCard`, `GeoListCard`) её там нет.
pub fn input_row_divided(entries: usize) -> bool {
    entries > 0
}

/// Подпись отказа внутри строки — порт `WetoRow { Text(error) }` с macOS:
/// паддинг строки, без линии, капшен цветом `red`. Строка скрыта, пока
/// показывать нечего; показывают и прячут именно её, а не подпись, иначе
/// пустая строка держала бы паддинг.
pub fn error_row() -> (GtkBox, Label) {
    let row = row(true);
    let error = Label::new(None);
    // Один класс, а не `weto-caption` вместе с `weto-error`: из двух равных
    // по силе селекторов цвет выбирал порядок правил, и отказ выходил блёклым.
    error.add_css_class("weto-error");
    error.set_halign(Align::Start);
    error.set_hexpand(true);
    error.set_xalign(0.0);
    error.set_wrap(true);
    row.append(&error);
    row.set_visible(false);
    (row, error)
}

/// Показывает отказ в строке `error_row` или прячет строку, когда отказа
/// больше нет. Прячется строка целиком: пустая подпись в видимой строке
/// держала бы паддинг.
pub fn set_error(error: &Label, text: Option<&str>) {
    if let Some(text) = text {
        error.set_text(text);
    }
    match error.parent() {
        Some(row) => row.set_visible(text.is_some()),
        None => error.set_visible(text.is_some()),
    }
}

pub fn label(text: &str) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-label");
    label.set_halign(Align::Start);
    label
}

pub fn value(text: &str) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-value");
    label.set_halign(Align::End);
    label
}

/// Значение цветом `ink` — имя выбранного VPN-приложения: это выбор
/// пользователя, а не показание.
pub fn ink_value(text: &str) -> Label {
    let label = value(text);
    label.add_css_class("ink");
    label
}

/// Значение цветом `faint` — «не выбрано»: значения нет, и ярче подсказки
/// оно стоять не должно.
pub fn faint_value(text: &str) -> Label {
    let label = value(text);
    label.add_css_class("faint");
    label
}

/// Число шрифтом данных — табличные цифры, `dim`: так на macOS стоит счётчик
/// процессов цели (`WetoTokens.data`), и разряды не пляшут при смене числа.
pub fn data_value(text: &str) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-data-value");
    label.set_halign(Align::End);
    label
}

pub fn caption(text: &str) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-caption");
    label.set_halign(Align::Start);
    label
}

/// Строка данных: ключ слева, значение справа.
///
/// Недоступное значение — короткое тире, неизвестный адрес — «неизвестен».
/// Пустых мест и прочерков другого вида в каноне нет.
///
/// Показания выделяются мышью, как `.textSelection(.enabled)` на macOS: адрес
/// и ответ сервиса копируют в обращение к провайдеру.
pub fn data_row(key: &str, text: Option<&str>) -> GtkBox {
    let row = GtkBox::new(Orientation::Horizontal, SPACE2);

    // Пустой ключ — продолжение предыдущей строки (адреса при расхождении
    // сервисов): без ключа и без двоеточия.
    if !key.is_empty() {
        let key_label = Label::new(Some(&format!("{key}:")));
        key_label.add_css_class("weto-data-key");
        key_label.set_halign(Align::Start);
        key_label.set_selectable(true);
        row.append(&key_label);
    }

    let value_label = Label::new(Some(text.unwrap_or("—")));
    value_label.add_css_class("weto-data-value");
    value_label.set_halign(Align::Start);
    value_label.set_selectable(true);
    row.append(&value_label);
    row
}

/// Значение шрифтом данных цветом `amber` — «нет ответа» у сервиса адреса:
/// не отказ и не успех, а то, на что стоит взглянуть.
pub fn warn_data_value(text: &str) -> Label {
    let label = data_value(text);
    label.add_css_class("warn");
    label
}

/// Вывод проверки: цвет несёт тон, но не один — рядом всегда текст.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoteTone {
    Ok,
    Warn,
    Bad,
}

/// Строка вывода под ответом сервиса: размер капшена, вес подписи, цвет по тону.
pub fn note(text: &str, tone: NoteTone) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-note");
    label.add_css_class(match tone {
        NoteTone::Ok => "ok",
        NoteTone::Warn => "warn",
        NoteTone::Bad => "bad",
    });
    label.set_halign(Align::Start);
    label.set_hexpand(true);
    label.set_xalign(0.0);
    label.set_wrap(true);
    label.set_wrap_mode(gtk4::pango::WrapMode::WordChar);
    label.set_selectable(true);
    label
}

/// Сырой ответ сервиса: моноширинный блок на подложке `sunk`, не выше ~120 px,
/// дальше прокрутка. Найденный адрес выделен: фон `violet` с прозрачностью, цвет `ink`.
///
/// Выделение — разметка Pango, а у неё цветов из CSS нет. Берём их у двух невидимых
/// зондов внутри блока (`weto-response-ink`, `weto-response-mark`), чтобы значения
/// остались в таблице стилей, а не в коде. Разметка ставится, когда блок получил
/// стили, — то есть при показе, и тема, выбранная к этому моменту, и есть тема
/// выделения.
pub fn response_block(body: &str, highlight: Option<&str>) -> gtk4::ScrolledWindow {
    let text = Label::new(Some(body));
    text.add_css_class("weto-response-text");
    text.set_halign(Align::Fill);
    text.set_hexpand(true);
    text.set_xalign(0.0);
    text.set_yalign(0.0);
    text.set_wrap(true);
    text.set_wrap_mode(gtk4::pango::WrapMode::Char);
    text.set_selectable(true);

    let content = GtkBox::new(Orientation::Vertical, 0);
    content.append(&text);

    if let Some(address) = highlight.filter(|address| !address.is_empty() && body.contains(address))
    {
        let ink = color_probe("weto-response-ink");
        let mark = color_probe("weto-response-mark");
        content.append(&ink);
        content.append(&mark);

        let body = body.to_string();
        let address = address.to_string();
        text.connect_realize(move |text| {
            text.set_markup(&response_markup(
                &body,
                &address,
                &hex_of(&ink.color()),
                &hex_of(&mark.color()),
                alpha_percent(&mark.color()),
            ));
        });
    }

    let block = gtk4::ScrolledWindow::new();
    block.add_css_class("weto-response");
    block.set_policy(gtk4::PolicyType::Never, gtk4::PolicyType::Automatic);
    block.set_max_content_height(RESPONSE_MAX_HEIGHT);
    block.set_propagate_natural_height(true);
    block.set_child(Some(&content));
    block
}

/// Высота, выше которой блок ответа прокручивается.
const RESPONSE_MAX_HEIGHT: i32 = 120;

/// Невидимая метка, у которой спрашивают только цвет из CSS.
fn color_probe(class: &str) -> Label {
    let probe = Label::new(None);
    probe.add_css_class(class);
    probe.set_visible(false);
    probe
}

fn hex_of(color: &gtk4::gdk::RGBA) -> String {
    let channel = |value: f32| (value * 255.0).round() as u8;
    format!(
        "#{:02x}{:02x}{:02x}",
        channel(color.red()),
        channel(color.green()),
        channel(color.blue())
    )
}

fn alpha_percent(color: &gtk4::gdk::RGBA) -> u32 {
    ((color.alpha() * 100.0).round() as u32).clamp(1, 100)
}

/// Разметка тела ответа с выделенным первым вхождением адреса. Экранирует всё,
/// кроме собственных тегов: тело приходит с чужого сервера.
pub fn response_markup(
    body: &str,
    address: &str,
    ink: &str,
    mark: &str,
    mark_alpha: u32,
) -> String {
    let escape = |text: &str| gtk4::glib::markup_escape_text(text).to_string();
    match body.find(address) {
        Some(start) => format!(
            "{}<span foreground=\"{ink}\" background=\"{mark}\" background_alpha=\"{mark_alpha}%\">{}</span>{}",
            escape(&body[..start]),
            escape(address),
            escape(&body[start + address.len()..]),
        ),
        None => escape(body),
    }
}

/// Пилюля любого вида. Высота приходит из CSS, а вертикальное выравнивание —
/// отсюда: в ряду с полем ввода и списком GTK по умолчанию растягивает кнопку
/// на всю высоту строки, и ряд разъезжается.
fn pill(text: &str, class: &str) -> Button {
    let button = Button::with_label(text);
    button.add_css_class(class);
    button.set_valign(Align::Center);
    button
}

pub fn primary_button(text: &str) -> Button {
    pill(text, "weto-primary")
}

/// Компактная первичная пилюля. Порт `WetoPillButtonStyle(.primary)`
/// c `.controlSize(.small)`.
pub fn compact_primary_button(text: &str) -> Button {
    let button = pill(text, "weto-primary");
    button.add_css_class("weto-compact");
    button
}

pub fn muted_button(text: &str) -> Button {
    pill(text, "weto-muted")
}

pub fn destructive_button(text: &str) -> Button {
    pill(text, "weto-destructive")
}

/// Кнопка с меню — порт `WetoMenuButton`: выглядит как приглушённая пилюля
/// со стрелкой вниз, а пункты меню — действия, а не выбор значения
/// («Напомнить позже» → «через час»). Поэтому не `DropDown`: тот помнит
/// выбранный пункт и показывает его вместо подписи.
///
/// Возвращает и сами пункты: действие на них вешает вызывающий, а меню
/// закрывается само по нажатию на любой.
pub fn menu_button(text: &str, items: &[&str]) -> (gtk4::MenuButton, Vec<Button>) {
    let menu = gtk4::MenuButton::new();
    menu.add_css_class("weto-menu-button");
    menu.set_label(text);
    menu.set_always_show_arrow(true);
    menu.set_valign(Align::Center);

    let list = GtkBox::new(Orientation::Vertical, 0);
    let popover = gtk4::Popover::new();
    popover.add_css_class("weto-menu-popover");
    popover.set_has_arrow(false);
    popover.set_child(Some(&list));
    menu.set_popover(Some(&popover));

    let buttons = items
        .iter()
        .map(|title| {
            let item = Button::with_label(title);
            item.add_css_class("weto-menu-item");
            item.set_has_frame(false);
            if let Some(label) = item.child().and_downcast::<Label>() {
                label.set_xalign(0.0);
            }
            let popover = popover.clone();
            item.connect_clicked(move |_| popover.popdown());
            list.append(&item);
            item
        })
        .collect();

    (menu, buttons)
}

/// Галочка с подписью — порт `Toggle(…).toggleStyle(.checkbox)` в окне
/// обновления: подпись шрифтом значения цветом `dim`, отмеченная — `violet`.
pub fn checkbox(text: &str) -> gtk4::CheckButton {
    let check = gtk4::CheckButton::with_label(text);
    check.add_css_class("weto-check");
    check.set_halign(Align::Start);
    check
}

/// Выпадающий список. Тот же контрол, что и приглушённая кнопка: стоит с ней
/// на одной высоте и по тому же центру.
pub fn dropdown() -> DropDown {
    let list = DropDown::from_strings(&[]);
    list.add_css_class("weto-dropdown");
    list.set_valign(Align::Center);
    list
}

pub fn icon_button(icon_name: &str) -> Button {
    let button = Button::from_icon_name(icon_name);
    button.add_css_class("weto-icon-button");
    button
}

/// Иконка-переключатель: тот же вид, что у `icon_button`, а включённая — цветом
/// `violet`. Замок секретного заголовка.
pub fn icon_toggle(icon_name: &str) -> ToggleButton {
    let button = ToggleButton::new();
    button.set_icon_name(icon_name);
    button.add_css_class("weto-icon-button");
    button.set_valign(Align::Center);
    button
}

/// Пустое место ровно там, где стоит `icon_button`: у строки без действия
/// остальные контролы встают на те же вертикали, что и у строк с ним.
pub fn icon_button_gap() -> GtkBox {
    let probe = icon_button("user-trash-symbolic");
    let (width, _, _, _) = probe.measure(Orientation::Horizontal, -1);
    let gap = GtkBox::new(Orientation::Horizontal, 0);
    gap.set_size_request(width, -1);
    gap
}

/// Действие-ссылка внутри карточки («Добавить заголовок»): цвет `violet`, без
/// фона и рамки. Не `weto-link` из подвала: тот блёклый и мелкий, а это действие.
pub fn text_link_button(text: &str) -> Button {
    let button = Button::with_label(text);
    button.add_css_class("weto-text-link");
    button.set_halign(Align::Start);
    button.set_valign(Align::Center);
    button
}

/// Плитка с иконкой: заливка акцентом, размер 30×30. В каноне ею оканчивается
/// подвал настроек.
pub fn tile_button(icon_name: &str) -> Button {
    let button = Button::from_icon_name(icon_name);
    button.add_css_class("weto-tile-button");
    button
}

/// Ссылка в подвале. Кнопка, а не Label: щёлкать по ней нужно, а `LinkButton`
/// тянет собственное оформление, которое каноном не предусмотрено.
pub fn link_button(text: &str) -> Button {
    let button = Button::with_label(text);
    button.add_css_class("weto-link");
    button
}

/// Отдельная линия между блоками панели.
pub fn divider() -> GtkBox {
    let line = GtkBox::new(Orientation::Horizontal, 0);
    line.add_css_class("weto-divider");
    line.set_size_request(-1, 1);
    line
}

/// Распорка, которая съедает свободное место: строка «подпись слева, контрол
/// справа» в каноне встречается всюду.
pub fn spacer() -> GtkBox {
    let spacer = GtkBox::new(Orientation::Horizontal, 0);
    spacer.set_hexpand(true);
    spacer
}

pub fn entry(prompt: &str) -> Entry {
    let entry = Entry::new();
    entry.add_css_class("weto-entry");
    // Подсказка описывает формат ввода и не заменяет подпись слева.
    entry.set_placeholder_text(Some(prompt));
    entry.set_hexpand(true);
    entry.set_valign(Align::Center);
    entry
}

/// Значок «?», открывающий пояснение по нажатию, — сразу после названия
/// настройки. Порт `WetoHint`: по нажатию, а не по наведению — подсказка
/// появляется сразу и в скруглённом окне цвета карточки. Фона у значка нет,
/// но на наведение он отвечает цветом и курсором-указателем.
pub fn hint(text: &str) -> Button {
    let button = Button::from_icon_name("dialog-question-symbolic");
    button.add_css_class("weto-hint-button");
    button.set_has_frame(false);
    button.set_valign(Align::Center);
    button.set_cursor_from_name(Some("pointer"));
    button.set_tooltip_text(None);
    button.update_property(&[gtk4::accessible::Property::Label("Пояснение")]);

    let popover = hint_popover(text);
    popover.set_parent(&button);
    {
        let popover = popover.clone();
        button.connect_clicked(move |_| popover.popup());
    }
    // Всплывающее окно — не дочерний виджет кнопки, а прицепленный: снимать
    // его обязан тот, кто прицепил, иначе GTK ругается при разрушении кнопки.
    button.connect_destroy(move |_| popover.unparent());
    button
}

/// Значок в поле виден, пока в поле ничего не набрано: кто начал набирать,
/// подсказку уже прочитал, а стерев ввод, увидит её снова.
pub fn field_hint_shown(text: &str) -> bool {
    text.is_empty()
}

/// Пояснение к формату ввода: значок «?» в конце поля, пока поле пустое;
/// нажатие на значок открывает пояснение. Порт `wetoFieldHint`.
pub fn entry_hint(entry: &Entry, text: &str) {
    let position = gtk4::EntryIconPosition::Secondary;
    let apply = move |entry: &Entry| {
        let name = field_hint_shown(&entry.text()).then_some("dialog-question-symbolic");
        entry.set_icon_from_icon_name(position, name);
    };
    apply(entry);
    entry.connect_changed(apply);
    entry.set_icon_activatable(position, true);

    let popover = hint_popover(text);
    popover.set_parent(entry);
    {
        let popover = popover.clone();
        entry.connect_icon_press(move |entry, pressed| {
            if pressed == position {
                popover.set_pointing_to(Some(&entry.icon_area(position)));
                popover.popup();
            }
        });
    }
    entry.connect_destroy(move |_| popover.unparent());
}

/// Окно пояснения: скруглённое, цвета карточки, строка в ~40 знаков.
fn hint_popover(text: &str) -> gtk4::Popover {
    let label = Label::new(Some(text));
    label.add_css_class("weto-hint-text");
    label.set_wrap(true);
    label.set_max_width_chars(40);
    label.set_xalign(0.0);

    let popover = gtk4::Popover::new();
    popover.add_css_class("weto-hint-popover");
    popover.set_position(gtk4::PositionType::Bottom);
    popover.set_child(Some(&label));
    popover
}

pub fn toggle() -> Switch {
    let switch = Switch::new();
    switch.add_css_class("weto-switch");
    switch.set_valign(Align::Center);
    switch
}

/// Дорожка сегментов. Больше четырёх пунктов канон в дорожку не кладёт.
pub fn segments(titles: &[&str], selected: usize) -> (GtkBox, Vec<ToggleButton>) {
    debug_assert!(
        titles.len() <= 4,
        "в дорожку кладут не больше четырёх пунктов"
    );

    let track = GtkBox::new(Orientation::Horizontal, SPACE1);
    track.add_css_class("weto-segments");

    let mut buttons = Vec::new();
    let mut group: Option<ToggleButton> = None;

    for (index, title) in titles.iter().enumerate() {
        let button = ToggleButton::with_label(title);
        button.set_hexpand(true);
        if let Some(first) = &group {
            button.set_group(Some(first));
        } else {
            group = Some(button.clone());
        }
        button.set_active(index == selected);
        track.append(&button);
        buttons.push(button);
    }

    (track, buttons)
}

/// Щит статуса: плитка 32×32, цвет по состоянию, внутри белая иконка.
pub fn shield(state: GuardStatusColor) -> GtkBox {
    let tile = GtkBox::new(Orientation::Horizontal, 0);
    tile.add_css_class("weto-shield");
    tile.add_css_class(shield_class(state));
    tile.set_size_request(32, 32);
    tile.set_halign(Align::Center);
    tile.set_valign(Align::Center);

    let glyph = gtk4::Image::from_icon_name("security-high-symbolic");
    glyph.set_pixel_size(16);
    glyph.set_hexpand(true);
    glyph.set_halign(Align::Center);
    tile.append(&glyph);

    tile
}

pub fn status_title(text: &str, state: GuardStatusColor) -> Label {
    let label = Label::new(Some(text));
    label.add_css_class("weto-status-title");
    label.add_css_class(shield_class(state));
    label.set_halign(Align::Start);
    label
}

/// Пилюля живой цели — порт `WetoProcessPill`: иконка, имя одной строкой,
/// метка `terminal` у цели из командной строки, справа аксессуар и `+N`.
///
/// `icon` — `Icon=` ярлыка: имя из темы или абсолютный путь; `None` и имя,
/// которого в теме нет, дают значок терминала. `extra` — «и ещё N процессов»
/// этого сеанса. `accessory` — значок паузы (`pause_badge`) у стоящей цели.
///
/// Пути под именем нет: на macOS его нет тоже, а длинный путь распирал окно.
/// Имя обрезается в середине — у версионных путей различается именно хвост.
pub fn process_pill(
    name: &str,
    icon: Option<&str>,
    is_command_line: bool,
    extra: usize,
    accessory: Option<&GtkBox>,
) -> GtkBox {
    let pill = GtkBox::new(Orientation::Horizontal, SPACE3);
    pill.add_css_class("weto-pill");

    pill.append(&pill_icon(icon));

    let title = label(name);
    title.set_ellipsize(gtk4::pango::EllipsizeMode::Middle);
    title.set_single_line_mode(true);
    pill.append(&title);

    if is_command_line {
        // Шрифт данных цветом `faint` — ровно стиль ключа показаний.
        let kind = Label::new(Some("terminal"));
        kind.add_css_class("weto-data-key");
        pill.append(&kind);
    }

    pill.append(&spacer());

    if let Some(accessory) = accessory {
        pill.append(accessory);
    }

    if extra > 0 {
        let counter = Label::new(Some(&format!("+{extra}")));
        counter.add_css_class("weto-pill-extra");
        pill.append(&counter);
    }

    pill
}

/// Иконка пилюли 32×32. Имени, которого в теме нет, GTK рисует «битую
/// картинку» — лучше честный значок терминала.
fn pill_icon(icon: Option<&str>) -> gtk4::Image {
    const FALLBACK: &str = "utilities-terminal-symbolic";

    let image = match icon {
        Some(path) if path.starts_with('/') && std::path::Path::new(path).is_file() => {
            gtk4::Image::from_file(path)
        }
        Some(name) if !name.starts_with('/') && icon_in_theme(name) => {
            gtk4::Image::from_icon_name(name)
        }
        _ => gtk4::Image::from_icon_name(FALLBACK),
    };
    image.set_pixel_size(32);
    image
}

fn icon_in_theme(name: &str) -> bool {
    gtk4::gdk::Display::default()
        .is_some_and(|display| gtk4::IconTheme::for_display(&display).has_icon(name))
}

/// Отсчёт до потолка паузы: «4:59», на последней минуте «43 с», округление вверх — «0 с» не появляется,
/// пока пауза ещё не истекла. Без дедлайна — «пауза». Порт
/// `WetoPauseBadge.countdown`: секундного таймера внутри нет, `now` приходит
/// снаружи одним и тем же значением для всех значков разом.
pub fn pause_countdown_text(deadline: Option<SystemTime>, now: SystemTime) -> String {
    weto_core::pause_ceiling::countdown_until(deadline, now)
}

/// Значок «на паузе»: капсула `amber` с отсчётом до потолка. Кнопок рядом нет:
/// на паузе цели не возвращаются. Порт `WetoPauseBadge`.
pub fn pause_badge(deadline: Option<SystemTime>, now: SystemTime) -> GtkBox {
    let capsule = GtkBox::new(Orientation::Horizontal, SPACE2);
    capsule.add_css_class("weto-pause-badge");

    let icon = gtk4::Image::from_icon_name("media-playback-pause-symbolic");
    icon.set_pixel_size(12);
    capsule.append(&icon);

    let countdown = Label::new(Some(&pause_countdown_text(deadline, now)));
    countdown.add_css_class("weto-pause-countdown");
    capsule.append(&countdown);
    capsule
}

/// Подпись цели, оставшейся в фоне после снятия паузы: интерфейс её может быть нарисован,
/// а клавиатура у шелла. `shows_command` — когда кнопки уже нет, и подсказать больше нечем.
/// Порт `WetoBackgroundLabel`.
pub fn background_label(shows_command: bool) -> GtkBox {
    let label = Label::new(None);
    label.add_css_class("weto-background-label");
    if shows_command {
        label.set_markup("в фоне: введите <tt>fg</tt>");
    } else {
        label.set_text("в фоне");
    }
    let holder = GtkBox::new(Orientation::Horizontal, 0);
    holder.append(&label);
    holder
}

/// Кнопка рядом с пилюлей процесса — та же высота и тот же радиус, что у строки, иначе рядом
/// стоят две разные по высоте формы. Высоту задаёт ряд (`pill_row`), поэтому не `Center`.
/// Порт `WetoPillButtonStyle(.primary, matchesRow: true)`.
pub fn return_button() -> Button {
    let button = primary_button("Вернуть в терминал");
    button.add_css_class("weto-row-button");
    button.set_valign(Align::Fill);
    button
}

/// Пилюля и действие после неё. Пилюля забирает остаток ширины: кнопка всегда стоит
/// на своей ширине, и сокращаться в ряду может только имя цели.
pub fn pill_row(pill: &GtkBox, action: Option<&Button>) -> GtkBox {
    let row = GtkBox::new(Orientation::Horizontal, SPACE2);
    pill.set_hexpand(true);
    row.append(pill);
    if let Some(action) = action {
        row.append(action);
    }
    row
}

/// Под строкой цели, которую не вернула и кнопка: окно терминала к этому моменту поднято.
pub fn return_failed_hint() -> Label {
    let hint = Label::new(None);
    hint.set_markup("Не удалось вернуть автоматически. В терминале введите <tt>fg</tt>");
    hint.add_css_class("weto-explain-evidence");
    // `Fill`, а не `Start`: переносимая подпись на `Start` просит себе узкую ширину
    // и переносится, даже когда в строке хватает места.
    hint.set_halign(Align::Fill);
    hint.set_xalign(0.0);
    hint.set_wrap(true);
    hint.set_margin_start(SPACE2);
    hint
}

/// Запись журнала без плашек, рамок и цвета — порт `JournalRow` с macOS:
/// цели эпизода, сводка, исход, если он есть, и строка показаний.
///
/// Исход стоит своей строкой цветом сводки, а не хвостом блёклых показаний:
/// именно он объясняет запись «подключение ещё не проверено», после которой
/// всё оказалось в порядке, и в показаниях его не замечали.
pub fn journal_row(
    title: &str,
    summary: &str,
    resolution: Option<&str>,
    diagnostics: &str,
) -> GtkBox {
    // Зазор между строками записи — 2, как у `JournalRow` на macOS: он мельче
    // шага сетки намеренно, строки одной записи читаются одним блоком.
    const LINE_GAP: i32 = 2;

    let row = GtkBox::new(Orientation::Vertical, LINE_GAP);
    row.add_css_class("weto-row");

    row.append(&label(title));

    let wrapped = |text: &str, class: &str| {
        let line = Label::new(Some(text));
        line.add_css_class(class);
        line.set_halign(Align::Start);
        line.set_xalign(0.0);
        line.set_wrap(true);
        line
    };

    row.append(&wrapped(summary, "weto-value"));

    if let Some(resolution) = resolution {
        row.append(&wrapped(resolution, "weto-value"));
    }

    let diagnostics_label = wrapped(diagnostics, "weto-journal-diagnostics");
    // Диагностическую строку в каноне выделяют мышью.
    diagnostics_label.set_selectable(true);
    row.append(&diagnostics_label);

    row
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BannerTone {
    News,
    Warning,
}

/// Баннер: тон задаёт только цвет иконки, текст всегда приглушённый. Порт
/// `WetoBanner`: иконку выбирает вызывающий, и у баннера обновления она одна
/// и та же при любом тоне — меняется только цвет.
///
/// Зазор между иконкой, текстом и действием — `SPACE2`, как у `WetoBanner`
/// на macOS: `SPACE3` отводит внутренний отступ баннера по горизонтали.
pub fn banner(
    tone: BannerTone,
    icon_name: &str,
    text: &str,
    action: Option<&str>,
) -> (GtkBox, Option<Button>) {
    let banner = GtkBox::new(Orientation::Horizontal, SPACE2);
    banner.add_css_class("weto-banner");

    let icon = gtk4::Image::from_icon_name(icon_name);
    icon.add_css_class("weto-banner-icon");
    icon.add_css_class(match tone {
        BannerTone::News => "news",
        BannerTone::Warning => "warning",
    });
    banner.append(&icon);

    let text_label = caption(text);
    text_label.set_hexpand(true);
    text_label.set_wrap(true);
    text_label.set_xalign(0.0);
    banner.append(&text_label);

    let button = action.map(|title| {
        let button = primary_button(title);
        banner.append(&button);
        button
    });

    (banner, button)
}

/// Ряд действий внизу окна: кнопки делят ширину поровну и стоят на одной линии.
///
/// `homogeneous`, а не `hexpand` у каждой: `hexpand` делит поровну только
/// свободный остаток, а базовая ширина у подписей разная — кнопки выходили
/// разного размера.
pub fn action_row() -> GtkBox {
    let row = GtkBox::new(Orientation::Horizontal, SPACE2);
    row.set_homogeneous(true);
    row.set_valign(Align::Center);
    row
}

/// Панель верхнего уровня: попап статуса и окно настроек.
pub fn panel() -> GtkBox {
    let panel = GtkBox::new(Orientation::Vertical, SPACE3);
    panel.add_css_class("weto-panel");
    panel
}

/// Колонка содержимого: держит ширину окна настроек и стоит по центру,
/// как бы широко ни растянул окно композитор.
///
/// Дизайн нарисован на `WINDOW_WIDTH`, но размер окна решает не приложение:
/// тайловый композитор выдаёт ячейку целиком, и строки карточек — подпись,
/// `spacer()` с `hexpand`, контрол — расползались на всю её ширину. Явный
/// `hexpand(false)` тут обязателен: GTK4 выводит `expand` контейнера из детей,
/// и одна `spacer()` в глубине снова растянула бы колонку.
pub fn content_column(child: &impl IsA<gtk4::Widget>) -> GtkBox {
    let column = GtkBox::new(Orientation::Vertical, 0);
    column.set_halign(Align::Center);
    column.set_size_request(WINDOW_WIDTH, -1);
    column.set_hexpand(false);
    column.append(child);
    column
}

#[cfg(test)]
mod hint_tests {
    use super::field_hint_shown;

    /// Кто начал набирать, подсказку уже прочитал; стёр ввод — видит её снова.
    #[test]
    fn the_field_hint_shows_only_while_the_field_is_empty() {
        assert!(field_hint_shown(""));
        assert!(!field_hint_shown("n"));
        assert!(!field_hint_shown(" "));
    }
}

#[cfg(test)]
mod countdown_tests {
    use super::pause_countdown_text;
    use std::time::{Duration, UNIX_EPOCH};

    /// Не требует дисплея: чистая функция времени, порт `WetoPauseBadge.countdown`.
    /// Отсчёт обязан читаться натурально и на границах: 60 с, 43 с, 1 с и — на
    /// исходе — 0 с.
    #[test]
    fn reads_naturally_at_the_edges() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        for seconds in [60, 43, 1, 0] {
            let deadline = now + Duration::from_secs(seconds);
            assert_eq!(
                pause_countdown_text(Some(deadline), now),
                format!("{seconds} с")
            );
        }
    }

    /// Больше минуты — минуты и секунды: «600 с» не читается.
    #[test]
    fn switches_to_minutes_above_one_minute() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        let deadline = now + Duration::from_secs(600);
        assert_eq!(pause_countdown_text(Some(deadline), now), "10:00");
    }

    /// Округление вверх: 42.2 с не имеет права показаться как «42 с» — тогда
    /// «0 с» появилось бы на секунду раньше, чем пауза действительно истекла.
    #[test]
    fn rounds_up() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        let deadline = now + Duration::from_millis(42_200);
        assert_eq!(pause_countdown_text(Some(deadline), now), "43 с");
    }

    /// Дедлайн в прошлом не уходит в отрицательное число.
    #[test]
    fn never_goes_negative() {
        let deadline = UNIX_EPOCH + Duration::from_secs(1_000);
        let now = deadline + Duration::from_secs(5);
        assert_eq!(pause_countdown_text(Some(deadline), now), "0 с");
    }

    /// Ничего не стоит — считать нечего.
    #[test]
    fn without_a_deadline_just_says_paused() {
        let now = UNIX_EPOCH + Duration::from_secs(1_000);
        assert_eq!(pause_countdown_text(None, now), "пауза");
    }
}

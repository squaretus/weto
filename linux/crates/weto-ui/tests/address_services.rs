//! Компоненты карточки «Сервисы адреса»: строка данных без ключа, вывод проверки,
//! блок сырого ответа, замок, ссылка-действие и пустое место вместо корзины.
//!
//! Цвета меряются на живых виджетах, как в `settings_rows.rs`: по тексту
//! правил не видно, какой из одинаково сильных селекторов победил.
//!
//! Всё одним тестом: GTK поднимается на один поток.

use std::time::{Duration, Instant};

use gtk4::glib::MainContext;
use gtk4::prelude::*;
use gtk4::{Label, Orientation, Window};

use weto_ui::components::{self as ui, NoteTone};
use weto_ui::theme::{self, Theme};

#[test]
fn the_address_service_components_read_and_paint_as_designed() {
    gtk4::init().expect("GTK не поднялся: тестам нужен дисплей, запускать под Xvfb");
    theme::install_styles(Theme::Dark);

    let window = Window::new();
    theme::mark_root(&window);
    let column = gtk4::Box::new(Orientation::Vertical, 0);
    window.set_child(Some(&column));

    // --- Строка данных: пустой ключ — без ключа и без двоеточия ------------

    let keyed = ui::data_row("IP", Some("203.0.113.28 — geojs, myip"));
    assert_eq!(labels_of(&keyed), ["IP:", "203.0.113.28 — geojs, myip"]);
    let continued = ui::data_row("", Some("198.51.100.7 — ifconfig"));
    assert_eq!(labels_of(&continued), ["198.51.100.7 — ifconfig"]);
    assert!(
        continued
            .last_child()
            .and_downcast::<Label>()
            .is_some_and(|value| value.has_css_class("weto-data-value")),
        "значение продолжения — тем же шрифтом данных"
    );

    // --- «Нет ответа» — шрифт данных цветом amber --------------------------

    let plain = ui::data_value("203.0.113.28");
    let silent = ui::warn_data_value("нет ответа");
    let pending = reference(&column, "weto-background-label");
    column.append(&plain);
    column.append(&silent);
    assert_eq!(silent.text(), "нет ответа");
    assert_eq!(
        silent.color(),
        pending.color(),
        "«нет ответа» — того же amber, что значок «в фоне»"
    );
    assert_ne!(silent.color(), plain.color());

    // --- Вывод проверки: цвет по тону --------------------------------------

    let tone_of = |class: &str| reference(&column, class).color();
    let notes = [
        (NoteTone::Ok, tone_of("weto-status-tone guarded")),
        (NoteTone::Warn, tone_of("weto-status-tone pending")),
        (NoteTone::Bad, tone_of("weto-status-tone killed")),
    ];
    for (tone, expected) in notes {
        let note = ui::note("Адрес 203.0.113.28 совпадает", tone);
        column.append(&note);
        assert_eq!(note.color(), expected, "{tone:?}");
        assert!(note.wraps(), "длинный вывод переносится");
    }

    // --- Замок и ссылка-действие -------------------------------------------

    let lock = ui::icon_toggle("changes-allow-symbolic");
    let off = lock.color();
    column.append(&lock);
    lock.set_active(true);
    assert_ne!(lock.color(), off, "включённый замок — акцентом");

    let link = ui::text_link_button("Добавить заголовок");
    assert!(link.has_css_class("weto-text-link"));
    assert_eq!(link.label().as_deref(), Some("Добавить заголовок"));

    // Пустое место — ровно ширины корзины, но без самой корзины.
    let trash = ui::icon_button("user-trash-symbolic");
    let gap = ui::icon_button_gap();
    let (trash_width, _, _, _) = trash.measure(Orientation::Horizontal, -1);
    assert_eq!(gap.width_request(), trash_width);
    assert!(gap.first_child().is_none());

    // --- Блок сырого ответа -------------------------------------------------

    let body = r#"{"status":"ok","data":{"ip":"203.0.113.28","asn":64500}}"#;
    let block = ui::response_block(body, Some("203.0.113.28"));
    column.append(&block);
    window.present();
    pump(Duration::from_millis(100));

    assert!(block.has_css_class("weto-response"));
    let text = labels_in(&block)
        .into_iter()
        .find(|label| label.has_css_class("weto-response-text"))
        .expect("в блоке нет текста ответа");
    assert_eq!(text.text(), body, "выделение не меняет текста");
    assert!(text.is_selectable(), "ответ копируют в обращение");
    assert!(text
        .css_classes()
        .iter()
        .any(|class| class == "weto-response-text"));

    // Выделение — цвет `ink` и фон `violet` с прозрачностью ровно на адресе:
    // `label()` при включённой разметке хранит её саму.
    assert!(text.uses_markup(), "адрес не выделен");
    let markup = text.label().to_string();
    let ink = reference(&column, "weto-label").color();
    let expected_ink = format!(
        "#{:02x}{:02x}{:02x}",
        (ink.red() * 255.0).round() as u8,
        (ink.green() * 255.0).round() as u8,
        (ink.blue() * 255.0).round() as u8
    );
    assert!(
        markup.contains(&format!("foreground=\"{expected_ink}\"")),
        "цвет выделения — ink: {markup}"
    );
    assert!(
        markup.contains("background_alpha=\"28%\""),
        "фон выделения — violet 0.28: {markup}"
    );
    assert!(
        markup.contains(">203.0.113.28</span>"),
        "выделен ровно адрес: {markup}"
    );
    assert!(markup.starts_with("{&quot;status&quot;:"), "{markup}");

    // Адреса в теле нет (текст отказа, другой адрес) — выделять нечего.
    let plain_block = ui::response_block("{\"error\":\"invalid api key\"}", Some("203.0.113.28"));
    column.append(&plain_block);
    pump(Duration::from_millis(50));
    let plain_text = labels_in(&plain_block)
        .into_iter()
        .find(|label| label.has_css_class("weto-response-text"))
        .unwrap();
    assert!(!plain_text.uses_markup());

    // Чужое тело не читается как разметка.
    let hostile = ui::response_block("<b>x</b> 203.0.113.28 &amp;", Some("203.0.113.28"));
    column.append(&hostile);
    pump(Duration::from_millis(50));
    let hostile_text = labels_in(&hostile)
        .into_iter()
        .find(|label| label.has_css_class("weto-response-text"))
        .unwrap();
    assert_eq!(hostile_text.text(), "<b>x</b> 203.0.113.28 &amp;");
    assert!(
        !hostile_text.label().contains("<b>"),
        "теги из ответа экранируются"
    );

    // Ограничение по высоте: длинный ответ прокручивается, а не растягивает окно.
    assert_eq!(block.max_content_height(), 120);
}

/// Метка с классом из таблицы стилей, стоящая в окне, — образец цвета.
fn reference(column: &gtk4::Box, classes: &str) -> Label {
    let label = Label::new(Some("образец"));
    for class in classes.split(' ') {
        label.add_css_class(class);
    }
    column.append(&label);
    label
}

fn labels_of(row: &gtk4::Box) -> Vec<String> {
    let mut texts = Vec::new();
    let mut child = row.first_child();
    while let Some(widget) = child {
        if let Some(label) = widget.downcast_ref::<Label>() {
            texts.push(label.text().to_string());
        }
        child = widget.next_sibling();
    }
    texts
}

fn labels_in(root: &impl IsA<gtk4::Widget>) -> Vec<Label> {
    let mut found = Vec::new();
    let mut stack = vec![root.clone().upcast::<gtk4::Widget>()];
    while let Some(widget) = stack.pop() {
        let mut child = widget.first_child();
        while let Some(next) = child {
            child = next.next_sibling();
            stack.push(next);
        }
        if let Ok(label) = widget.downcast::<Label>() {
            found.push(label);
        }
    }
    found
}

fn pump(duration: Duration) {
    let context = MainContext::default();
    let deadline = Instant::now() + duration;
    while Instant::now() < deadline {
        while context.iteration(false) {}
        std::thread::sleep(Duration::from_millis(1));
    }
}

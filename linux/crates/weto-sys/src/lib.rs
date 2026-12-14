//! Адаптеры к системе.
//!
//! Каждый прячется за трейтом: только на этой границе тесты и подменяют
//! что-либо. Внутренние типы не подменяются никогда — правило унаследовано
//! от `WetoSystem` на macOS, где оно уже доказало свою пользу.
//!
//! Трейты границ, гео-проба, фоновая дорожка и проба маршрута общие с Windows:
//! `windows/crates/weto-sys-windows` реализует те же трейты своими адаптерами.
//! Linux-реализации стоят под `cfg(target_os = "linux")`, и их зависимости
//! (`rustix`, `libc`, `zbus`) в сборку под Windows не попадают.

#[cfg(target_os = "linux")]
pub mod autostart;
pub mod background;
pub mod desktop_entries;
pub mod geo_probe;
pub mod header_secrets;
pub mod ip_check;
pub mod network_events;
pub mod network_snapshot;
pub mod notifications;
pub mod process_registry;
pub mod process_signaler;
pub mod secret_store;
#[cfg(target_os = "linux")]
pub mod session_bus;
pub mod target_resolver;
pub mod terminal;
pub mod terminal_mode;
pub mod terminal_return;

//! Самообновление без прав root.
//!
//! # Чем это отличается от macOS
//!
//! Там обновление ставит `installer` в `/Applications`, для чего нужен root,
//! и потому существует привилегированный демон, XPC-протокол и перепроверка
//! релиза самим демоном. Здесь установка идёт в домашний каталог: root не нужен,
//! и вся эта половина механизма отсутствует как класс.
//!
//! Защита при этом остаётся ровно та же, что на macOS: https, список хостов
//! доставки GitHub и подпись релиза (`signature`): Ed25519 поверх `SHA256SUMS`,
//! ключ релизов зашит в код, а ставится только ассет с совпавшей суммой.
//!
//! Раскладка установки (`layout`: версионные каталоги и симлинк `current`),
//! распаковка архива и откат — Linux-половина. Проверка релиза, политика
//! показа, планировщик и список доверенных хостов — общие с Windows, где
//! обновление ставит установщик Inno Setup.

pub mod checker;
pub mod dialog;
pub mod installer;
#[cfg(target_os = "linux")]
pub mod layout;
pub mod policy;
pub mod progress;
#[cfg(target_os = "linux")]
pub mod rollback;
pub mod scheduler;
pub mod signature;
pub mod store;
pub mod strings;
pub mod updates;
pub mod version;

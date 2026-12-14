//! Значения секретных заголовков сервисов адреса.
//!
//! Одна защищённая запись на установку — тот же `SecretStoring`, что у токена,
//! только свой слот: на Linux это файл `ip-service-secrets` рядом с `token`.
//! Содержимое — JSON `{"<id сервиса>": {"<имя заголовка>": "<значение>"}}`.

use std::collections::BTreeMap;

use weto_core::ip_service::HeaderSecrets;

use crate::secret_store::{SecretError, SecretStoring};

pub struct HeaderSecretStore {
    store: Box<dyn SecretStoring>,
}

impl HeaderSecretStore {
    pub fn new(store: Box<dyn SecretStoring>) -> HeaderSecretStore {
        HeaderSecretStore { store }
    }

    /// Нечитаемая или испорченная запись — пустая: охрана продолжает работать,
    /// секретный заголовок просто не уйдёт, и сервис ответит отказом.
    pub fn load(&self) -> HeaderSecrets {
        self.read().unwrap_or_default()
    }

    pub fn values_of(&self, service_id: &str) -> BTreeMap<String, String> {
        self.load().values_of(service_id)
    }

    /// Записывающие операции читают запись с ошибкой наружу: нечитаемую или
    /// испорченную запись нельзя молча принять за пустую и затереть секреты
    /// соседних сервисов.
    fn read(&self) -> Result<HeaderSecrets, SecretError> {
        match self.store.load()? {
            Some(text) => HeaderSecrets::try_decode(&text).map_err(SecretError::Read),
            None => Ok(HeaderSecrets::default()),
        }
    }

    /// Значения сервиса заменяются целиком; пустой набор запись сервиса убирает.
    pub fn put(
        &self,
        service_id: &str,
        values: BTreeMap<String, String>,
    ) -> Result<(), SecretError> {
        let mut secrets = self.read()?;
        secrets.set(service_id, values);
        self.write(&secrets)
    }

    /// Сервис удалён — его секреты уходят вместе с ним.
    pub fn forget(&self, service_id: &str) -> Result<(), SecretError> {
        let mut secrets = self.read()?;
        secrets.forget(service_id);
        self.write(&secrets)
    }

    /// Запись стирается целиком — как токен при удалении приложения.
    pub fn delete_all(&self) -> Result<(), SecretError> {
        self.store.delete()
    }

    fn write(&self, secrets: &HeaderSecrets) -> Result<(), SecretError> {
        if secrets.0.is_empty() {
            return self.store.delete();
        }
        self.store.save(&secrets.encode())
    }
}

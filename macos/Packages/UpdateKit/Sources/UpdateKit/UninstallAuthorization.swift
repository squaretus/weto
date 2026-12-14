import Foundation
import Security

/// Почему подтверждение администратора не получено. Тексты называют исход прямо:
/// удаление не началось, ничего не тронуто.
public enum UninstallAuthorizationFailure: Error, Equatable, Sendable {
    case cancelled
    case denied
    case failed(Int32)

    init(status: OSStatus) {
        switch status {
        case errAuthorizationCanceled: self = .cancelled
        case errAuthorizationDenied: self = .denied
        default: self = .failed(status)
        }
    }

    public var displayText: String {
        switch self {
        case .cancelled:
            return "Удаление отменено: нужен пароль администратора. Ничего не удалено."
        case .denied:
            return "Удаление не выполнено: администратор не подтвердил действие. Ничего не удалено."
        case .failed(let code):
            return "Удаление не выполнено: не удалось запросить подтверждение администратора (код \(code)). Ничего не удалено."
        }
    }
}

/// Подтверждение администратора на удаление: ссылка `AuthorizationRef`, у которой право
/// получено интерактивно, и её внешняя форма для демона. Ссылку нужно держать, пока
/// демон проверяет право: освобождается она вместе с объектом.
public final class UninstallAuthorization: @unchecked Sendable {

    public let externalForm: Data
    private let reference: AuthorizationRef?

    /// Без ссылки: для подмены границы в тестах.
    public init(externalForm: Data) {
        self.externalForm = externalForm
        self.reference = nil
    }

    private init(externalForm: Data, reference: AuthorizationRef) {
        self.externalForm = externalForm
        self.reference = reference
    }

    deinit {
        if let reference { AuthorizationFree(reference, []) }
    }

    /// Показывает системное окно пароля администратора и блокирует вызывающего,
    /// пока пользователь не ответит. `prompt` — пояснение в окне.
    public static func request(
        right: String,
        prompt: String
    ) -> Result<UninstallAuthorization, UninstallAuthorizationFailure> {
        var reference: AuthorizationRef?
        let created = AuthorizationCreate(nil, nil, [], &reference)
        guard created == errAuthorizationSuccess, let reference else {
            return .failure(UninstallAuthorizationFailure(status: created))
        }

        let status: OSStatus = right.withCString { rightName in
            kAuthorizationEnvironmentPrompt.withCString { promptKey in
                prompt.withCString { promptText in
                    var item = AuthorizationItem(name: rightName, valueLength: 0, value: nil, flags: 0)
                    var promptItem = AuthorizationItem(
                        name: promptKey,
                        valueLength: strlen(promptText),
                        value: UnsafeMutableRawPointer(mutating: promptText),
                        flags: 0
                    )
                    return withUnsafeMutablePointer(to: &item) { itemPointer in
                        withUnsafeMutablePointer(to: &promptItem) { promptPointer in
                            var rights = AuthorizationRights(count: 1, items: itemPointer)
                            var environment = AuthorizationEnvironment(count: 1, items: promptPointer)
                            return AuthorizationCopyRights(
                                reference, &rights, &environment,
                                [.interactionAllowed, .extendRights, .preAuthorize], nil
                            )
                        }
                    }
                }
            }
        }
        guard status == errAuthorizationSuccess else {
            AuthorizationFree(reference, [])
            return .failure(UninstallAuthorizationFailure(status: status))
        }

        var form = AuthorizationExternalForm()
        let made = AuthorizationMakeExternalForm(reference, &form)
        guard made == errAuthorizationSuccess else {
            AuthorizationFree(reference, [])
            return .failure(UninstallAuthorizationFailure(status: made))
        }

        let data = withUnsafeBytes(of: &form) { Data($0) }
        return .success(UninstallAuthorization(externalForm: data, reference: reference))
    }
}

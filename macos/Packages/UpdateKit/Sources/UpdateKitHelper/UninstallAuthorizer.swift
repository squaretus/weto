import Foundation
import Security

/// Проверка права на самоудаление. Граница системы: за протоколом, чтобы порядок
/// действий демона проверялся без пароля администратора.
public protocol UninstallAuthorizing: Sendable {
    /// `externalForm` — `AuthorizationExternalForm` из клиента, у которого пользователь
    /// уже ввёл пароль. Проверка без интерактива: демон никого ни о чём не спрашивает.
    func isAuthorized(externalForm: Data) -> Bool
}

/// Настоящая проверка через Authorization Services: право (`com.weto.helper.uninstall`,
/// правило «администратор») регистрирует postinstall, интерактивный запрос пароля делает
/// клиент, а демон лишь убеждается, что запрошенное право этой ссылкой получено.
public struct SystemUninstallAuthorizer: UninstallAuthorizing {

    private let rightName: String

    public init(rightName: String) {
        self.rightName = rightName
    }

    public func isAuthorized(externalForm: Data) -> Bool {
        guard externalForm.count == MemoryLayout<AuthorizationExternalForm>.size else { return false }

        var form = AuthorizationExternalForm()
        _ = withUnsafeMutableBytes(of: &form) { destination in
            externalForm.copyBytes(to: destination)
        }

        var reference: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &reference) == errAuthorizationSuccess,
              let reference
        else { return false }
        defer { AuthorizationFree(reference, []) }

        return rightName.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                // Без `.interactionAllowed`: если право не получено, спрашивать некого.
                return AuthorizationCopyRights(reference, &rights, nil, [.extendRights], nil)
                    == errAuthorizationSuccess
            }
        }
    }
}

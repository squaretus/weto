import Security
import XCTest
@testable import UpdateKit

/// Запрос пароля администратора для удаления. Само окно пароля автотестом не проверить —
/// это ручная процедура; здесь только то, что пользователь прочтёт при отказе.
final class UninstallAuthorizationTests: XCTestCase {

    func test_cancelling_the_password_dialog_is_a_cancellation() {
        XCTAssertEqual(UninstallAuthorizationFailure(status: errAuthorizationCanceled), .cancelled)
    }

    func test_a_wrong_password_or_a_non_administrator_is_a_denial() {
        XCTAssertEqual(UninstallAuthorizationFailure(status: errAuthorizationDenied), .denied)
    }

    func test_any_other_status_keeps_its_code() {
        XCTAssertEqual(UninstallAuthorizationFailure(status: -1234), .failed(-1234))
    }

    func test_texts_explain_that_nothing_was_removed() {
        XCTAssertEqual(
            UninstallAuthorizationFailure.cancelled.displayText,
            "Удаление отменено: нужен пароль администратора. Ничего не удалено."
        )
        XCTAssertEqual(
            UninstallAuthorizationFailure.denied.displayText,
            "Удаление не выполнено: администратор не подтвердил действие. Ничего не удалено."
        )
        XCTAssertEqual(
            UninstallAuthorizationFailure.failed(-1234).displayText,
            "Удаление не выполнено: не удалось запросить подтверждение администратора (код -1234). Ничего не удалено."
        )
    }

    func test_a_fake_authorization_carries_the_given_form() {
        let form = Data(repeating: 7, count: 32)

        XCTAssertEqual(UninstallAuthorization(externalForm: form).externalForm, form)
    }
}

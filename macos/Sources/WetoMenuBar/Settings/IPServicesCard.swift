import SwiftUI
import WetoCore
import WetoShared
import WetoSystem
import WetoDesign

/// Карточка «Сервисы адреса»: список с тумблерами, строка «Согласие» и форма добавления,
/// которая раскрывается в самой карточке, как только в поле адреса есть текст.
/// Логика — в `IPServicesCardModel`, здесь только раскладка.
struct IPServicesCard: View {

    @Environment(\.colorScheme) private var scheme

    @State private var model: IPServicesCardModel

    init(model: IPServicesCardModel) {
        _model = State(initialValue: model)
    }

    init(settings: SettingsStore, guardVM: GuardVM, checker: IPChecking) {
        self.init(model: IPServicesCardModel(
            settings: settings,
            checker: checker,
            reference: { IPServicesPresentation.referenceAddress(for: guardVM.phase) },
            lastCheck: { guardVM.lastAddressCheck }
        ))
    }

    /// Ширина колонки «последний ответ»: самый длинный IPv4 в 12 pt с запасом.
    private static let lastAnswerWidth: CGFloat = 105
    /// Ширина поля имени заголовка: имя короткое, а значение забирает остаток.
    private static let headerNameWidth: CGFloat = 110

    var body: some View {
        WetoCard("Сервисы адреса") {
            VStack(spacing: 0) {
                let rows = model.rows
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { WetoDivider() }
                    serviceRow(row)
                }

                WetoDivider()
                consentRow

                WetoDivider()
                addRow

                if model.isFormVisible { form }

                if let error = model.error {
                    WetoRow {
                        Text(error)
                            .font(WetoTokens.caption)
                            .foregroundStyle(WetoTokens.red.resolve(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - Список

    private func serviceRow(_ row: IPServiceRow) -> some View {
        WetoRow {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(WetoTokens.label)
                    .foregroundStyle(WetoTokens.ink.resolve(scheme))
                Text(row.caption)
                    .font(WetoTokens.caption)
                    .foregroundStyle(WetoTokens.faint.resolve(scheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            lastAnswer(row.last)

            Toggle("Использовать \(row.name)", isOn: Binding(
                get: { row.isEnabled },
                set: { model.setEnabled($0, id: row.id) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(WetoTokens.violet.resolve(scheme))
            .disabled(row.isLocked)
            .help(row.isLocked ? IPServicesCardText.lastActive : "")

            if row.isRemovable {
                WetoDeleteRowAction(label: "Удалить сервис \(row.name)", hint: "Удалить сервис") {
                    model.remove(id: row.id)
                }
            } else {
                // У встроенного корзины нет; место то же, чтобы тумблеры стояли на одной вертикали.
                WetoDeleteRowAction(label: "", hint: "") {}
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func lastAnswer(_ last: IPServiceRow.Last?) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            switch last {
            case .address(let address, let milliseconds):
                Text(address)
                    .font(WetoTokens.data)
                    .foregroundStyle(WetoTokens.dim.resolve(scheme))
                if let milliseconds {
                    Text("\(milliseconds) мс")
                        .font(WetoTokens.data)
                        .foregroundStyle(WetoTokens.faint.resolve(scheme))
                }
            case .silent:
                Text("нет ответа")
                    .font(WetoTokens.data)
                    .foregroundStyle(WetoTokens.amber.resolve(scheme))
            case nil:
                EmptyView()
            }
        }
        .frame(width: Self.lastAnswerWidth, alignment: .trailing)
    }

    private var consentRow: some View {
        WetoRow {
            HStack(spacing: WetoTokens.space2) {
                Text("Согласие")
                    .font(WetoTokens.label)
                    .foregroundStyle(WetoTokens.ink.resolve(scheme))
                WetoHint(IPServicesCardText.consentHint)
            }

            Spacer(minLength: 0)

            Text(model.consentText)
                .font(WetoTokens.value)
                .foregroundStyle(WetoTokens.dim.resolve(scheme))
        }
    }

    // MARK: - Форма добавления

    private var addRow: some View {
        let form = Bindable(model)
        return WetoRow {
            TextField("", text: form.url, prompt: Text("URL сервиса адреса"))
                .textFieldStyle(WetoFieldStyle())
                .labelsHidden()
                .wetoFieldHint(IPServicesCardText.urlHint, fieldText: model.url)
                .onSubmit { startCheck() }

            Button { startCheck() } label: {
                HStack(spacing: WetoTokens.space2) {
                    if model.isChecking {
                        ProgressView()
                            .controlSize(.small)
                            .environment(\.colorScheme, .dark)
                    }
                    Text("Проверить")
                }
            }
            .buttonStyle(WetoPillButtonStyle(.primary))
            .disabled(!model.canCheck)
        }
    }

    private func startCheck() {
        Task { await model.check() }
    }

    /// Подписи строк с полем и с заголовками — одна колонка: поля начинаются с одной вертикали.
    private var jsonFieldLabel: some View {
        HStack(spacing: WetoTokens.space2) {
            Text("Поле JSON")
                .font(WetoTokens.label)
                .foregroundStyle(WetoTokens.ink.resolve(scheme))
            WetoHint(IPServicesCardText.jsonFieldHint)
        }
    }

    private var headerLabel: some View {
        Text("Заголовок")
            .font(WetoTokens.label)
            .foregroundStyle(WetoTokens.ink.resolve(scheme))
    }

    private func labelColumn<Label: View>(@ViewBuilder _ label: () -> Label) -> some View {
        ZStack(alignment: .leading) {
            // Копии только задают ширину колонки: ни VoiceOver, ни фокус их видеть не должны.
            jsonFieldLabel.hidden().accessibilityHidden(true)
            headerLabel.hidden().accessibilityHidden(true)
            label()
        }
        .fixedSize()
        .padding(.trailing, WetoTokens.space5 - WetoTokens.space3)
    }

    private var form: some View {
        let form = Bindable(model)
        return VStack(spacing: 0) {
            WetoRow {
                labelColumn { jsonFieldLabel }
                TextField("", text: form.field, prompt: Text("data.ip"))
                    .textFieldStyle(WetoFieldStyle())
                    .labelsHidden()
            }

            ForEach(form.headers) { $header in
                headerRow($header)
            }

            WetoRow {
                Button("Добавить заголовок") { model.addHeader() }
                    .buttonStyle(WetoTextLinkButtonStyle())
                Spacer(minLength: 0)
            }

            if let result = model.result { resultBlock(result) }
        }
    }

    private func headerRow(_ header: Binding<IPServicesCardModel.HeaderDraft>) -> some View {
        WetoRow {
            labelColumn { headerLabel }

            TextField("", text: header.name, prompt: Text("X-Api-Key"))
                .textFieldStyle(WetoFieldStyle())
                .labelsHidden()
                .frame(width: Self.headerNameWidth)

            Group {
                if header.wrappedValue.secret {
                    SecureField("", text: header.value, prompt: Text("Значение"))
                } else {
                    TextField("", text: header.value, prompt: Text("Значение"))
                }
            }
            .textFieldStyle(WetoFieldStyle())
            .labelsHidden()

            WetoIconToggle(
                isOn: header.secret,
                offSymbol: "lock.open",
                onSymbol: "lock",
                label: IPServicesCardText.secretLockHint
            )

            WetoDeleteRowAction(label: "Удалить заголовок", hint: "Удалить заголовок") {
                model.removeHeader(id: header.wrappedValue.id)
            }
        }
    }

    @ViewBuilder
    private func resultBlock(_ result: IPServiceTestResult) -> some View {
        WetoRow {
            Text("Ответ")
                .font(WetoTokens.label)
                .foregroundStyle(WetoTokens.ink.resolve(scheme))

            Spacer(minLength: 0)

            Text(result.meta)
                .font(WetoTokens.data)
                .foregroundStyle(WetoTokens.faint.resolve(scheme))
        }

        if let body = result.body {
            WetoResponseBlock(text: body, highlight: result.highlight)
                .padding(.top, WetoTokens.space1)
        }

        WetoRow {
            WetoNote(result.text, tone: result.tone)
        }

        saveRow
    }

    private var saveRow: some View {
        let form = Bindable(model)
        return WetoRow {
            TextField("", text: form.name, prompt: Text("Название"))
                .textFieldStyle(WetoFieldStyle())
                .labelsHidden()
                .onSubmit { model.save() }

            Button("Отменить") { model.cancel() }
                .buttonStyle(WetoPillButtonStyle(.ghost))

            Button("Сохранить") { model.save() }
                .buttonStyle(WetoPillButtonStyle(.primary))
                .disabled(!model.canSave)
        }
    }
}

import SwiftUI

/// Ссылка-кнопка: второстепенное действие внутри формы, не похожее на кнопку-пилюлю
/// («Добавить заголовок»). Цвет `violet`, текст как у названия пункта.
public struct WetoTextLinkButtonStyle: ButtonStyle {

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(WetoTokens.label)
            .foregroundStyle(WetoTokens.violet.resolve(scheme))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// Иконка-переключатель без фона: «секретное значение» у заголовка. Выключена —
/// `faint`, включена — `violet`. Подпись нужна всегда: по иконке одной смысл не читается.
public struct WetoIconToggle: View {

    private let isOn: Binding<Bool>
    private let offSymbol: String
    private let onSymbol: String
    private let label: String

    @Environment(\.colorScheme) private var scheme

    public init(isOn: Binding<Bool>, offSymbol: String, onSymbol: String, label: String) {
        self.isOn = isOn
        self.offSymbol = offSymbol
        self.onSymbol = onSymbol
        self.label = label
    }

    public var body: some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Image(systemName: isOn.wrappedValue ? onSymbol : offSymbol)
                .font(.system(size: 15))
                .foregroundStyle(
                    (isOn.wrappedValue ? WetoTokens.violet : WetoTokens.faint).resolve(scheme)
                )
                .padding(WetoTokens.space1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn.wrappedValue ? [.isSelected] : [])
        .help(label)
    }
}

/// Строка вывода под формой: одна фраза цветом исхода. Цвет не единственный носитель
/// смысла — сам текст говорит то же. Тон — тот же `StatusTone`, что у щита:
/// зелёный — совпало, янтарный — годно с оговоркой или повод поправить, красный — отказ.
public struct WetoNote: View {

    private let text: String
    private let tone: StatusTone

    @Environment(\.colorScheme) private var scheme

    public init(_ text: String, tone: StatusTone) {
        self.text = text
        self.tone = tone
    }

    public var body: some View {
        Text(text)
            .font(WetoTokens.caption.weight(.medium))
            .foregroundStyle(tone.color.resolve(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

/// Блок сырого ответа сервиса: моноширинный, на утопленной поверхности, до `maxHeight`,
/// дальше прокрутка. Найденный адрес выделен, чтобы было видно, откуда он взят.
public struct WetoResponseBlock: View {

    /// Выше блок не растёт: ответ в сотни строк прокручивается, а не раздвигает карточку.
    public static let maxHeight: CGFloat = 120

    private let text: String
    private let highlight: String?

    @State private var contentHeight: CGFloat = 0
    @Environment(\.colorScheme) private var scheme

    public init(text: String, highlight: String?) {
        self.text = text
        self.highlight = highlight
    }

    /// Первое вхождение адреса в тело; `nil` — адрес не задан или в теле его нет.
    public static func highlightRange(of address: String?, in text: String) -> Range<String.Index>? {
        guard let address, !address.isEmpty else { return nil }
        return text.range(of: address)
    }

    private var attributed: AttributedString {
        var result = AttributedString(text)
        if let range = Self.highlightRange(of: highlight, in: text),
           let marked = Range(range, in: result) {
            result[marked].backgroundColor = WetoTokens.violet.resolve(scheme).opacity(0.28)
            result[marked].foregroundColor = WetoTokens.ink.resolve(scheme)
        }
        return result
    }

    public var body: some View {
        ScrollView(.vertical) {
            Text(attributed)
                .font(WetoTokens.caption.monospaced())
                .foregroundStyle(WetoTokens.dim.resolve(scheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11)
                .padding(.vertical, WetoTokens.space3)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollIndicators(.automatic)
        .frame(height: min(max(contentHeight, 1), Self.maxHeight))
        .background(
            RoundedRectangle(cornerRadius: WetoTokens.radiusPill, style: .continuous)
                .fill(WetoTokens.sunk.resolve(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: WetoTokens.radiusPill, style: .continuous)
                .strokeBorder(WetoTokens.sunkLine.resolve(scheme), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: WetoTokens.radiusPill, style: .continuous))
    }
}

/// Архитектура процессора, под которую собрана эта копия weto.
/// Строки совпадают с `uname -m`: так же называются Intel- и arm64-ассеты релиза.
public enum MacArchitecture: String, Equatable, Sendable {
    case arm64
    case x86_64

    /// Определяется при компиляции: бинарник универсальным не бывает, пакет и архив
    /// терминальной версии собираются отдельно под каждую архитектуру.
    public static var current: MacArchitecture {
        #if arch(x86_64)
        return .x86_64
        #else
        return .arm64
        #endif
    }
}

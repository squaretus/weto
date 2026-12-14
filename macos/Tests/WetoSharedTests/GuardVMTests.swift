import XCTest
@testable import WetoShared
import WetoCore
import WetoSystem

/// Снимок сети, который тест умеет менять на ходу: сеть под охраной живая,
/// и половина случаев — как раз про её изменение.
private final class StubSnapshotReader: NetworkSnapshotReading, @unchecked Sendable {
    var snapshotValue: NetworkSnapshot

    init(snapshotValue: NetworkSnapshot) { self.snapshotValue = snapshotValue }

    func snapshot() -> NetworkSnapshot { snapshotValue }
}

/// Отчёт, чей вердикт равен заданному: тестам охраны важен именно вердикт,
/// а разбор по сервисам проверяется в `GeoProbeTests` и `StatusPresentationTests`.
/// Трассы у заглушки настоящие по форме: журнал берёт их из отчёта, и без них
/// проверялась бы половина пути.
private func stubTraces(ip: String?, country: String?) -> [GeoServiceTrace] {
    [
        GeoServiceTrace(
            service: "ipinfo",
            url: "https://api.ipinfo.io/lite/me",
            httpStatus: 200,
            durationMilliseconds: 42,
            body: #"{"ip":"\#(ip ?? "")","country_code":"\#(country ?? "")"}"#
        )
    ]
}

private func stubReport(_ outcome: GeoOutcome) -> GeoProbeReport {
    switch outcome {
    case .resolved(let reading):
        return GeoProbeReport(
            ip: reading.ip,
            ipinfo: .answered(reading.primaryCountry),
            confirmation: reading.confirmedCountry.map { .answered($0) } ?? .failed(.unreachable),
            confirmSource: reading.confirmSource,
            hasNetworkPath: true,
            checkedAt: Date(),
            traces: stubTraces(ip: reading.ip, country: reading.primaryCountry)
        )
    case .degraded(let previous, let detail):
        // Ровно та форма, которую даёт резервный путь пробы: ipinfo молчит,
        // адрес назвал резервный сервис.
        return GeoProbeReport(
            ip: previous.ip,
            ipinfo: .failed(.other(detail)),
            confirmation: previous.confirmedCountry.map { .answered($0) } ?? .failed(.unreachable),
            confirmSource: .geojs,
            hasNetworkPath: true,
            checkedAt: Date()
        )
    case .unavailable(let detail):
        return GeoProbeReport(
            ip: nil,
            ipinfo: .failed(.other(detail)),
            confirmation: .notRequested,
            confirmSource: nil,
            hasNetworkPath: true,
            checkedAt: Date()
        )
    case .addressChanged:
        // Не форма ответа пробы: `addressChanged` синтезирует сам `GuardController`
        // из молчания ipinfo и ответа резервного сервиса. Стаб его не производит.
        fatalError("addressChanged не бывает сырым ответом пробы")
    }
}

private actor StubGeoProbe: GeoProbing {
    private let report: GeoProbeReport
    private var callCount = 0

    init(_ outcome: GeoOutcome) { self.report = stubReport(outcome) }

    func probe() async -> GeoProbeReport {
        callCount += 1
        return report
    }

    func calls() -> Int { callCount }
}

/// Сервисы адреса: тест задаёт, что они ответят, и считает обращения.
/// По умолчанию все активные называют адрес, который называет и `geoOutcome()`.
private final class StubIPChecker: IPChecking, @unchecked Sendable {

    enum Mode {
        /// Все активные сервисы называют один адрес.
        case address(String)
        /// Имя сервиса → адрес или `nil` — промолчал.
        case byName([String: String?])
        case silent
    }

    private let lock = NSLock()
    private var current: Mode
    private var count = 0

    init(_ mode: Mode = .address("203.0.113.28")) { current = mode }

    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

    private func countCall() -> Mode {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return current
    }

    func check(_ requests: [IPServiceRequest]) async -> [IPServiceReading] {
        let mode = countCall()
        return requests.map { request in
            let address: String?
            switch mode {
            case .address(let value): address = value
            case .byName(let table): address = table[request.name] ?? nil
            case .silent: address = nil
            }
            let answer: IPServiceAnswer = address.map { .address($0) } ?? .failure(.transport("таймаут запроса"))
            return IPServiceReading(
                id: request.id, name: request.name, answer: answer,
                trace: GeoServiceTrace(
                    service: request.name, url: request.url, httpStatus: address == nil ? nil : 200,
                    durationMilliseconds: 12, body: address.map { #"{"ip":"\#($0)"}"# },
                    failure: address == nil ? "таймаут запроса" : nil
                )
            )
        }
    }
}

/// Проба, которую тест держит на паузе: позволяет наблюдать состояние охраны
/// именно в окне ожидания гео-вердикта и решать, какая из проб вернёт результат.
private actor DelayedGeoProbe: GeoProbing {
    private var startedCalls = 0
    private var pending: [CheckedContinuation<GeoProbeReport, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func probe() async -> GeoProbeReport {
        startedCalls += 1
        for waiter in startWaiters { waiter.resume() }
        startWaiters = []
        return await withCheckedContinuation { pending.append($0) }
    }

    func waitUntilStarted(atLeast count: Int = 1) async {
        while startedCalls < count {
            await withCheckedContinuation { startWaiters.append($0) }
        }
    }

    func resumeFirst(with outcome: GeoOutcome) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(returning: stubReport(outcome))
    }

    func starts() -> Int { startedCalls }
}

private struct StubLocator: ProcessLocating {
    let bundlePaths: [String: String]
    let processes: [ProcessSnapshot]

    func bundlePath(forBundleID bundleID: String) -> String? { bundlePaths[bundleID] }
    func allProcesses(includeArguments: Bool) -> [ProcessSnapshot] { processes }
}

private final class MutableLocator: ProcessLocating, @unchecked Sendable {
    let bundlePaths: [String: String]
    private let lock = NSLock()
    private var stored: [ProcessSnapshot]

    /// Мир меняют и тест, и ввод `fg` со своего потока.
    var processes: [ProcessSnapshot] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    init(bundlePaths: [String: String], processes: [ProcessSnapshot]) {
        self.bundlePaths = bundlePaths
        self.stored = processes
    }

    /// SIGCONT дошёл. Передний план не трогает: его мог уже вернуть ввод `fg`, идущий своим
    /// потоком, и порядок этих двух событий не должен влиять на исход.
    func markAllRunning() {
        lock.lock()
        stored = stored.map { process in
            ProcessSnapshot(
                pid: process.pid, parentPID: process.parentPID, executablePath: process.executablePath,
                arguments: process.arguments, processGroup: process.processGroup,
                terminalForegroundGroup: process.terminalForegroundGroup,
                terminalDevice: process.terminalDevice, isStopped: false
            )
        }
        lock.unlock()
    }

    func bundlePath(forBundleID bundleID: String) -> String? { bundlePaths[bundleID] }
    func allProcesses(includeArguments: Bool) -> [ProcessSnapshot] { processes }
}

/// Считает обходы процессов и то, запрашивался ли argv.
private final class CountingLocator: ProcessLocating, @unchecked Sendable {
    let bundlePaths: [String: String]
    let processes: [ProcessSnapshot]

    private let lock = NSLock()
    private var scans = 0
    private var argumentRequests: [Bool] = []

    init(bundlePaths: [String: String], processes: [ProcessSnapshot]) {
        self.bundlePaths = bundlePaths
        self.processes = processes
    }

    func bundlePath(forBundleID bundleID: String) -> String? { bundlePaths[bundleID] }

    func allProcesses(includeArguments: Bool) -> [ProcessSnapshot] {
        lock.lock()
        scans += 1
        argumentRequests.append(includeArguments)
        lock.unlock()
        return processes
    }

    var scanCount: Int {
        lock.lock(); defer { lock.unlock() }
        return scans
    }

    var argumentsRequested: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return argumentRequests
    }
}

/// Резолвер, которому можно переставить путь цели: так выглядит обновление
/// инструмента, у которого в пути стоит номер версии.
private final class StubResolver: TargetResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    init(mapping: [String: String]) { self.storage = mapping }

    var mapping: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func point(_ entry: String, to path: String) {
        lock.lock(); storage[entry] = path; lock.unlock()
    }

    func resolve(_ entry: String) -> TargetRule? {
        guard let path = mapping[entry] else { return nil }
        let kind: TargetKind = path.hasSuffix(".app")
            ? .appBundle
            : (path.hasSuffix(".js") ? .script : .binary)
        return TargetRule(entry: entry, displayName: entry, kind: kind, path: path)
    }
}

private final class SpySignaler: ProcessSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(signal: ProcessSignal, pids: [Int32])] = []
    private var errors: [Int32: Int32] = [:]

    /// Все партии сигналов по порядку: пауза, продолжение и завершение — разные
    /// новости, и тест обязан их различать.
    var batches: [(signal: ProcessSignal, pids: [Int32])] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    /// Пакеты, отправленные `.kill`: их смотрят тесты, где судьба целей решена
    /// доказательством, а не паузой.
    var killedBatches: [[Int32]] {
        lock.lock(); defer { lock.unlock() }
        return stored.filter { $0.signal == .kill }.map(\.pids)
    }

    /// Ответ «ядра» на сигнал: тест, которому важно, что процесс после SIGCONT
    /// пошёл, меняет здесь обход.
    var onSend: ((ProcessSignal, [Int32]) -> Void)?

    func setError(_ code: Int32, forPID pid: Int32) {
        lock.lock(); errors[pid] = code; lock.unlock()
    }

    func send(_ signal: ProcessSignal, to pids: [Int32]) -> [SignalResult] {
        lock.lock()
        stored.append((signal: signal, pids: pids))
        let snapshot = errors
        let reaction = onSend
        lock.unlock()
        reaction?(signal, pids)
        return pids.map { SignalResult(pid: $0, errorCode: snapshot[$0]) }
    }
}

private final class SpyNotifier: GuardNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var kills: [String] = []
    private var backgroundedTargets: [String] = []

    var terminated: [String] {
        lock.lock(); defer { lock.unlock() }
        return kills
    }

    /// Цели, ушедшие в фон под паузой: им нужен `fg`, и об этом обязано прийти
    /// уведомление — иначе процесс просто «пропал».
    var backgrounded: [String] {
        lock.lock(); defer { lock.unlock() }
        return backgroundedTargets
    }

    func notifyTerminated(reasonText: String, killedCount: Int) {
        lock.lock(); kills.append(reasonText); lock.unlock()
    }

    func notifyBackgrounded(targetName: String) {
        lock.lock(); backgroundedTargets.append(targetName); lock.unlock()
    }
}

/// Учёт, чей файл не прочитался: единственный способ проверить, что признак порчи
/// не тонет молча, — граница хранилища.
private final class CorruptedStoppedLedger: StoppedLedgerPersisting, @unchecked Sendable {
    func load() -> StoppedLedgerReadout { .corrupted }
    func save(_ entries: [StoppedProcess]) {}
}

/// Кого попросили показать терминал: граница активации чужого окна.
private final class FakeTerminalModes: TerminalModeKeeping, @unchecked Sendable {
    private let lock = NSLock()
    private var restores = 0
    var restored: Int { lock.lock(); defer { lock.unlock() }; return restores }

    func capture(device: Int32) -> Result<TerminalMode, TerminalModeError> {
        .success(TerminalMode(device: device, path: "/dev/ttys007", attributes: Data([1])))
    }

    func restore(_ mode: TerminalMode) -> Result<Void, TerminalModeError> {
        lock.lock(); restores += 1; lock.unlock()
        return .success(())
    }
}

private final class FakeTerminalReturner: TerminalForegroundReturning, @unchecked Sendable {
    struct Call { let target: Int32; let shell: Int32; let usingAutomation: Bool }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let result: Result<Void, TerminalReturnError>
    var onReturn: (() -> Void)?

    init(result: Result<Void, TerminalReturnError> = .success(())) { self.result = result }

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }

    func returnToForeground(
        target: ProcessSnapshot, shell: ProcessSnapshot, processes: [ProcessSnapshot], usingAutomation: Bool
    ) -> Result<Void, TerminalReturnError> {
        lock.lock()
        recorded.append(Call(target: target.pid, shell: shell.pid, usingAutomation: usingAutomation))
        lock.unlock()
        onReturn?()
        return result
    }
}

private final class SpyTerminalLocator: TerminalLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Int32] = []

    var asked: [Int32] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func activateTerminal(owning pid: Int32, in processes: [ProcessSnapshot]) -> Bool {
        lock.lock(); stored.append(pid); lock.unlock()
        return true
    }
}

/// Часы под управлением теста: потолок паузы считается по времени, а не по числу тактов.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func advance(by interval: TimeInterval) {
        lock.lock(); value = value.addingTimeInterval(interval); lock.unlock()
    }
}

private final class ManualEventSource: NetworkEventSourcing, @unchecked Sendable {
    private(set) var stopped = false
    private var handler: (@Sendable (GuardTrigger) -> Void)?

    func start(handler: @escaping @Sendable (GuardTrigger) -> Void) { self.handler = handler }
    func stop() { stopped = true; handler = nil }
    var isListening: Bool { handler != nil }
}

@MainActor
final class GuardVMTests: XCTestCase {

    private let targetBundleID = "com.example.target"
    private let targetPath = "/Applications/Target.app"

    /// Выбранное VPN-приложение — такая же цель по форме: bundle ID и путь.
    private let vpnAppID = "su.ffg.happ"
    private let vpnAppPath = "/Applications/Happ.app"

    /// Процессы машины: цель, её потомок, чужое приложение и живой VPN-клиент.
    private var defaultProcesses: [ProcessSnapshot] {
        [
            .init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target"),
            .init(
                pid: 501,
                executablePath: "\(targetPath)/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
            ),
            .init(pid: 900, executablePath: "/Applications/Other.app/Contents/MacOS/Other"),
            .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
    }

    /// Тот же набор, но VPN-клиент закрыт.
    private var processesWithoutVPNApp: [ProcessSnapshot] {
        defaultProcesses.filter { $0.pid != 700 }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "com.weto.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    private func healthySnapshot() -> NetworkSnapshot {
        NetworkSnapshot(outgoing: OutgoingRoute(interface: "utun6", address: "198.18.0.1"))
    }

    /// Трафик ушёл мимо туннеля — для отпечатка это другое состояние сети.
    private func directSnapshot() -> NetworkSnapshot {
        NetworkSnapshot(outgoing: OutgoingRoute(interface: "en0", address: "192.168.0.100"))
    }

    private func geoOutcome(primary: String = "KZ", confirmed: String? = "KZ") -> GeoOutcome {
        .resolved(GeoReading(
            ip: "203.0.113.28",
            primaryCountry: primary,
            confirmedCountry: confirmed,
            confirmSource: confirmed == nil ? nil : .freeipapi
        ))
    }

    private struct Harness {
        let vm: GuardVM
        let signaler: SpySignaler
        let probe: StubGeoProbe
        let notifier: SpyNotifier
        let events: ManualEventSource
        let settings: SettingsStore
        let log: EventLogStore
        let network: StubSnapshotReader
        let resolver: StubResolver
        let checker: StubIPChecker
    }

    private func makeHarness(
        snapshot: NetworkSnapshot,
        geo: GeoOutcome,
        enabled: Bool = true,
        processes: [ProcessSnapshot]? = nil,
        executables: [String] = [],
        checker: StubIPChecker = StubIPChecker(),
        now: @escaping () -> Date = Date.init
    ) -> Harness {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = enabled
        settings.vpnAppRule = vpnAppID
        settings.blockedCountryCodes = ["RU"]
        settings.targets = [targetBundleID]
        settings.targets += executables

        let signaler = SpySignaler()
        let probe = StubGeoProbe(geo)
        let notifier = SpyNotifier()
        let events = ManualEventSource()
        let log = EventLogStore(storage: InMemoryEventLog())
        let network = StubSnapshotReader(snapshotValue: snapshot)
        let resolver = StubResolver(mapping: [
            targetBundleID: targetPath,
            vpnAppID: vpnAppPath,
            "nano": "/usr/bin/pico",
            "qwen": "/opt/homebrew/lib/qwen/cli.js",
        ])

        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: network,
            geoProbe: probe,
            ipChecker: checker,
            locator: StubLocator(
                bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
                processes: processes ?? defaultProcesses
            ),
            resolver: resolver,
            signaler: signaler,
            ledger: StoppedLedger(storage: InMemoryStoppedLedger()),
            notifier: notifier,
            events: events,
            debounceInterval: 0.01,
            now: now
        )

        return Harness(vm: vm, signaler: signaler, probe: probe, notifier: notifier,
                       events: events, settings: settings, log: log, network: network,
                       resolver: resolver, checker: checker)
    }

    private struct DelayedHarness {
        let vm: GuardVM
        let signaler: SpySignaler
        let probe: DelayedGeoProbe
        let notifier: SpyNotifier
        let settings: SettingsStore
        let log: EventLogStore
        let network: StubSnapshotReader
        let checker: StubIPChecker
    }

    private func makeDelayedHarness(
        snapshot: NetworkSnapshot,
        checker: StubIPChecker = StubIPChecker(),
        checkLog: CheckLogStore = CheckLogStore(storage: InMemoryCheckLog()),
        now: @escaping () -> Date = Date.init,
        processes: [ProcessSnapshot]? = nil,
        executables: [String] = [],
        ledger: StoppedLedger? = nil,
        locator: ProcessLocating? = nil,
        terminalLocator: TerminalLocating = TerminalLocator(),
        terminalModes: TerminalModeKeeping = TerminalModeKeeper(),
        terminalReturner: TerminalForegroundReturning = TerminalForegroundReturner(allowsAutomation: false)
    ) -> DelayedHarness {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.blockedCountryCodes = ["RU"]
        settings.targets = [targetBundleID]
        settings.targets += executables

        let signaler = SpySignaler()
        let probe = DelayedGeoProbe()
        let notifier = SpyNotifier()
        let log = EventLogStore(storage: InMemoryEventLog())
        let network = StubSnapshotReader(snapshotValue: snapshot)

        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            checkLog: checkLog,
            snapshotReader: network,
            geoProbe: probe,
            ipChecker: checker,
            locator: locator ?? StubLocator(
                bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
                processes: processes ?? defaultProcesses
            ),
            resolver: StubResolver(mapping: [
                targetBundleID: targetPath,
                vpnAppID: vpnAppPath,
                "nano": "/usr/bin/pico",
            ]),
            signaler: signaler,
            ledger: ledger ?? StoppedLedger(storage: InMemoryStoppedLedger()),
            terminalLocator: terminalLocator,
            terminalModes: terminalModes,
            terminalReturner: terminalReturner,
            notifier: notifier,
            events: ManualEventSource(),
            debounceInterval: 0,
            now: now
        )

        return DelayedHarness(
            vm: vm, signaler: signaler, probe: probe, notifier: notifier,
            settings: settings, log: log, network: network, checker: checker
        )
    }

    /// Выход через `utun5` — тот, на котором сняты оба эпизода из журнала владельца.
    private func utun5Snapshot() -> NetworkSnapshot {
        NetworkSnapshot(outgoing: OutgoingRoute(interface: "utun5", address: "198.18.0.1"))
    }

    /// Даёт отменённым задачам добежать до своих проверок, не привязываясь ко времени.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Ставит цели на паузу единственным способом, которым это теперь делается:
    /// одной пробой с плохим результатом.
    ///
    /// Терпимости к молчанию сервисов больше нет — первый же неответ ставит на паузу.
    /// Расписанием, а не кнопкой: кнопка занята индикатором `isProbing`, который гаснет
    /// своей задачей, и второе нажатие подряд может не уйти.
    ///
    /// `startedProbes` — сколько проб уже стартовало до вызова: `DelayedGeoProbe`
    /// считает старты с начала теста.
    @discardableResult
    private func pauseWithABadResult(
        _ h: DelayedHarness,
        after startedProbes: Int,
        answering outcome: GeoOutcome = .unavailable("таймаут запроса")
    ) async -> Int {
        // Сервисы адреса молчат: проба ipinfo идёт каждый раз, а не только на новый адрес.
        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: startedProbes + 1)
        await h.probe.resumeFirst(with: outcome)
        await h.vm.awaitPendingProbe()
        return startedProbes + 1
    }

    /// Такт охраны не имеет права отменять пробу, которая ещё в полёте.
    ///
    /// Пока вердикт несвеж, каждый такт заново объявляет fail-closed и запускает
    /// пробу, снимая предыдущую. Такт идёт раз в секунду, а запрос к ipinfo с его
    /// таймаутом в пять — на медленном канале проба не успевает ответить никогда,
    /// и вердикт не приходит вовсе: ни сам по себе, ни по кнопке. Снаружи это
    /// выглядит как «нажал пять раз, запрос так и не ушёл».
    func test_a_tick_does_not_cancel_the_probe_in_flight() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")

        // Секунда прошла, охрана сделала штатный такт — проба всё ещё в полёте.
        h.vm.handle(.tick)
        await settle()

        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        let starts = await h.probe.starts()
        XCTAssertEqual(
            starts, 1,
            "такт запустил вторую пробу поверх летящей: первая отменена, запрос выброшен"
        )
        XCTAssertEqual(h.vm.phase.title, "На страже", "ответ пробы обязан примениться")
    }

    /// То же про кнопку: пользователь нажал, запрос ушёл, и следующий такт
    /// не должен его снимать.
    func test_a_tick_does_not_cancel_the_probe_requested_by_the_button() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.recheckNow()
        await h.probe.waitUntilStarted()

        h.vm.handle(.tick)
        await settle()

        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        XCTAssertEqual(h.vm.phase.title, "На страже", "проверка по кнопке обязана доехать")
    }

    /// Ответ пробы про прежний путь нельзя применять к новому.
    ///
    /// Раньше от этого спасала отмена: смена пути шла тиком, тик снимал летящую
    /// пробу. Отмену убрали — значит несовпадение отпечатка обязано отсекать
    /// ответ явно, иначе цели открываются на чужих показаниях.
    func test_an_answer_about_the_previous_path_is_not_applied_to_the_new_one() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()

        // Пока проба летела, трафик поехал мимо туннеля.
        h.network.snapshotValue = directSnapshot()
        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        XCTAssertEqual(
            h.vm.phase.title, "Проверяю выход",
            "безопасный ответ про прежний выход не открывает цели на новом"
        )
    }

    /// Холодный старт про выход не знает ничего: цели стоят, пока проба не ответит,
    /// и отсчёт до потолка идёт от старта.
    func test_start_pauses_targets_while_the_initial_probe_is_suspended() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.start()
        await h.probe.waitUntilStarted()

        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
        XCTAssertEqual(h.vm.phase.action, .pause)
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop], "цели встали до ответа пробы")
        XCTAssertNotNil(h.vm.pauseDeadline, "отсчёт до завершения идёт со старта")

        // Неответ цели не возвращает и не завершает: они стоят дальше.
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.signaler.batches.first?.signal, .stop)
        XCTAssertEqual(h.signaler.batches.first?.pids, [500, 501])
        XCTAssertTrue(h.signaler.killedBatches.isEmpty, "ни одного SIGKILL без доказательства")
        h.vm.stop()
    }

    /// Нажатие, не пославшее запроса, обязано оставить след.
    ///
    /// Журнал завершений про это молчит: проверка, не породившая завершения,
    /// записи не заводит. Снаружи «нажал пять раз, и ничего» неотличимо
    /// от «кнопка сломана» — отличает только журнал проверок.
    func test_a_press_while_a_probe_is_in_flight_is_recorded() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)

        h.vm.recheckNow()
        await h.probe.waitUntilStarted()

        h.vm.recheckNow()
        h.vm.recheckNow()
        await settle()

        let skipped = checks.all.filter { $0.outcome == .skippedProbeInFlight }
        XCTAssertEqual(skipped.count, 2, "оба холостых нажатия записаны")
        XCTAssertEqual(skipped.first?.trigger, .manual)
        XCTAssertEqual(
            skipped.first?.fingerprint, healthySnapshot().verdictFingerprint,
            "запись называет выход, на котором нажимали"
        )
    }

    /// Обновление цели само по себе никого не закрывает.
    ///
    /// Путь у claude и codex содержит номер версии, и обновление меняет его
    /// целиком. Правило переезжает на новую версию само, но переезд — это смена
    /// пути, а не смена вердикта: ревизию конфигурации он не поднимает
    /// и отпечаток сети не трогает. Иначе каждое обновление инструмента убивало
    /// бы его же сеанс.
    func test_updating_a_target_binary_kills_nothing() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "KZ", confirmed: "KZ"))

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        let killsBefore = h.signaler.killedBatches.count

        // Инструмент обновился: путь цели поменялся целиком.
        h.resolver.point(targetBundleID, to: "\(targetPath)-2.1.251")
        for _ in 0..<5 { h.vm.handle(.tick) }
        await settle()

        XCTAssertEqual(h.vm.phase.title, "На страже", "вердикт не трогается")
        XCTAssertEqual(
            h.signaler.killedBatches.count, killsBefore,
            "обновление цели — не повод завершать её сеанс"
        )
    }

    /// Проба по кнопке не уступает автоматической.
    ///
    /// Нажатие создаёт пробу, но до своего запроса она доживает не сразу — между
    /// созданием и стартом есть точка подвеса. Любой автоматический повод,
    /// пришедший в этот зазор, снимал её, и она возвращалась по проверке отмены:
    /// ни запроса, ни ошибки, ни записи в журнале. Снаружи это ровно «нажал
    /// проверку и получил ничего».
    func test_an_automatic_probe_does_not_displace_the_one_requested_by_the_button() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)

        h.vm.recheckNow()
        // Расписание подошло ровно в зазор — проба по кнопке ещё не стартовала.
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted()

        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        XCTAssertFalse(
            checks.all.filter { $0.trigger == .manual }.isEmpty,
            "нажатие обязано оставить след: запрос ушёл, был отбит или отброшен"
        )
    }

    /// Автоматические поводы пропускают пробу каждый такт — и в журнал это
    /// не идёт. Иначе за пять секунд ожидания ipinfo они вытеснили бы
    /// из полусотни записей ровно ту, ради которой журнал и ведётся.
    func test_automatic_triggers_do_not_flood_the_check_log_with_skips() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()

        for _ in 0..<10 { h.vm.handle(.tick) }
        await settle()

        XCTAssertTrue(
            checks.all.allSatisfy { $0.outcome != .skippedProbeInFlight },
            "пропуски автоматических поводов — рабочее состояние, а не событие"
        )
    }

    /// Остановленная охрана не оживает от ответа пробы, которая была в полёте.
    ///
    /// `stop()` снимает задачу пробы, но запрос к ipinfo уже ушёл. Применить его
    /// ответ значило бы заново поднять сторожевой таймер у выключённого приложения.
    func test_a_probe_answering_after_stop_does_not_revive_the_guard() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")

        h.vm.stop()
        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        // Остановка гасит и фазу: цели возобновлены, и отсчёт до потолка считать
        // больше некому. Применённый ответ дал бы «На страже» и показания на экране —
        // ни того, ни другого быть не должно.
        XCTAssertEqual(h.vm.phase.title, "Охрана выключена", "остановленная охрана фазу за собой не тянет")
        XCTAssertNil(h.vm.pauseDeadline, "стоящих целей нет — нет и отсчёта")
        XCTAssertNil(
            h.vm.lastReading,
            "ответ после остановки к состоянию не применяется"
        )
    }

    /// Состоявшаяся проверка пишется с трассами сервисов и длительностью:
    /// по ним видно, ушёл ли запрос и что ответили.
    func test_a_completed_check_is_recorded_with_its_traces() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)

        h.vm.recheckNow()
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await settle()

        let answered = checks.all.first { $0.outcome == .answered }
        XCTAssertNotNil(answered, "успешная проверка по кнопке пишется")
        XCTAssertEqual(answered?.trigger, .manual)
        XCTAssertEqual(answered?.ip, "203.0.113.28")
        XCTAssertEqual(answered?.country, "KZ")
        XCTAssertFalse(answered?.services.isEmpty ?? true, "трассы сервисов на месте")
        XCTAssertNotNil(answered?.durationMilliseconds)
    }

    /// Пачка событий сети не плодит проб и не выбрасывает ответ.
    ///
    /// Раньше второе событие снимало первую пробу, и её ответ отбрасывался — так
    /// охрана защищалась от устаревших показаний. Защита оказалась дороже угрозы:
    /// пока вердикт несвеж, события и такты идут непрерывно, и на медленном канале
    /// ответ не доезжал никогда. Теперь пробу никто не снимает, а от чужих показаний
    /// защищает отпечаток — путь тот же, значит ответ про нас, и он применяется.
    func test_a_burst_of_network_events_neither_multiplies_nor_discards_the_probe() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        h.vm.handle(.networkPath)
        h.vm.handle(.networkPath)
        await settle()

        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 1, "пачка событий — одна проба")

        await h.probe.resumeFirst(with: geoOutcome())
        await settle()

        XCTAssertEqual(h.vm.phase.title, "На страже", "путь тот же — ответ про нас")
    }

    func test_old_config_probe_result_is_ignored_after_blacklist_change() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()

        h.settings.blockedIPRangeTexts = ["203.0.113.0/24"]
        await settle()

        await h.probe.resumeFirst(with: geoOutcome())
        await settle()

        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
    }

    /// Whitelist входит в ревизию конфигурации: его правка обязана обесценить
    /// вердикт, полученный до неё, — иначе цели жили бы на устаревшем ответе.
    func test_old_config_probe_result_is_ignored_after_whitelist_change() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()

        h.settings.allowedCountryCodes = ["DE"]
        await settle()

        await h.probe.resumeFirst(with: geoOutcome())
        await settle()

        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
    }

    /// Ужесточение whitelist на работающей цели: страна выхода перестаёт быть
    /// разрешённой, и цель обязана быть завершена, а причина — попасть в журнал
    /// человеческим текстом.
    func test_tightening_the_whitelist_kills_a_running_target() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.settings.allowedCountryCodes = ["DE"]
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.notWhitelistedCountry("KZ")))
        XCTAssertEqual(h.signaler.killedBatches.last, [500, 501])
        // Пауза холодного старта к этому моменту снята вердиктом, и завершение —
        // самостоятельный эпизод со своей причиной, а не исход стояния.
        XCTAssertEqual(h.log.events.first?.kind, .terminated)
        XCTAssertEqual(
            h.log.events.first?.reasonText,
            UnsafeEvidence.notWhitelistedCountry("KZ").displayText
        )
    }

    func test_adding_a_target_while_unsafe_kills_without_waiting_for_tick() {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [
                .init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target"),
                .init(pid: 600, executablePath: "/usr/bin/pico"),
            ]
        )

        h.vm.handle(.networkPath)
        XCTAssertEqual(h.signaler.killedBatches, [[500]])

        h.settings.targets = [targetBundleID, "nano"]

        XCTAssertEqual(
            h.signaler.killedBatches.count, 2,
            "добавленная цель должна быть завершена сразу, а не на следующем тике"
        )
        XCTAssertEqual(h.signaler.killedBatches.last, [500, 600])
    }

    func test_choosing_a_vpn_app_that_is_not_running_kills_immediately() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.settings.vpnAppRule = "com.example.absent"

        XCTAssertEqual(h.vm.phase, .danger(.vpnAppNotRunning))
        XCTAssertFalse(h.signaler.killedBatches.isEmpty)
    }

    func test_routine_tick_keeps_safe_state_while_verdict_is_fresh() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let batchesAfterFirstVerdict = h.signaler.killedBatches.count

        h.vm.handle(.tick)

        XCTAssertEqual(
            h.vm.phase.title, "На страже",
            "штатный тик при неизменном снимке и настройках не обязан ронять цели"
        )
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.signaler.killedBatches.count, batchesAfterFirstVerdict)
    }

    /// Штатный тик — локальная работа: процессы, статус, отпечаток. В сеть он не ходит,
    /// иначе частота опроса системы и частота обращений к чужим сервисам оказываются
    /// одним и тем же числом, и учащение первого жжёт лимиты второго.
    func test_routine_tick_does_not_spend_a_request_while_the_verdict_is_fresh() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let callsAfterVerdict = await h.probe.calls()

        h.vm.handle(.tick)
        await h.vm.awaitPendingProbe()

        let callsAfterTick = await h.probe.calls()
        XCTAssertEqual(callsAfterTick, callsAfterVerdict, "тик в сеть не ходит")
        XCTAssertEqual(h.vm.phase.title, "На страже")
    }

    /// А расписание гео — ходит к сервисам адреса: выход может смениться и на неизменном пути.
    /// ipinfo при этом молчит, пока адрес тот же.
    func test_geo_schedule_asks_the_address_services_again() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let callsAfterVerdict = await h.probe.calls()
        let checksAfterVerdict = h.checker.calls

        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.checker.calls, checksAfterVerdict + 1)
        let callsAfterSchedule = await h.probe.calls()
        XCTAssertEqual(callsAfterSchedule, callsAfterVerdict, "адрес прежний — ipinfo не спрашивается")
    }

    /// Таймаут ipinfo равен периоду расписания, поэтому пробы обязаны не накладываться.
    func test_geo_schedule_does_not_stack_requests_while_one_is_in_flight() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted()
        h.vm.handle(.geoSchedule)
        h.vm.handle(.geoSchedule)
        await settle()

        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 1, "новая проба не стартует, пока прошлая в полёте")
        h.vm.stop()
    }

    /// Второй VPN, живущий рядом, — не событие для охраны.
    ///
    /// Корпоративный клиент рвёт связь и поднимается сам. Носитель трафика при этом
    /// не шелохнулся, значит и вердикт остался в силе: состава интерфейсов
    /// в отпечатке нет вовсе.
    func test_a_foreign_vpn_reconnecting_does_not_touch_the_targets() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let batchesAfterFirstVerdict = h.signaler.killedBatches.count

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun6", address: "198.18.0.1")
        )
        h.vm.handle(.networkPath)

        XCTAssertEqual(
            h.vm.phase.title, "На страже",
            "чужой туннель не повод объявлять подключение непроверенным"
        )
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.signaler.killedBatches.count, batchesAfterFirstVerdict)
    }

    /// Обратная сторона: туннель переподключился и трафик уходит через другой
    /// интерфейс — вердикт обесценен, выход в сеть теперь другой.
    func test_the_tunnel_reconnecting_still_demands_a_new_verdict() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "198.18.0.1")
        )
        h.vm.handle(.networkPath)

        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
    }

    func test_manual_recheck_does_not_kill_targets_on_a_healthy_vpn() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let batchesAfterFirstVerdict = h.signaler.killedBatches.count

        h.vm.recheckNow()

        XCTAssertEqual(
            h.vm.phase.title, "На страже",
            "нажатие кнопки — не повод объявлять подключение непроверенным"
        )
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.signaler.killedBatches.count, batchesAfterFirstVerdict)
    }

    func test_manual_recheck_shows_as_running_until_the_answer_arrives() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.recheckNow()
        await h.probe.waitUntilStarted()

        XCTAssertTrue(h.vm.isProbing)

        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        await settle()

        XCTAssertFalse(h.vm.isProbing)
        h.vm.stop()
    }

    func test_manual_recheck_lifts_the_block_as_soon_as_the_service_answers_again() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён", "неответ — плохой результат, цели встают")

        h.vm.recheckNow()
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(
            h.vm.phase.title, "На страже",
            "восстановившийся сервис снимает блокировку сразу, а не через тик поллинга"
        )
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume])
        h.vm.stop()
    }

    // MARK: - Отказ ipinfo при доказанно том же адресе

    /// Молчание ipinfo — не повод завершать цели, если резервный сервис назвал наш адрес
    /// и он совпал с адресом прошлого вердикта. Тот же адрес — та же страна.
    /// Ровно из-за этого у пользователя умирал `claude` при полностью исправном VPN:
    /// квота подтверждающего сервиса делится с соседями по выходу VPN, и его 429
    /// приходил регулярно.
    func test_silent_ipinfo_with_the_same_address_keeps_the_targets() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")
        let batchesAfterVerdict = h.signaler.batches.count

        // Сервисы адреса молчат, ipinfo называет прежний адрес.
        h.checker.mode = .silent
        h.vm.recheckNow()
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже", "адрес тот же — перепроверять нечего")
        XCTAssertEqual(
            h.vm.statusColor, .yellow,
            "заголовок тот же, что и у полноценного safe, но зелёный тут врал бы"
        )
        XCTAssertEqual(h.vm.phase.action, .run, "цели работают")
        XCTAssertEqual(h.signaler.batches.count, batchesAfterVerdict, "ни паузы, ни завершения")
        h.vm.stop()
    }

    /// Адрес сменился, а страны для него никто не назвал — вердикта нет, и снисхождения тоже:
    /// цели встают немедленно, но не завершаются. Прошлое чтение про новый адрес
    /// не говорит ничего, а значит и доказательством неизменности не является.
    func test_silent_ipinfo_with_a_new_address_pauses_on_the_first_probe() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        // Сервисы адреса назвали новый адрес, а ipinfo молчит.
        h.checker.mode = .address("198.51.100.231")
        h.vm.recheckNow()
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("HTTP 429"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(
            h.vm.phase.title,
            "Выход не подтверждён",
            "новый адрес не наследует страну прошлого"
        )
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop)
        XCTAssertTrue(h.signaler.killedBatches.isEmpty, "смена адреса — не доказательство утечки")
        h.vm.stop()
    }

    /// Молчат оба сервиса — адреса нет вовсе, доказывать нечем.
    ///
    /// Терпимости к молчанию больше нет: она обменивала минуты работы целей
    /// на догадку, что молчание временное. Первая же проба без ответа ставит
    /// на паузу — и ставит, а не завершает.
    func test_the_first_silence_from_both_services_pauses() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        let batchesAfterVerdict = h.signaler.batches.count
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён", "первое же молчание ставит цели")
        XCTAssertEqual(h.signaler.batches.count, batchesAfterVerdict + 1, "ровно один сигнал")
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop)
        XCTAssertTrue(h.signaler.killedBatches.isEmpty, "молчание сервисов не завершает цели")
        h.vm.stop()
    }

    /// Запись эпизода 19:31 несла адрес и страну прошлого вердикта под причиной «таймаут»
    /// без пометки, что это прошлое. Плоские поля не меняем — пометка едет в diagnostics.
    func test_silence_after_a_verdict_marks_the_readings_as_established() async {
        let harness = makeDelayedHarness(snapshot: healthySnapshot())
        harness.vm.start()
        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: geoOutcome())
        await harness.vm.awaitPendingProbe()

        await pauseWithABadResult(harness, after: 1)

        let event = harness.log.events.first
        XCTAssertEqual(event?.ip, "203.0.113.28", "плоские поля остаются прошлым чтением")
        XCTAssertEqual(event?.diagnostics?.verdictOrigin, .established)
    }

    func test_a_fresh_blocked_country_marks_the_readings_as_current() async {
        let harness = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "RU", confirmed: "RU"))
        harness.vm.start()
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(harness.log.events.first?.diagnostics?.verdictOrigin, .current)
    }

    /// Происхождение показаний не приклеивается к следующему эпизоду.
    ///
    /// Прежний флаг `decisionCameFromProbe` гаснул не на всех путях, и эпизод,
    /// вызванный не пробой, а сменой пути, наследовал его от давно отвеченной пробы:
    /// устаревшее чтение подписывалось как «текущее». Теперь происхождение приходит
    /// от контроллера с каждой применённой фазой.
    func test_the_origin_of_the_readings_does_not_stick_to_the_next_episode() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.start()
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        // Подтверждения нет — непроверенность, и первый же такой ответ ставит цели.
        // Сервисы адреса молчат, ipinfo назвал новый адрес, и страну подтвердить некому.
        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7", confirmed: nil))
        await h.vm.awaitPendingProbe()
        let started = 2

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(
            h.log.events.first?.diagnostics?.verdictOrigin, .current,
            "решение принято прямо по ответу пробы"
        )

        // Пауза снята полноценным вердиктом — следующий эпизод начинается с нуля.
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: started + 1)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")
        let eventsAfterFirstEpisode = h.log.events.count

        h.checker.mode = .silent
        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
        XCTAssertEqual(
            h.log.events.count, eventsAfterFirstEpisode + 2,
            "смена пути заводит новый эпизод сама — по записи на процесс"
        )

        // Показаний про новый путь нет вовсе — ни свежих, ни прошлых, — и подписывать
        // в записи нечего: «текущее» от давно отвеченной пробы наследоваться не имеет права.
        await h.probe.waitUntilStarted(atLeast: started + 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.log.events.first?.kind, .paused)
        XCTAssertNil(
            h.log.events.first?.diagnostics?.verdictOrigin,
            "эпизод на новом пути не наследует происхождение показаний прошлого"
        )
        // Смена пути гасит показания целиком (`onReport(nil)`): экран не имеет права
        // показывать страну туннеля, которого уже нет, — а вместе с ней подписывать
        // в записи нечего.
        XCTAssertNil(h.log.events.first?.ip)
    }

    /// Цели живут, но защита держится на том, что адрес не менялся, а не на свежем
    /// ответе ipinfo. Глаз обязан это видеть: зелёный тут врал бы.
    func test_grace_shows_yellow_while_ipinfo_stays_silent() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.statusColor, .green)

        h.checker.mode = .silent
        h.vm.recheckNow()
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.vm.statusColor, .yellow)
        XCTAssertEqual(h.vm.currentCountryCode, "KZ", "страна известна: адрес доказанно тот же")
        h.vm.stop()
    }

    /// Сменился путь в сеть — цели встают. ipinfo молчит, а резервный сервис назвал
    /// прежний адрес: тот же адрес — тот же выход, через какой бы интерфейс он ни шёл,
    /// и цели возвращаются в Помехи. Вердикт переезжает на новый путь, поэтому
    /// следующий такт потерю заново не объявляет.
    func test_the_same_address_on_a_new_path_resumes_the_targets_into_interference() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "198.18.0.1")
        )
        h.checker.mode = .silent
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop, "цели встали на смене пути")

        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .interference(
            GeoReading(ip: "203.0.113.28", primaryCountry: "KZ", confirmedCountry: "KZ",
                       confirmSource: .freeipapi),
            reason: .geoUnavailable("сервисы адреса не ответили")
        ))
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)

        let batches = h.signaler.batches.count
        h.vm.handle(.tick)
        XCTAssertEqual(h.vm.phase.action, .run, "вердикт переехал на новый путь")
        XCTAssertEqual(h.signaler.batches.count, batches, "второй паузы нет")
        h.vm.stop()
    }

    func test_second_tap_while_probing_does_not_spend_another_request() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.recheckNow()
        await h.probe.waitUntilStarted()
        h.vm.recheckNow()
        await settle()

        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 1, "у подтверждающего сервиса лимит: спам кнопкой его не жжёт")
        h.vm.stop()
    }

    func test_probe_result_is_kept_for_the_popup_even_when_the_service_was_silent() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: .unavailable("таймаут запроса"))
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(
            h.vm.lastReport?.ipinfo, .failed(.other("таймаут запроса")),
            "молчание сервиса обязано доезжать до экрана, а не только до журнала"
        )
    }

    /// Такт под паузой на чужом пути повторяет объявление потери вердикта каждую
    /// секунду. Повтор обязан быть немым: показания гасятся один раз на потерю,
    /// иначе следующий такт затирал бы свежий отчёт пробы, которая уже ответила
    /// про этот путь, — и попап переставал бы говорить, кто именно молчал.
    /// Отсчёт потолка повтор не перезапускает по той же причине: он считается
    /// от плохого результата.
    func test_a_repeated_loss_announcement_keeps_the_report_and_the_countdown() async {
        let clock = TestClock()
        let h = makeDelayedHarness(snapshot: healthySnapshot(), now: { clock.now })
        h.vm.start()
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        // Вердикт остался про прежний выход, а проба по новому не ответила ничем.
        h.checker.mode = .silent
        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        let deadline = h.vm.pauseDeadline
        XCTAssertEqual(h.vm.lastReport?.ipinfo, .failed(.other("таймаут запроса")))

        clock.advance(by: 1)
        h.vm.handle(.tick)

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(
            h.vm.lastReport?.ipinfo, .failed(.other("таймаут запроса")),
            "такт погасил отчёт про этот же путь — попапу больше нечего показать"
        )
        XCTAssertEqual(h.vm.pauseDeadline, deadline, "и отсчёт не перезапустил")
        h.vm.stop()
    }

    /// Пауза приходит по неответу, поэтому в журнал первым попадает «не удалось
    /// определить внешний адрес» — ответ «пока не знаю». Через миг вердикт готов
    /// и оказывается доказательством: новой записи о тех же pid не будет, а исход
    /// эпизода обязан быть дописан — иначе журнал навсегда сохраняет отговорку
    /// вместо того, из-за чего цели и умерли.
    func test_journal_entry_of_an_episode_gets_the_settled_reason() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        await pauseWithABadResult(h, after: 0)

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.log.events.count, 2, "два остановленных процесса — две записи")
        XCTAssertEqual(Set(h.log.events.map(\.kind)), [.paused])
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 1, "и один эпизод на них")
        XCTAssertEqual(
            Set(h.log.events.map(\.reasonText)),
            ["Не удалось определить внешний адрес: таймаут запроса"]
        )

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome(primary: "RU"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.blockedCountry(code: "RU", source: "ipinfo")))
        XCTAssertEqual(h.log.events.count, 2, "тем же pid новых записей не заводят")
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 1)
        XCTAssertEqual(
            Set(h.log.events.map(\.resolutionText)),
            ["завершено по доказательству: Обнаружена страна RU по данным ipinfo"]
        )
        XCTAssertEqual(Set(h.log.events.map(\.country)), ["RU"], "исход принёс показания вердикта")
        XCTAssertEqual(Set(h.log.events.map(\.ip)), ["203.0.113.28"])
        XCTAssertEqual(h.signaler.killedBatches, [[500, 501]], "SIGKILL один — по доказательству")
    }

    /// Запись паузы описывает процесс целиком, включая признак потомка: именно потомки
    /// объясняют, почему у одной цели десятки записей.
    func test_pause_records_describe_descendants_as_such() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: .unavailable("таймаут запроса"), processes: [
            .init(pid: 500, parentPID: 1, executablePath: "\(targetPath)/Contents/MacOS/Target"),
            .init(pid: 501, parentPID: 500, executablePath: "/usr/bin/curl"),
            .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ])

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")

        let child = h.log.events.first { $0.pid == 501 }
        XCTAssertEqual(child?.kind, .paused)
        XCTAssertEqual(child?.matchedBy, .descendant)
        XCTAssertEqual(child?.parentPID, 500)
        XCTAssertEqual(child?.executablePath, "/usr/bin/curl")
        XCTAssertEqual(h.log.events.first { $0.pid == 500 }?.matchedBy, .rule)
    }

    /// Смена пути — так выглядит выключенный в клиенте VPN: цели встают сразу,
    /// не дожидаясь ответа пробы, и эпизод заводит сама смена.
    ///
    /// Разбор свежести (`diagnostics.staleness`) обязан быть в нём: без него выгрузка
    /// не отвечает, что именно случилось с выходом, и смена интерфейса неотличима
    /// от правки настроек. А ответ пробы называет настоящую причину всему эпизоду.
    func test_a_path_change_pauses_at_once_and_the_answer_names_the_reason() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")
        let signalsBefore = h.signaler.batches.count

        h.checker.mode = .silent
        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)
        let newest = { h.log.events.filter { $0.episodeID == h.log.events.first?.episodeID } }

        XCTAssertEqual(h.vm.phase.pausedReason, .exitNotVerified(.networkChanged))
        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
        XCTAssertEqual(h.signaler.batches.dropFirst(signalsBefore).map(\.signal), [.stop],
                       "цели встали до ответа")
        XCTAssertEqual(newest().first?.kind, .paused, "цели стоят, а не завершены")
        XCTAssertEqual(Set(newest().map(\.reasonText)), ["Выход ещё не проверен: сменился выход в сеть"])

        // Проба по смене пути уже в полёте, поэтому отвечаем ей, а не просим новую.
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.signaler.batches.dropFirst(signalsBefore).map(\.signal), [.stop],
                       "стоят дальше, второго стопа нет")
        XCTAssertEqual(Set(newest().map(\.reasonText)),
                       ["Не удалось определить внешний адрес: таймаут запроса"],
                       "ответ назвал причину всему эпизоду")

        // Разбор свежести доехал до записи и описывает выход на момент постановки:
        // прежний вердикт был про другой интерфейс, и запись обязана это назвать.
        let staleness = h.log.events.first?.diagnostics?.staleness
        XCTAssertEqual(staleness?.cause, .networkChanged)
        XCTAssertEqual(staleness?.previousFingerprint, healthySnapshot().verdictFingerprint)
        XCTAssertEqual(staleness?.fingerprint, directSnapshot().verdictFingerprint)
        h.vm.stop()
    }

    /// Правка настроек свежесть вердикта больше не обнуляет (п. 11): вердикт — знание
    /// о сети, и от состава списков он не зависит. Решение пересчитывается по
    /// установленному чтению синхронно — без пробы, без паузы и без записи в журнале.
    ///
    /// До задачи 14 такая правка объявляла fail-closed и заводила эпизод с причиной
    /// `configurationChanged`; из-за этого пользователь терял цели, поправив список.
    func test_settings_change_keeps_the_verdict_and_writes_no_episode() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "KZ", confirmed: "KZ"))

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")
        let eventsAfterVerdict = h.log.events.count
        let killsAfterVerdict = h.signaler.killedBatches.count
        let callsAfterVerdict = await h.probe.calls()

        h.settings.blockedCountryCodes = ["DE"]
        h.vm.handle(.tick)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже", "правка списков вердикт не обесценивает")
        XCTAssertEqual(h.log.events.count, eventsAfterVerdict, "эпизода нет: цели не трогали")
        XCTAssertEqual(h.signaler.killedBatches.count, killsAfterVerdict)
        let calls = await h.probe.calls()
        XCTAssertEqual(calls, callsAfterVerdict, "правка настроек пробы не просит: путь тот же")
    }

    /// Свежесть, потерянная в момент смены пути, установившей новый вердикт, не
    /// имеет права сопровождать эпизод более позднего таймаута: `lastStaleness`
    /// относится только к тому результату, ради которого посчитан, а не ко всем
    /// эпизодам до следующей смены пути.
    ///
    /// Разбора в этой записи нет вовсе, и это ответ, а не пробел: выход не менялся,
    /// вердикту нечего было терять, промолчали сервисы. Что механизм при этом жив,
    /// пришпилено в `test_a_path_change_alone_starts_no_episode`.
    func test_timeout_after_a_settled_verdict_carries_no_stale_staleness() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.start()
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        // На новом пути сервисы адреса называют другой адрес: ipinfo спрашивается.
        h.checker.mode = .address("198.51.100.7")
        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.vm.phase.pausedReason, .exitNotVerified(.networkChanged), "fail-closed объявлен")
        XCTAssertNotNil(h.log.events.first?.diagnostics?.staleness, "эпизод смены пути несёт разбор")

        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже", "вердикт на новом пути состоялся")
        let episodeOfThePathChange = h.log.events.first?.episodeID

        await pauseWithABadResult(h, after: 2)

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertNotEqual(h.log.events.first?.episodeID, episodeOfThePathChange, "это новый эпизод")
        XCTAssertNil(
            h.log.events.first?.diagnostics?.staleness,
            "таймаут по установленному вердикту не наследует смену пути из прошлого эпизода"
        )
        XCTAssertEqual(
            h.log.events.first?.diagnostics?.outgoingInterface, directSnapshot().outgoing?.interface,
            "выход в момент постановки записан всё равно — отдельным полем"
        )
    }

    /// Сырые ответы гео-сервисов доезжают до записи: разобранный ответ уже прошёл
    /// через наши предположения, и случай, где предположение неверно, по нему не виден.
    func test_record_carries_the_raw_answers_of_geo_services() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "RU"))

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        let services = h.log.events.first?.diagnostics?.services ?? []
        XCTAssertFalse(services.isEmpty, "трассы обязаны доехать до журнала")
        XCTAssertTrue(services.contains { $0.service == "ipinfo" })
        XCTAssertTrue(
            services.allSatisfy { !$0.url.lowercased().contains("token") },
            "токен в выгрузку попадать не должен"
        )
    }

    /// Самый частый и самый непонятный для пользователя случай: сервисы не ответили,
    /// цели встали, а через миг проверка сказала «всё в порядке». Запись обязана
    /// сказать, чем это кончилось, — без исхода она навсегда остаётся с отговоркой,
    /// и пауза выглядит случайной.
    func test_episode_that_ends_safe_records_how_it_ended() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        await pauseWithABadResult(h, after: 0)
        XCTAssertEqual(
            Set(h.log.events.map(\.reasonText)),
            ["Не удалось определить внешний адрес: таймаут запроса"]
        )
        XCTAssertNil(h.log.events.first?.resolutionText, "пока вердикта нет, исход неизвестен")

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome(primary: "KZ", confirmed: "KZ"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(
            h.log.events.first?.resolutionText,
            "возобновлено: проверка подтвердила безопасный выход: 203.0.113.28, KZ"
        )
        XCTAssertEqual(Set(h.log.events.map(\.kind)), [.paused])
        XCTAssertEqual(h.log.events.first?.ip, "203.0.113.28")
        XCTAssertEqual(h.log.events.first?.country, "KZ")
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume])
    }

    /// Уточнение — про один эпизод. Новое падение после возврата к жизни обязано
    /// заводить свою запись, а не переписывать прошлую.
    func test_a_new_episode_does_not_rewrite_the_previous_entry() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())

        // Эпизод заводит плохой результат пробы, а не сама смена пути: до ответа
        // цели работают, и записывать про них нечего.
        await pauseWithABadResult(h, after: 0)
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.log.events.count, 2)
        let firstEpisode = h.log.events[0].episodeID

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        // Адрес тот же — ipinfo не спрашивается, поэтому плохой ответ пробе даёт новый адрес.
        h.checker.mode = .address("198.51.100.7")
        await pauseWithABadResult(h, after: 2)

        XCTAssertEqual(h.log.events.count, 4, "второй эпизод — свои записи")
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 2)
        XCTAssertEqual(h.log.events.last?.episodeID, firstEpisode, "прошлый эпизод остался внизу")
        XCTAssertEqual(Set(h.log.events.map(\.kind)), [.paused])
        XCTAssertEqual(
            h.log.events.last?.resolutionText,
            "возобновлено: проверка подтвердила безопасный выход: 203.0.113.28, KZ",
            "исход прошлого эпизода не переписан вторым"
        )
    }

    private func makeCountingHarness(
        targets: [String],
        resolverMapping: [String: String]
    ) -> (vm: GuardVM, locator: CountingLocator, settings: SettingsStore) {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = targets

        let locator = CountingLocator(
            bundlePaths: [targetBundleID: targetPath],
            processes: [
                .init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target"),
                .init(pid: 600, executablePath: "/usr/bin/pico"),
            ]
        )

        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: resolverMapping),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0
        )

        return (vm, locator, settings)
    }

    func test_local_vpn_down_uses_one_process_scan() {

        let h = makeCountingHarness(
            targets: [targetBundleID],
            resolverMapping: [targetBundleID: targetPath]
        )

        h.vm.handle(.networkPath)

        XCTAssertEqual(
            h.locator.scanCount, 1,
            "решение, список для UI и завершение целей обслуживает один обход"
        )
    }

    func test_no_argv_collection_without_script_rules() {
        let h = makeCountingHarness(
            targets: [targetBundleID],
            resolverMapping: [targetBundleID: targetPath]
        )

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.locator.argumentsRequested, [false])
    }

    func test_argv_is_collected_when_a_script_target_exists() {
        let h = makeCountingHarness(
            targets: ["qwen"],
            resolverMapping: ["qwen": "/opt/homebrew/lib/qwen/cli.js"]
        )

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.locator.argumentsRequested, [true])
    }

    func test_local_kill_path_p95_stays_under_budget_on_250_processes() {

        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        var processes: [ProcessSnapshot] = (1...248).map { index in
            .init(
                pid: Int32(1000 + index), parentPID: 1,
                executablePath: "/Applications/Other\(index).app/Contents/MacOS/Other\(index)"
            )
        }
        processes.append(.init(pid: 500, parentPID: 1, executablePath: "\(targetPath)/Contents/MacOS/Target"))
        processes.append(.init(pid: 501, parentPID: 500, executablePath: "/usr/bin/curl"))

        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: StubLocator(bundlePaths: [targetBundleID: targetPath], processes: processes),
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0
        )

        var samples: [Double] = []
        for _ in 0..<20 {
            let started = ContinuousClock.now
            vm.handle(.networkPath)
            let elapsed = ContinuousClock.now - started
            samples.append(
                Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18
            )
        }

        let sorted = samples.sorted()
        let p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        XCTAssertLessThan(
            p95, 0.05,
            "локальное решение, обход процессов и завершение целей: p95 = \(p95) с"
        )
    }

    func test_running_targets_list_parents_of_the_guarded_app() {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [
                .init(pid: 500, parentPID: 1, executablePath: "\(targetPath)/Contents/MacOS/Target"),
                .init(pid: 501, parentPID: 500, executablePath: "\(targetPath)/Contents/MacOS/Renderer"),
                .init(pid: 900, parentPID: 1, executablePath: "/Applications/Other.app/Contents/MacOS/Other"),
            ]
        )

        h.vm.refreshRunningTargets()

        XCTAssertEqual(h.vm.runningTargets.map(\.pid), [500], "чужое приложение в список не попадает")
        XCTAssertEqual(h.vm.runningTargets.first?.processCount, 2)
        XCTAssertEqual(h.vm.runningTargets.first?.kind, .appBundle)
    }

    func test_running_targets_are_empty_without_configured_targets() {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.settings.targets = []

        h.vm.refreshRunningTargets()

        XCTAssertTrue(h.vm.runningTargets.isEmpty)
    }

    func test_vpn_down_kills_targets_without_probing_network() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(),
                            processes: processesWithoutVPNApp)

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.vm.phase, .danger(.vpnAppNotRunning))
        XCTAssertEqual(h.signaler.killedBatches, [[500, 501]], "убиты только процессы цели")
        let probeCalls = await h.probe.calls()
        XCTAssertEqual(probeCalls, 0, "сетевая проба не должна была запускаться")
    }

    /// Трафик ушёл мимо туннеля — для охраны это смена состояния сети:
    /// прежний вердикт недействителен, и цели завершаются до ответа сети.
    func test_traffic_moving_off_the_tunnel_invalidates_the_verdict() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)

        XCTAssertEqual(h.vm.phase.title, "Проверяю выход")
    }

    /// Закрыли VPN-клиент — цели завершаются в ту же секунду, не дожидаясь тика:
    /// событие о завершении приложения приходит сразу.
    func test_closing_the_vpn_app_kills_at_once() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: defaultProcesses
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let signaler = SpySignaler()
        let log = EventLogStore(storage: InMemoryEventLog())
        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: signaler,
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase.title, "На страже")

        locator.processes = processesWithoutVPNApp
        vm.handle(.appTerminated(bundleID: vpnAppID))

        XCTAssertEqual(vm.phase, .danger(.vpnAppNotRunning))
        XCTAssertEqual(signaler.killedBatches.last, [500, 501], "убиты цели, но не сам клиент")
        // Доказательство пришло к работающим целям: пауза кончилась вердиктом раньше,
        // и эта запись — не исход эпизода паузы, а полноценное завершение.
        XCTAssertEqual(log.events.first?.kind, .terminated)
        XCTAssertEqual(log.events.first?.reasonText, "VPN-приложение не запущено")
    }

    /// Запуск VPN-клиента пересчитывает вердикт сразу, как и его закрытие.
    ///
    /// Закрытие обрабатывалось, запуск — нет: у события запуска стоит проверка
    /// «это цель?», а VPN-приложение целью не бывает — его выбор снимает его
    /// из целей. Событие уходило в никуда, и охрана узнавала о поднявшемся
    /// клиенте только следующим тактом.
    func test_launching_the_vpn_app_re_evaluates_at_once() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: processesWithoutVPNApp
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase, .danger(.vpnAppNotRunning))

        locator.processes = defaultProcesses
        vm.handle(.appLaunched(bundleID: vpnAppID))
        await vm.awaitPendingProbe()

        XCTAssertEqual(vm.phase.title, "На страже", "клиент поднялся — вердикт пересчитан")
    }

    /// Выбранное VPN-приложение не завершается никогда: охрана, убившая свой
    /// источник защиты, оставила бы состояние необратимым.
    func test_the_vpn_app_is_never_killed() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "RU"))

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.blockedCountry(code: "RU", source: "ipinfo")))
        XCTAssertFalse(h.signaler.killedBatches.isEmpty, "цели обязаны быть завершены")
        XCTAssertFalse(
            h.signaler.batches.flatMap(\.pids).contains(700),
            "процесс VPN-клиента не должен попадать ни под нож, ни под паузу"
        )
    }

    /// Цель, добавленную на ходу, охрана обязана подхватить без перезапуска
    /// приложения: пользователь добавляет её именно потому, что она уже запущена.
    func test_a_target_added_while_running_is_guarded_without_a_restart() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: defaultProcesses + [.init(pid: 601, executablePath: "/usr/bin/pico")]
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let signaler = SpySignaler()
        let probe = StubGeoProbe(geoOutcome())
        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: probe,
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [
                targetBundleID: targetPath,
                vpnAppID: vpnAppPath,
                "nano": "/usr/bin/pico",
            ]),
            signaler: signaler,
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase.title, "На страже")
        XCTAssertFalse(
            vm.runningTargets.contains { $0.entry == "nano" },
            "цели ещё нет в списке — проверяем именно её появление"
        )

        settings.targets += ["nano"]

        XCTAssertTrue(
            vm.runningTargets.contains { $0.entry == "nano" },
            "добавленная цель обязана появиться в живых сразу, не дожидаясь тика"
        )
        await vm.awaitPendingProbe()
    }

    /// И под красным статусом добавленная цель завершается сразу, не дожидаясь
    /// ни тика, ни повторного запуска приложения.
    func test_a_target_added_while_unsafe_is_killed_at_once() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: processesWithoutVPNApp + [.init(pid: 601, executablePath: "/usr/bin/pico")]
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let signaler = SpySignaler()
        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [
                targetBundleID: targetPath,
                vpnAppID: vpnAppPath,
                "nano": "/usr/bin/pico",
            ]),
            signaler: signaler,
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        XCTAssertEqual(vm.phase, .danger(.vpnAppNotRunning))

        settings.targets += ["nano"]

        XCTAssertTrue(
            signaler.killedBatches.flatMap { $0 }.contains(601),
            "цель, добавленная под красным статусом, обязана быть завершена сразу"
        )
    }

    /// То же самое, но без подмен на границе: настоящее разрешение цели
    /// (`TargetResolver`) и настоящий обход процессов (`ProcessRegistry`).
    /// Подменён только убийца — завершать чужие процессы тест не имеет права.
    func test_a_live_process_added_as_a_target_is_seen_without_a_restart() async throws {
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: "/bin/sleep")
        victim.arguments = ["30"]
        try victim.run()
        defer { victim.terminate() }

        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = []

        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: ProcessRegistry(),
            resolver: TargetResolver(),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.tick)
        XCTAssertTrue(vm.runningTargets.isEmpty, "целей ещё нет")

        settings.targets = ["/bin/sleep"]
        vm.handle(.tick)

        XCTAssertTrue(
            vm.runningTargets.contains { $0.entry == "/bin/sleep" },
            "живой процесс, добавленный целью, обязан найтись без перезапуска: \(vm.runningTargets)"
        )
    }

    func test_disabled_guard_never_kills() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(), enabled: false,
                            processes: processesWithoutVPNApp)

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.vm.phase, .disabled)
        XCTAssertTrue(h.signaler.batches.isEmpty, "выключенная охрана не трогает процессы вовсе")
    }

    func test_healthy_network_ends_in_safe_state_after_verification() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())

        h.vm.handle(.networkPath)
        XCTAssertEqual(
            h.vm.phase.title, "Проверяю выход",
            "проба ещё в полёте, а цели тем временем работают"
        )

        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.vm.lastReading?.ip, "203.0.113.28")
        XCTAssertEqual(h.vm.statusColor, .green)
        XCTAssertEqual(h.vm.currentCountryCode, "KZ")
    }

    /// Доказательство пришло к целям, стоявшим с потери вердикта: завершение — исход
    /// того же эпизода, а не новый. SIGKILL один, записей две — по процессу, —
    /// и уведомление одно.
    func test_blocked_country_kills_and_records_event() async {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(primary: "RU", confirmed: "RU")
        )

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.blockedCountry(code: "RU", source: "ipinfo")))
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .kill], "стояли до вердикта")
        XCTAssertEqual(h.signaler.killedBatches, [[500, 501]])

        XCTAssertEqual(h.log.events.count, 2, "два процесса — две записи")
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 1)
        XCTAssertEqual(Set(h.log.events.map(\.kind)), [.paused], "эпизод начался паузой")
        XCTAssertEqual(
            Set(h.log.events.map(\.reasonText)),
            ["Выход ещё не проверен: вердикта ещё не было"]
        )
        XCTAssertEqual(
            Set(h.log.events.map(\.resolutionText)),
            ["завершено по доказательству: "
                + UnsafeEvidence.blockedCountry(code: "RU", source: "ipinfo").displayText]
        )
        XCTAssertEqual(h.notifier.terminated.count, 1, "одно завершение — одно уведомление")
        XCTAssertEqual(
            h.notifier.terminated.first,
            "\(targetBundleID) ×2: Обнаружена страна RU по данным ipinfo"
        )
    }

    /// ipinfo ответил, подтверждения нет: доказательства утечки тоже нет — цели стоят,
    /// а статус жёлтый, потому что зелёный тут врал бы.
    func test_missing_confirmation_pauses_and_shows_yellow() async {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(primary: "KZ", confirmed: nil)
        )

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.vm.statusColor, .yellow)
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop], "непроверенность ставит на паузу")
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
    }

    func test_geo_unavailable_pauses_and_shows_yellow_without_flag() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: .unavailable("timeout"))

        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(
            h.vm.statusColor, .yellow,
            "цели стоят, а не завершены: красный оставлен доказательству"
        )
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
        XCTAssertNil(h.vm.currentCountryCode)
    }

    func test_burst_of_events_collapses_into_single_probe() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())

        for _ in 0..<10 { h.vm.handle(.networkPath) }
        await h.vm.awaitPendingProbe()

        let calls = await h.probe.calls()
        XCTAssertEqual(calls, 1, "пачка событий должна схлопнуться в одну пробу")
    }

    func test_target_relaunch_while_unsafe_is_killed_again() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(),
                            processes: processesWithoutVPNApp)
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.signaler.killedBatches.count, 1)

        h.vm.handle(.appLaunched(bundleID: targetBundleID))

        XCTAssertEqual(h.signaler.killedBatches.count, 2, "перезапущенная цель должна быть добита")
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 1,
                       "те же pid по той же причине второго эпизода не заводят")
    }

    /// Цель, запустившаяся во время паузы, обязана встать вместе с остальными
    /// и попасть в тот же эпизод с той же причиной: эпизод паузы — один, пока цели стоят.
    func test_relaunch_while_paused_joins_the_same_episode() async {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let log = EventLogStore(storage: InMemoryEventLog())
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: [
                .init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target"),
                .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
            ]
        )
        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(.unavailable("таймаут запроса")),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0
        )

        // Пауза начинается с плохого результата, поэтому пробу здесь надо дождаться,
        // а не задержать: без ответа цели работают и записывать про них нечего.
        vm.handle(.networkPath)
        await vm.awaitPendingProbe()
        let originalReason = log.events.first?.reasonText
        XCTAssertEqual(originalReason, "Не удалось определить внешний адрес: таймаут запроса")
        XCTAssertEqual(log.events.first?.kind, .paused)
        let episode = log.events.first?.episodeID

        // Цель перезапущена с новым pid, пока вердикт всё ещё не установлен.
        locator.processes = [
            .init(pid: 777, executablePath: "\(targetPath)/Contents/MacOS/Target"),
            .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
        vm.handle(.appLaunched(bundleID: targetBundleID))

        XCTAssertEqual(log.events.count, 2, "цель, запущенная под паузой, остановлена и записана")
        XCTAssertEqual(log.events.first?.pid, 777)
        XCTAssertEqual(
            log.events.first?.reasonText, originalReason,
            "причина эпизода одна: текст состояния её не подменяет"
        )
        XCTAssertEqual(log.events.first?.kind, .paused)
        XCTAssertEqual(log.events.first?.episodeID, episode, "эпизод паузы один, пока цели стоят")
    }

    /// Тот же путь, но через сторожа: он срабатывает каждые
    /// `Constants.watchdogIntervalSeconds`, пока цели стоят, и обязан ставить
    /// новорождённых в тот же эпизод с той же причиной.
    func test_watchdog_pauses_newcomers_within_the_same_episode() async {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let log = EventLogStore(storage: InMemoryEventLog())
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: [
                .init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target"),
                .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
            ]
        )
        let probe = DelayedGeoProbe()
        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: probe,
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0
        )

        // Пауза приходит с неответом пробы; следующие пробы теста так и висят
        // неотвеченными, поэтому причина эпизода за время проверки не меняется.
        vm.handle(.networkPath)
        await probe.waitUntilStarted()
        await probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await vm.awaitPendingProbe()
        let originalReason = log.events.first?.reasonText
        XCTAssertEqual(originalReason, "Не удалось определить внешний адрес: таймаут запроса")
        let episode = log.events.first?.episodeID

        locator.processes = [
            .init(pid: 777, executablePath: "\(targetPath)/Contents/MacOS/Target"),
            .init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
        try? await Task.sleep(for: .seconds(Constants.watchdogIntervalSeconds + 0.15))

        XCTAssertEqual(log.events.count, 2, "сторож обязан остановить процесс, запущенный под паузой")
        XCTAssertEqual(log.events.first?.pid, 777)
        XCTAssertEqual(
            log.events.first?.reasonText, originalReason,
            "сторож обязан переиспользовать причину эпизода, а не текст состояния"
        )
        XCTAssertEqual(log.events.first?.kind, .paused)
        XCTAssertEqual(log.events.first?.episodeID, episode)
        vm.stop()
    }

    func test_newly_launched_target_is_recorded_even_while_already_unsafe() async {

        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let signaler = SpySignaler()
        let log = EventLogStore(storage: InMemoryEventLog())
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath],
            processes: [.init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target")]
        )

        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: signaler,
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        XCTAssertEqual(log.events.count, 1)

        locator.processes = [.init(pid: 777, executablePath: "\(targetPath)/Contents/MacOS/Target")]
        vm.handle(.tick)

        XCTAssertEqual(log.events.count, 2, "новый pid обязан попасть в журнал")
        XCTAssertEqual(log.events.first?.pid, 777)
    }

    func test_launch_of_unrelated_app_is_ignored() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(),
                            processes: processesWithoutVPNApp)
        h.vm.handle(.networkPath)

        h.vm.handle(.appLaunched(bundleID: "com.apple.TextEdit"))

        XCTAssertEqual(h.signaler.killedBatches.count, 1)
    }

    func test_eperm_is_surfaced_instead_of_being_swallowed() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(),
                            processes: processesWithoutVPNApp)
        h.signaler.setError(EPERM, forPID: 500)

        h.vm.handle(.networkPath)

        XCTAssertNotNil(h.vm.permissionFailure)
        XCTAssertTrue(h.vm.permissionFailure?.contains("500") == true)
    }

    func test_no_targets_running_does_not_produce_an_event() async {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [.init(pid: 900, executablePath: "/Applications/Other.app/Contents/MacOS/Other")]
        )

        h.vm.handle(.networkPath)

        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
        XCTAssertTrue(h.log.events.isEmpty)
        XCTAssertEqual(h.vm.phase, .danger(.vpnAppNotRunning), "состояние всё равно небезопасное")
    }

    func test_symlinked_command_is_matched_by_resolved_path() async {

        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [
                .init(pid: 700, executablePath: "/usr/bin/pico"),
                .init(pid: 701, executablePath: "/usr/bin/vim"),
            ],
            executables: ["nano"]
        )

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.signaler.killedBatches, [[700]], "убит pico, vim не тронут")
    }

    func test_script_target_is_matched_by_command_line_not_by_interpreter() async {

        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [
                .init(pid: 800, executablePath: "/opt/homebrew/bin/node",
                      arguments: ["node", "/opt/homebrew/lib/qwen/cli.js", "chat"]),
                .init(pid: 801, executablePath: "/opt/homebrew/bin/node",
                      arguments: ["node", "/Users/me/other-project/server.js"]),
            ],
            executables: ["qwen"]
        )

        h.vm.handle(.networkPath)

        XCTAssertEqual(h.signaler.killedBatches, [[800]], "посторонний Node-процесс не тронут")
    }

    func test_unknown_command_matches_nothing() async {
        let h = makeHarness(
            snapshot: healthySnapshot(),
            geo: geoOutcome(),
            processes: [.init(pid: 700, executablePath: "/usr/bin/pico")],
            executables: ["не-существует"]
        )

        h.vm.handle(.networkPath)

        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
    }

    func test_executable_only_targets_still_arm_the_guard() async {

        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = []
        settings.targets = ["nano"]

        XCTAssertTrue(settings.guardConfig.hasTargets)
        XCTAssertEqual(
            GuardPolicy.decideLocal(isEnabled: true, vpn: .notRunning, config: settings.guardConfig),
            .kill(.vpnAppNotRunning)
        )
    }

    func test_first_episode_event_is_termination_second_is_launch_block() async {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let log = EventLogStore(storage: InMemoryEventLog())
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath],
            processes: [.init(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target")]
        )
        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0.01
        )

        vm.handle(.networkPath)
        XCTAssertEqual(log.events.first?.kind, .terminated)
        XCTAssertEqual(log.events.first?.targetName, targetBundleID)

        locator.processes = [.init(pid: 777, executablePath: "\(targetPath)/Contents/MacOS/Target")]
        vm.handle(.tick)
        XCTAssertEqual(log.events.first?.kind, .launchBlocked)
    }

    func test_running_process_count_counts_only_target_bundle() {

        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.refreshRunningTargets()

        XCTAssertEqual(h.vm.runningProcessCount(forTarget: targetBundleID), 2)
        XCTAssertEqual(h.vm.runningProcessCount(forTarget: "com.unknown"), 0)
    }

    func test_process_count_does_not_start_its_own_scan_per_target() {

        let h = makeCountingHarness(
            targets: [targetBundleID],
            resolverMapping: [targetBundleID: targetPath]
        )
        h.vm.refreshRunningTargets()
        let scansAfterRefresh = h.locator.scanCount

        for _ in 0..<5 { _ = h.vm.runningProcessCount(forTarget: targetBundleID) }

        XCTAssertEqual(h.locator.scanCount, scansAfterRefresh)
    }

    func test_stop_releases_the_event_source() {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.start()
        XCTAssertTrue(h.events.isListening)
        h.vm.stop()
        XCTAssertTrue(h.events.stopped)
    }

    // MARK: - Проверка по кнопке

    /// Кнопка отвечает на вопрос «где я сейчас», а не «нужна ли охране проверка».
    /// Выключенный VPN — основание завершить цели, но не повод молчать о стране.
    func test_manual_recheck_asks_geo_even_when_vpn_is_down() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "KZ"),
                            processes: processesWithoutVPNApp)
        h.vm.start()
        await h.vm.awaitPendingProbe()

        // Число запросов не закрепляем: при выключенном VPN показания обновляются
        // и сами. Важно, что нажатие добавляет свой.
        let before = h.checker.calls

        h.vm.recheckNow()
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.checker.calls, before + 1, "кнопка обязана сходить в сеть и при выключенном VPN")
        XCTAssertEqual(h.vm.lastReport?.ipinfo, .answered("KZ"))
        XCTAssertEqual(h.vm.phase, .danger(.vpnAppNotRunning), "вердикт охраны кнопка не смягчает")
    }

    /// Показания обязаны обновляться и тогда, когда судьба целей решена локально.
    ///
    /// Экономия запросов относится к вердикту, а не к экрану: пока её
    /// распространяли и на показания, после падения VPN там навсегда оставались
    /// адрес и страна туннеля — то есть экран показывал защиту, которой уже нет.
    func test_the_readout_refreshes_while_the_vpn_is_down() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(primary: "KZ"),
                            processes: processesWithoutVPNApp)

        h.vm.start()
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(
            h.vm.lastReport?.ipinfo,
            .answered("KZ"),
            "экран обязан сказать, где пользователь сейчас, а не где был под VPN"
        )
        XCTAssertEqual(h.vm.phase, .danger(.vpnAppNotRunning), "показания вердикт не смягчают")
    }

    /// Свежая установка: охрана выключена, целей нет — но узнать своё положение
    /// пользователь всё равно должен.
    func test_manual_recheck_asks_geo_when_guard_is_disabled() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(), enabled: false)
        h.vm.start()
        await h.vm.awaitPendingProbe()

        h.vm.recheckNow()
        await h.vm.awaitPendingProbe()

        let calls = await h.probe.calls()
        XCTAssertEqual(calls, 1, "выключенная охрана не отменяет вопрос «где я сейчас»")
        XCTAssertNotNil(h.vm.lastReport)
        XCTAssertEqual(h.vm.phase, .disabled, "состояние охраны от кнопки не меняется")
    }

    // MARK: - Регрессия по журналу 2026-09-07 и п. 11

    /// 18:03:21Z: холодный старт, вердикт через 2 с. Цели стоят до ответа — про выход
    /// на старте неизвестно ничего, — и хороший вердикт их возвращает: SIGCONT,
    /// а в журнале эпизод с исходом.
    func test_episode_1803_cold_start_pauses_until_the_verdict_resumes() async {
        // Сервисы адреса и ipinfo называют один адрес: иначе это уже расхождение.
        let harness = makeDelayedHarness(snapshot: utun5Snapshot(), checker: StubIPChecker(.address("203.0.113.177")))
        harness.vm.start()

        XCTAssertEqual(harness.vm.phase.title, "Проверяю выход")
        XCTAssertEqual(harness.vm.phase.action, .pause)
        XCTAssertEqual(harness.signaler.batches.map(\.signal), [.stop], "цели встали до ответа")
        XCTAssertEqual(Set(harness.log.events.map(\.reasonText)),
                       ["Выход ещё не проверен: вердикта ещё не было"])

        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: .resolved(GeoReading(
            ip: "203.0.113.177", primaryCountry: "KZ", confirmedCountry: "KZ", confirmSource: .freeipapi)))
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(harness.vm.phase.title, "На страже")
        XCTAssertEqual(harness.signaler.batches.map(\.signal), [.stop, .resume])
        XCTAssertTrue(harness.vm.pausedProcesses.isEmpty)
        harness.vm.stop()
    }

    /// Тот же холодный старт, но проба ответила «не доказано»: вот здесь цели встают,
    /// и следующий хороший ответ их возвращает — SIGCONT, потомок раньше родителя.
    func test_a_bad_result_on_a_cold_start_pauses_and_the_next_good_one_resumes() async {
        // Сервисы адреса и ipinfo называют один адрес: иначе это уже расхождение.
        let harness = makeDelayedHarness(snapshot: utun5Snapshot(), checker: StubIPChecker(.address("203.0.113.177")))
        harness.vm.start()

        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(harness.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(harness.signaler.batches.first?.signal, .stop)
        XCTAssertEqual(Set(harness.signaler.batches.first?.pids ?? []), [500, 501])
        XCTAssertEqual(harness.log.events.first?.kind, .paused)
        XCTAssertEqual(
            harness.log.events.first?.reasonText,
            "Не удалось определить внешний адрес: таймаут запроса"
        )
        XCTAssertEqual(
            harness.log.events.first?.diagnostics?.staleness?.cause, .coldStart,
            "разбор свежести в записи: вердикта про этот выход не было вовсе"
        )

        harness.vm.handle(.geoSchedule)
        await harness.probe.waitUntilStarted(atLeast: 2)
        await harness.probe.resumeFirst(with: .resolved(GeoReading(
            ip: "203.0.113.177", primaryCountry: "KZ", confirmedCountry: "KZ", confirmSource: .freeipapi)))
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(harness.vm.phase.title, "На страже")
        XCTAssertEqual(harness.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(harness.signaler.batches.last?.pids, [501, 500], "потомок раньше родителя")
        XCTAssertFalse(harness.signaler.batches.contains { $0.signal == .kill }, "ни одного SIGKILL")
        XCTAssertEqual(
            harness.log.events.first?.resolutionText,
            "возобновлено: проверка подтвердила безопасный выход: 203.0.113.177, KZ"
        )
        XCTAssertEqual(
            harness.log.events.first?.diagnostics?.staleness?.cause, .coldStart,
            "разбор свежести переживает разрешение эпизода: холодный старт открыл паузу, "
                + "и safe-резолюция не вправе стереть его из уже написанной записи"
        )
        XCTAssertTrue(harness.vm.pausedProcesses.isEmpty)
        harness.vm.stop()
    }

    /// 19:31:51Z: оба сервиса молчат три минуты при действующем вердикте и неизменном
    /// отпечатке. Первый же неответ — Пауза; через 60 с — завершение по потолку.
    /// Терпимости, пропускавшей первые неудачи, больше нет.
    func test_episode_1931_the_first_silence_pauses_and_the_ceiling_kills() async {
        let clock = TestClock()
        let harness = makeDelayedHarness(snapshot: utun5Snapshot(), now: { clock.now })
        harness.vm.start()
        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: geoOutcome())
        await harness.vm.awaitPendingProbe()
        XCTAssertEqual(harness.vm.phase.title, "На страже")
        let batchesBeforeSilence = harness.signaler.batches.count
        let eventsBeforeSilence = harness.log.events.count

        func failProbe(_ ordinal: Int) async {
            clock.advance(by: 5)
            harness.checker.mode = .silent
            harness.vm.handle(.geoSchedule)
            await harness.probe.waitUntilStarted(atLeast: ordinal)
            await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
            await harness.vm.awaitPendingProbe()
        }

        // Пауза началась на 5-й секунде — первым же неответом.
        await failProbe(2)
        XCTAssertEqual(harness.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(
            harness.signaler.batches.count, batchesBeforeSilence + 1,
            "первая же неудача ставит цели, и ровно одним сигналом"
        )
        XCTAssertEqual(harness.signaler.batches.last?.signal, .stop)
        XCTAssertEqual(harness.log.events.first?.kind, .paused)
        XCTAssertEqual(harness.log.events.first?.reasonText, "Не удалось определить внешний адрес: таймаут запроса")
        XCTAssertEqual(harness.log.events.first?.ip, "203.0.113.28", "плоские поля — прошлый вердикт")
        XCTAssertEqual(harness.log.events.first?.diagnostics?.verdictOrigin, .established)
        XCTAssertNil(
            harness.log.events.first?.diagnostics?.staleness,
            "выход не менялся — винить сеть журнал не имеет права: промолчали сервисы"
        )
        XCTAssertEqual(harness.log.events.first?.diagnostics?.outgoingInterface, "utun5")
        XCTAssertEqual(
            harness.vm.pauseDeadline?.timeIntervalSince(clock.now), PauseCeiling.standard.seconds,
            "потолок отсчитывается от начала стояния"
        )

        for ordinal in 3...8 { await failProbe(ordinal) }
        XCTAssertEqual(harness.vm.phase.title, "Выход не подтверждён", "молчание в пределах потолка ничего не меняет")
        XCTAssertFalse(harness.signaler.batches.contains { $0.signal == .kill })

        clock.advance(by: 31)   // 5 с до паузы + 5 × 6 + 31 = 61 с стояния
        harness.vm.handle(.tick)

        XCTAssertEqual(harness.vm.phase, .danger(.pauseExpired(ceiling: 60)))
        XCTAssertEqual(harness.signaler.batches.last?.signal, .kill)
        XCTAssertEqual(harness.signaler.batches.last?.pids, [500, 501])
        XCTAssertEqual(harness.log.events.first?.kind, .paused, "повторных записей terminated нет")
        XCTAssertEqual(harness.log.events.first?.resolutionText, "завершено по потолку: Подтверждение не получено за 1 мин")
        XCTAssertEqual(
            harness.log.events.count, eventsBeforeSilence + 2,
            "две записи паузы по молчанию, ни одной новой при завершении"
        )
        XCTAssertTrue(harness.log.events.allSatisfy { $0.kind == .paused }, "ни одной записи kind: terminated")
        XCTAssertTrue(harness.vm.pausedProcesses.isEmpty)
        harness.vm.stop()
    }

    /// Пять минут в настройках — дедлайн через пять минут. Урезали до минуты на второй
    /// минуте стояния — цели завершаются ближайшим тактом, запись называет минуту,
    /// а журнал проверок про смену молчит: пробы она не просит.
    func test_the_chosen_ceiling_drives_the_deadline_and_a_cut_applies_at_once() async {
        let clock = TestClock()
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let harness = makeDelayedHarness(snapshot: utun5Snapshot(), checkLog: checks, now: { clock.now })
        harness.settings.pauseCeiling = .fiveMinutes
        harness.vm.start()
        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: geoOutcome())
        await harness.vm.awaitPendingProbe()

        clock.advance(by: 5)
        harness.checker.mode = .silent
        harness.vm.handle(.geoSchedule)
        await harness.probe.waitUntilStarted(atLeast: 2)
        await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await harness.vm.awaitPendingProbe()
        XCTAssertEqual(harness.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(harness.vm.pauseDeadline?.timeIntervalSince(clock.now), 300)

        clock.advance(by: 90)
        harness.vm.handle(.tick)
        XCTAssertEqual(harness.vm.phase.title, "Выход не подтверждён", "на полутора минутах из пяти стоим")

        let checksBefore = checks.all.count
        harness.settings.pauseCeiling = .oneMinute
        XCTAssertEqual(checks.all.count, checksBefore, "смена потолка не проверка подключения")
        XCTAssertEqual(harness.vm.pauseDeadline?.timeIntervalSince(clock.now), -30, "дедлайн пересчитан от начала стояния")

        harness.vm.handle(.tick)
        XCTAssertEqual(harness.vm.phase, .danger(.pauseExpired(ceiling: 60)))
        XCTAssertEqual(harness.signaler.batches.last?.signal, .kill)
        XCTAssertEqual(harness.log.events.first?.resolutionText, "завершено по потолку: Подтверждение не получено за 1 мин")
        harness.vm.stop()
    }

    /// п. 11: добавление цели при действующем вердикте не трогает ни запущенные, ни сеть.
    func test_adding_a_target_under_an_established_verdict_touches_nothing() async {
        let harness = makeHarness(snapshot: utun5Snapshot(), geo: geoOutcome())
        harness.vm.start()
        await harness.vm.awaitPendingProbe()
        XCTAssertEqual(harness.vm.phase.title, "На страже")
        let probes = await harness.probe.calls()
        let batches = harness.signaler.batches.count
        let events = harness.log.events.count

        harness.settings.targets += ["nano"]

        XCTAssertEqual(harness.vm.phase.title, "На страже")
        XCTAssertEqual(harness.signaler.batches.count, batches, "ни стопа, ни завершения")
        let probesAfter = await harness.probe.calls()
        XCTAssertEqual(probesAfter, probes, "пробы нет — вердикт в силе")
        XCTAssertEqual(harness.log.events.count, events, "нового эпизода нет")
    }

    /// Правка чёрного списка при действующем вердикте — переоценка: доказательство завершает сразу.
    /// Показания при этом взяты из прошлого вердикта, и запись обязана так и сказать.
    func test_blacklisting_the_current_country_terminates_by_reassessment() async {
        let harness = makeHarness(snapshot: utun5Snapshot(), geo: geoOutcome())
        harness.vm.start()
        await harness.vm.awaitPendingProbe()

        harness.settings.blockedCountryCodes = ["RU", "KZ"]

        XCTAssertEqual(harness.vm.phase, .danger(.blockedCountry(code: "KZ", source: "ipinfo")))
        XCTAssertEqual(harness.signaler.batches.last?.signal, .kill)
        XCTAssertEqual(harness.log.events.first?.kind, .terminated)
        XCTAssertEqual(harness.log.events.first?.reasonText, "Обнаружена страна KZ по данным ipinfo")
        XCTAssertEqual(
            harness.log.events.first?.diagnostics?.verdictOrigin, .established,
            "решение принято по прошлому вердикту, а не по только что ответившей пробе"
        )
    }

    /// Штатный выход снимает паузу: замороженных целей weto не оставляет.
    func test_stop_resumes_paused_targets() async {
        let harness = makeDelayedHarness(snapshot: utun5Snapshot())
        harness.vm.start()
        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await harness.vm.awaitPendingProbe()
        XCTAssertEqual(harness.signaler.batches.last?.signal, .stop)

        harness.vm.stop()

        XCTAssertEqual(harness.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(
            harness.log.events.first?.resolutionText, "возобновлено при выходе из Weto",
            "исход эпизода дописан и при выходе"
        )
        XCTAssertTrue(harness.vm.pausedProcesses.isEmpty)
    }

    /// Фоновая терминальная цель получает пометку и уведомление с подсказкой про fg.
    func test_backgrounded_terminal_target_is_flagged_and_notified() async {
        let shell = ProcessSnapshot(pid: 100, parentPID: 1, executablePath: "/bin/zsh",
                                    processGroup: 100, terminalForegroundGroup: 100)
        let nano = ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                                   processGroup: 200, terminalForegroundGroup: 100)
        let harness = makeDelayedHarness(snapshot: utun5Snapshot(),
                                         processes: [shell, nano] + defaultProcesses,
                                         executables: ["nano"])
        harness.vm.start()
        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(harness.vm.pausedProcesses.first { $0.pid == 200 }?.isBackgrounded, true)
        XCTAssertEqual(harness.notifier.backgrounded, ["nano"])
        XCTAssertFalse(harness.signaler.batches.first?.pids.contains(100) ?? true, "шелл фонового задания не трогаем")
        harness.vm.stop()
    }

    /// Дерево фонового задания: шелл держит терминал сам, цель и её потомок — в своей
    /// группе. Ровно та форма, в которой стояли процессы на машине владельца.
    private func backgroundJobTree(stopped: Bool) -> [ProcessSnapshot] {
        [
            ProcessSnapshot(pid: 100, parentPID: 1, executablePath: "/bin/zsh",
                            processGroup: 100, terminalForegroundGroup: 100),
            ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                            processGroup: 200, terminalForegroundGroup: 100, isStopped: stopped),
            ProcessSnapshot(pid: 201, parentPID: 200, executablePath: "/usr/bin/node",
                            processGroup: 200, terminalForegroundGroup: 100, isStopped: stopped),
            ProcessSnapshot(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
    }

    /// Тот самый случай с машины владельца: `claude` стоял фоновым заданием, проверка
    /// сказала «безопасно», weto послал SIGCONT — и вычеркнул запись из учёта, потому
    /// что `kill` вернул 0. Процесс проснулся, тронул tty, получил SIGTTIN и встал
    /// обратно; досылать ему сигнал стало некому, и он остался стоять на часы, а журнал
    /// написал «возобновлено». Обязательство держится до наблюдения, и следующий проход
    /// обязан послать SIGCONT снова.
    func test_a_background_target_that_falls_back_to_stopped_keeps_its_obligation() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: backgroundJobTree(stopped: false)
        )
        let ledgerStorage = InMemoryStoppedLedger()
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)

        await pauseWithABadResult(h, after: 0)

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop])
        XCTAssertEqual(h.signaler.batches.first?.pids, [200, 201], "шелла в плане нет: задание уже в фоне")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200])
        XCTAssertEqual(h.vm.pausedProcesses.first?.isBackgrounded, true)
        XCTAssertNil(h.log.events.first?.resolutionText, "стояние ещё не кончилось")

        // Теперь ядро показывает их стоящими — как и было у владельца часами.
        locator.processes = backgroundJobTree(stopped: true)

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume])
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200], "продолжение — в обратном порядке")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200, 201],
                       "отправка сигнала обязательства не снимает")
        XCTAssertNil(h.log.events.first?.resolutionText,
                     "возобновления ещё не наблюдали — заявлять его журнал не имеет права")

        // Следующий проход: процессы всё ещё стоят. Это ответ, а не ожидание.
        h.vm.handle(.tick)

        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume, .resume])
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200], "следующий проход шлёт SIGCONT снова")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200, 201],
                       "пока цель стоит, учёт её держит — иначе SIGCONT не пошлёт уже никто")
        XCTAssertEqual(
            h.log.events.first?.resolutionText,
            "не возобновлено: процесс остался остановленным — "
                + "задание ушло в фон, продолжите его в терминале командой fg",
            "журнал говорит, что случилось на самом деле"
        )
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200],
                       "цель не имеет права выглядеть возобновлённой: подсказка про fg остаётся")
        XCTAssertEqual(h.vm.pausedProcesses.first?.isBackgrounded, true)
        XCTAssertEqual(h.notifier.backgrounded, ["nano"], "уведомление про fg — одно на стояние")

        // Пользователь ввёл `fg`: цель пошла, и вот теперь обязательство снято.
        locator.processes = backgroundJobTree(stopped: false)
        h.vm.handle(.tick)

        XCTAssertEqual(ledgerStorage.load(), .entries([]), "обязательство снимает наблюдение")
        XCTAssertTrue(h.vm.pausedProcesses.isEmpty)
        h.vm.stop()
    }

    /// Исход пишется каждому процессу свой. Общий текст на весь эпизод не говорил,
    /// кто из процессов остался стоять, а кто пошёл: прежде это выручал список pid
    /// внутри текста, но в окне он был простынёй. Файл журнала обязан отвечать
    /// по каждой записи, окно склеивает разные исходы в одну строку.
    func test_each_record_gets_the_outcome_of_its_own_process() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: backgroundJobTree(stopped: false)
        )
        let ledgerStorage = InMemoryStoppedLedger()
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)

        await pauseWithABadResult(h, after: 0)
        locator.processes = backgroundJobTree(stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        // Потомок пошёл, сама цель встала обратно по SIGTTIN.
        locator.processes = backgroundJobTree(stopped: true).map {
            $0.pid == 201
                ? ProcessSnapshot(pid: 201, parentPID: 200, executablePath: "/usr/bin/node",
                                  processGroup: 200, terminalForegroundGroup: 100)
                : $0
        }
        h.vm.handle(.tick)

        let outcome = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0.resolutionText) })
        XCTAssertEqual(outcome[200], "не возобновлено: процесс остался остановленным — "
                           + "задание ушло в фон, продолжите его в терминале командой fg")
        XCTAssertEqual(outcome[201]??.hasPrefix("возобновлено: проверка подтвердила безопасный выход"), true,
                       "пошедший процесс не обязан делить чужой исход: \(String(describing: outcome[201]))")
        h.vm.stop()
    }

    /// Дерево переднего задания: терминал держит группа цели, шелл — её родитель
    /// в своей группе. Ровно та форма, ради которой шелл входит в план паузы.
    private func foregroundJobTree(stopped: Bool = false) -> [ProcessSnapshot] {
        [
            ProcessSnapshot(pid: 100, parentPID: 1, executablePath: "/bin/zsh",
                            processGroup: 100, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                            processGroup: 200, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 201, parentPID: 200, executablePath: "/usr/bin/node",
                            processGroup: 200, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
    }

    private func makeForegroundJobHarness(
        stopped: Bool = false,
        ledgerStorage: InMemoryStoppedLedger = InMemoryStoppedLedger()
    ) -> (h: DelayedHarness, locator: MutableLocator, ledgerStorage: InMemoryStoppedLedger) {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: foregroundJobTree(stopped: stopped)
        )
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)
        return (h, locator, ledgerStorage)
    }

    /// Инвариант: всё, чему weto послал SIGSTOP, объяснено журналом завершений.
    /// Шелл цели — не цель, но встал он по нашей воле, и без записи заморозка
    /// прослеживалась только по `stopped.json`, который вычёркивает запись при первом
    /// же наблюдении. Проверяется не список pid из плана, а сами отправленные сигналы:
    /// путь, замораживающий что-то мимо журнала, обязан валиться здесь.
    func test_every_process_sent_sigstop_has_a_record_in_the_episode() async {
        let (h, _, _) = makeForegroundJobHarness()

        await pauseWithABadResult(h, after: 0)

        let stopped = h.signaler.batches.filter { $0.signal == .stop }.flatMap(\.pids)
        XCTAssertEqual(stopped, [100, 200, 201], "шелл раньше цели — порядок сигналов прежний")
        let episode = h.log.events.first?.episodeID
        XCTAssertNotNil(episode)
        let episodeEvents = h.log.events.filter { $0.episodeID == episode }
        XCTAssertEqual(Set(episodeEvents.map(\.pid)), Set(stopped),
                       "каждый SIGSTOP объяснён записью того же эпизода")
        XCTAssertEqual(episodeEvents.count, stopped.count, "и ровно одной записью на pid")
        XCTAssertEqual(Set(episodeEvents.map(\.kind)), [.paused])
        XCTAssertEqual(Set(episodeEvents.map(\.reasonText)),
                       ["Не удалось определить внешний адрес: таймаут запроса"],
                       "причина у эпизода одна на всех")

        let shell = episodeEvents.first { $0.pid == 100 }
        XCTAssertEqual(shell?.matchedBy, .shell, "шелл — не цель, и запись говорит это прямо")
        XCTAssertEqual(shell?.targetName, "nano", "ради чьего терминала он встал")
        XCTAssertEqual(shell?.executablePath, "/bin/zsh")
        XCTAssertEqual(shell?.parentPID, 1)
        XCTAssertEqual(h.log.events.first { $0.pid == 201 }?.matchedBy, .descendant)
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200],
                       "пилюля остаётся у цели: шелл целью не становится")
        XCTAssertTrue(h.notifier.backgrounded.isEmpty, "переднее задание в фон не уходило")
        h.vm.stop()
    }

    /// Исход эпизода дописывается и шеллу: один эпизод объясняет заморозку целиком —
    /// кто встал, почему и чем это кончилось.
    func test_the_shell_record_gets_the_same_resolution_as_its_target() async {
        let (h, locator, _) = makeForegroundJobHarness()

        await pauseWithABadResult(h, after: 0)
        XCTAssertNil(h.log.events.first?.resolutionText, "стояние ещё не кончилось")

        // Цели и шелл стоят, проверка сказала «безопасно» — SIGCONT ушёл.
        locator.processes = foregroundJobTree(stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200, 100],
                       "продолжение — в обратном порядке, шелл последним")

        // Ядро показало их идущими: возобновление наблюдалось, эпизод закрыт.
        locator.processes = foregroundJobTree(stopped: false)
        h.vm.handle(.tick)

        let resolutions = Set(h.log.events.map(\.resolutionText))
        XCTAssertEqual(resolutions,
                       ["возобновлено: проверка подтвердила безопасный выход: 203.0.113.28, KZ"],
                       "исход один на весь эпизод, включая шелл")

        let events = h.log.events.count
        h.vm.handle(.tick)
        XCTAssertEqual(h.log.events.count, events, "второй записи про те же pid не бывает")
        h.vm.stop()
    }

    /// На пути завершения `ProcessEnforcer.terminate` шлёт SIGKILL только совпавшим
    /// под правило и их потомкам — шелл, вошедший в план ради терминала цели,
    /// под правило не подходит и получает SIGCONT. Запись шелла обязана говорить
    /// это прямо: «завершено» на живой, продолженный процесс — та же ложь,
    /// которую этот файл проверяет для пути возобновления чуть выше.
    func test_the_shell_record_is_released_not_terminated_on_the_kill_path() async {
        let (h, locator, _) = makeForegroundJobHarness()

        await pauseWithABadResult(h, after: 0)
        XCTAssertNil(h.log.events.first?.resolutionText, "стояние ещё не кончилось")

        // Цели и шелл стоят, проверка называет заблокированную страну — доказательство.
        locator.processes = foregroundJobTree(stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome(primary: "RU"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.signaler.killedBatches, [[200, 201]],
                       "SIGKILL — цели и её потомку, шелл не под правилом")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(h.signaler.batches.last?.pids, [100],
                       "шелл жив: под доказательство он не попадает")

        let byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        XCTAssertEqual(
            byPID[200]?.resolutionText,
            "завершено по доказательству: Обнаружена страна RU по данным ipinfo"
        )
        XCTAssertEqual(
            byPID[201]?.resolutionText,
            "завершено по доказательству: Обнаружена страна RU по данным ipinfo"
        )
        XCTAssertEqual(
            byPID[100]?.resolutionText,
            "продолжен: цель завершена по доказательству: Обнаружена страна RU по данным ipinfo",
            "шелл — не цель: он продолжен, а не завершён, и запись обязана сказать это прямо"
        )
        h.vm.stop()
    }

    /// Две цели под одной паузой: терминальная `nano` со своим шеллом переднего задания
    /// и приложение, стоящее само по себе. Ровно та форма, в которой одну цель снимают
    /// с охраны, а вторая обязана остаться стоять.
    private func twoTargetsTree(stopped: Bool, appStopped: Bool? = nil) -> [ProcessSnapshot] {
        [
            ProcessSnapshot(pid: 100, parentPID: 1, executablePath: "/bin/zsh",
                            processGroup: 100, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                            processGroup: 200, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 201, parentPID: 200, executablePath: "/usr/bin/node",
                            processGroup: 200, terminalForegroundGroup: 200, isStopped: stopped),
            ProcessSnapshot(pid: 500, executablePath: "\(targetPath)/Contents/MacOS/Target",
                            isStopped: appStopped ?? stopped),
            ProcessSnapshot(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
    }

    /// Цель, снятую с охраны под паузой, weto обязан отпустить тем же проходом.
    /// Пилюля у неё исчезала сразу, а SIGCONT не уходил вовсе: процесс стоял до исхода
    /// эпизода — то есть до минуты потолка, — уже после того, как пользователь сказал
    /// «это больше не моё». Держать не своё weto права не имеет.
    func test_a_target_removed_from_the_guard_while_standing_is_released_at_once() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: twoTargetsTree(stopped: false)
        )
        let ledgerStorage = InMemoryStoppedLedger()
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)

        await pauseWithABadResult(h, after: 0)

        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop])
        XCTAssertEqual(h.signaler.batches.first?.pids, [100, 500, 200, 201],
                       "шелл раньше цели, родитель раньше потомка")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [100, 500, 200, 201])
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid).sorted(), [200, 500])
        let episode = h.log.events.first?.episodeID

        // Ядро показывает всех стоящими, и пользователь снимает с охраны приложение.
        locator.processes = twoTargetsTree(stopped: true)
        h.settings.targets = ["nano"]
        h.vm.handle(.tick)

        let resumed = h.signaler.batches.filter { $0.signal == .resume }
        XCTAssertFalse(resumed.isEmpty, "снятая с охраны цель обязана получить SIGCONT")
        XCTAssertEqual(Set(resumed.flatMap(\.pids)), [500],
                       "продолжение — только снятой цели: чужой терминал не трогаем")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [100, 500, 200, 201],
                       "отправка сигнала обязательства не снимает: снимает наблюдение")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200], "пилюля снятой цели исчезла")
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён", "эпизод продолжается")

        var byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        XCTAssertEqual(byPID[500]?.resolutionText,
                       "не подтверждено: цель снята с охраны, продолжение отправлено — "
                           + "результат ещё не наблюдался",
                       "сигнал ушёл, а результата ещё никто не видел")
        XCTAssertNil(byPID[200]?.resolutionText, "у оставшейся цели стояние не кончилось")
        XCTAssertNil(byPID[100]?.resolutionText)

        // Ядро показало снятую цель идущей: вот теперь обязательство исполнено.
        locator.processes = twoTargetsTree(stopped: true, appStopped: false)
        h.vm.handle(.tick)

        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [100, 200, 201],
                       "из учёта запись уходит по наблюдению")
        byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        XCTAssertEqual(byPID[500]?.resolutionText, "продолжен: цель снята с охраны",
                       "журнал говорит, почему процесс отпущен, а не выдаёт чужой исход")
        XCTAssertEqual(byPID[500]?.kind, .paused, "запись та же самая, второй про тот же pid нет")
        XCTAssertEqual(h.log.events.filter { $0.pid == 500 }.count, 1)
        XCTAssertEqual(h.log.events.filter { $0.episodeID == episode }.count, 4,
                       "эпизод остался один на всю заморозку")
        XCTAssertNil(byPID[200]?.resolutionText, "оставшаяся цель по-прежнему стоит")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200])

        // Эпизод кончился безопасным выходом: исход достался оставшимся записям,
        // а отпущенной — нет, её стояние кончилось раньше и по другой причине.
        locator.processes = twoTargetsTree(stopped: false)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        h.vm.handle(.tick)

        byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        XCTAssertEqual(byPID[500]?.resolutionText, "продолжен: цель снята с охраны",
                       "общий исход эпизода чужую запись не переписывает")
        XCTAssertEqual(byPID[200]?.resolutionText,
                       "возобновлено: проверка подтвердила безопасный выход: 203.0.113.28, KZ")
        h.vm.stop()
    }

    /// Шелл — не цель: он стоит ради терминала цели, с которой его взяли, и отпустить
    /// его раньше неё значит отдать ей терминал обратно и получить `SIGTTIN`. Поэтому
    /// он освобождается только тогда, когда держать ему больше некого, — и последним
    /// в партии, как того требует порядок сигналов.
    func test_the_shell_is_released_only_when_the_last_guarded_entry_is_gone() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: foregroundJobTree(stopped: false)
        )
        let ledgerStorage = InMemoryStoppedLedger()
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)

        await pauseWithABadResult(h, after: 0)
        XCTAssertEqual(h.signaler.batches.first?.pids, [100, 200, 201])

        // Снимаем с охраны единственную стоящую цель. Приложение в целях остаётся,
        // но его процесса в системе нет — охране больше некого держать.
        locator.processes = foregroundJobTree(stopped: true)
        h.settings.targets = [targetBundleID]
        h.vm.handle(.tick)

        let resumed = h.signaler.batches.filter { $0.signal == .resume }
        XCTAssertEqual(resumed.first?.pids, [201, 200, 100],
                       "обратный стоп-порядок: потомок, цель, и шелл последним")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [100, 200, 201],
                       "обязательство держится до наблюдения")

        var byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        for pid in [100, 200, 201] as [Int32] {
            XCTAssertEqual(byPID[pid]?.resolutionText,
                           "не подтверждено: цель снята с охраны, продолжение отправлено — "
                               + "результат ещё не наблюдался",
                           "заморозку объясняет журнал, включая шелл: pid \(pid)")
        }

        // Ядро показало их идущими.
        locator.processes = foregroundJobTree(stopped: false)
        h.vm.handle(.tick)

        XCTAssertEqual(ledgerStorage.load(), .entries([]), "учёт опустел по наблюдению")
        byPID = Dictionary(uniqueKeysWithValues: h.log.events.map { ($0.pid, $0) })
        for pid in [100, 200, 201] as [Int32] {
            XCTAssertEqual(byPID[pid]?.resolutionText, "продолжен: цель снята с охраны",
                           "исход честный у всех записей эпизода: pid \(pid)")
        }
        XCTAssertTrue(h.vm.pausedProcesses.isEmpty, "стоящих целей больше нет")
        h.vm.stop()
    }

    /// Тот же сеанс с фоновым заданием, но собранный один раз: локатор меняет состояние
    /// процессов по ходу теста, учёт живёт своим хранилищем.
    /// Хороший ответ на пробу холодного старта и такт после него: цели снова идут,
    /// и обязательства учёта разбирает наблюдение, как при любом снятии паузы.
    private func answerTheColdStart(_ h: DelayedHarness) async {
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        h.vm.handle(.tick)
    }

    private func makeBackgroundJobHarness(
        stopped: Bool = false,
        checkLog: CheckLogStore = CheckLogStore(storage: InMemoryCheckLog()),
        ledgerStorage: InMemoryStoppedLedger = InMemoryStoppedLedger(),
        now: @escaping () -> Date = Date.init
    ) -> (h: DelayedHarness, locator: MutableLocator, ledgerStorage: InMemoryStoppedLedger) {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: backgroundJobTree(stopped: stopped)
        )
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), checkLog: checkLog, now: now,
                                   executables: ["nano"],
                                   ledger: StoppedLedger(storage: ledgerStorage), locator: locator)
        return (h, locator, ledgerStorage)
    }

    /// Штатный выход при стоящих целях — самый частый способ закончить паузу, и заявлять
    /// в нём отказ нельзя: стоящими записи показал обход, снятый ДО SIGCONT, а такта,
    /// который увидел бы ответ, больше не будет. Журнал говорит ровно установленное:
    /// сигнал отправлен, результат не наблюдался, проверка — при следующем запуске.
    func test_stopping_the_guard_while_targets_stand_reports_an_unconfirmed_signal() async {
        let (h, locator, ledgerStorage) = makeBackgroundJobHarness()

        await pauseWithABadResult(h, after: 0)
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop])
        locator.processes = backgroundJobTree(stopped: true)

        h.vm.stop()

        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200],
                       "обязательство исполняется и на выходе: продолжение в обратном порядке")
        XCTAssertEqual(
            h.log.events.first?.resolutionText,
            "продолжено при выходе из Weto — пошёл ли процесс, "
                + "Weto проверит при следующем запуске",
            "ни «возобновлено», ни «не возобновлено»: наблюдения не было вовсе"
        )
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200, 201],
                       "записи достаются следующему запуску — восстановление настоящее")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200],
                       "цель по-прежнему стоит: пилюля не имеет права исчезнуть")
    }

    /// Удаление — единственный выход, после которого следующего запуска не будет:
    /// учёт сносится вместе с приложением. Поэтому здесь обязательство исполняет
    /// наблюдение, а не отправка: повторный SIGCONT уходит, пока ядро не покажет
    /// процесс идущим.
    func test_confirming_resumption_releases_what_the_first_signal_did_not() async {
        let ledgerStorage = InMemoryStoppedLedger()
        let (h, locator, _) = makeForegroundJobHarness(ledgerStorage: ledgerStorage)

        await pauseWithABadResult(h, after: 0)
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop])
        locator.processes = foregroundJobTree(stopped: true)

        h.vm.stop()
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [100, 200, 201],
                       "выход наблюдать результат не мог: стоящими записи показал обход до сигнала")
        let resolution = h.log.events.first?.resolutionText

        // Процессы поднялись — и только теперь обязательство снято.
        locator.processes = foregroundJobTree(stopped: false)
        let standing = h.vm.confirmResumed()

        XCTAssertTrue(standing.isEmpty, "обход показал процессы идущими — стоять некому")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200, 100],
                       "порядок тот же обратный стоп-порядку: подтверждение — не отдельная дорога")
        XCTAssertEqual(ledgerStorage.load(), .entries([]),
                       "учёт опустел по наблюдению — и только теперь его можно сносить")
        XCTAssertEqual(h.log.events.first?.resolutionText, resolution,
                       "исход эпизода записал выход, и второй раз его не переписывают")
    }

    /// Тот, кто отвечает стопом на каждый сигнал, остаётся названным: удалять
    /// молча поверх него нельзя — это чужой замороженный процесс навсегда.
    func test_a_process_that_keeps_standing_is_reported_by_name() async {
        let ledgerStorage = InMemoryStoppedLedger()
        let (h, locator, _) = makeForegroundJobHarness(ledgerStorage: ledgerStorage)

        await pauseWithABadResult(h, after: 0)
        locator.processes = foregroundJobTree(stopped: true)
        h.vm.stop()

        // Настоящее фоновое задание: шелл и потомок пошли, а цель тут же тронула
        // tty, получила SIGTTIN и встала обратно.
        locator.processes = foregroundJobTree(stopped: false).map {
            $0.pid == 200
                ? ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                                  processGroup: 200, terminalForegroundGroup: 200, isStopped: true)
                : $0
        }
        let standing = h.vm.confirmResumed()

        XCTAssertEqual(standing.map(\.pid), [200], "шелл и потомок пошли, а цель стоит")
        XCTAssertEqual(standing.first?.executablePath, "/usr/bin/pico",
                       "имя показать пользователю есть чем: путь едет из учёта")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200],
                       "наблюдённые ушли, а неподтверждённая запись держится")

        // Досылка не кончается: пока ядро не показало процесс идущим, каждое
        // подтверждение шлёт ему SIGCONT заново.
        let again = h.vm.confirmResumed()

        XCTAssertEqual(again.map(\.pid), [200])
        XCTAssertEqual(h.signaler.batches.last?.pids, [200])

        // Пользователь ввёл `fg` — и обязательство исполнено наблюдением.
        locator.processes = foregroundJobTree(stopped: false)

        XCTAssertTrue(h.vm.confirmResumed().isEmpty)
        XCTAssertEqual(ledgerStorage.load(), .entries([]))
    }

    /// Учёт, доживший до нового запуска, обязан быть видимым: и пилюлей, и следом
    /// в обоих журналах. Без этого пользователь после падения weto получал SIGCONT
    /// раз в секунду и ни слова: ни пилюли, ни подсказки про `fg`, ни записи.
    func test_a_standing_orphan_is_visible_after_a_restart() async {
        let ledgerStorage = InMemoryStoppedLedger()
        let moment = Date(timeIntervalSince1970: 1_000)
        ledgerStorage.save([
            StoppedProcess(pid: 200, executablePath: "/usr/bin/pico", stoppedAt: moment, isShell: false),
            StoppedProcess(pid: 201, executablePath: "/usr/bin/node", stoppedAt: moment, isShell: false)
        ])
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let (h, _, _) = makeBackgroundJobHarness(stopped: true, checkLog: checks,
                                                 ledgerStorage: ledgerStorage)

        h.vm.start()
        // Холодный старт держит цели до ответа: стоящую с прошлой жизни он забирает
        // к себе, а наблюдать её ответ на SIGCONT можно, только когда цели снова идут.
        await answerTheColdStart(h)

        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200], "стоящая цель обязана быть в попапе")
        XCTAssertEqual(h.vm.pausedProcesses.first?.isBackgrounded, true,
                       "цель ответила стопом на свой SIGCONT — подсказка про fg и «Показать терминал»")
        XCTAssertEqual(h.vm.pausedProcesses.first?.since, moment, "стоит она с прошлой жизни weto")
        XCTAssertEqual(h.notifier.backgrounded, ["nano"], "уведомление одно")

        let traces = checks.all.filter { $0.trigger == .startupRecovery }
        XCTAssertEqual(traces.count, 1, "одна запись на восстановление, а не на такт")
        XCTAssertEqual(traces.first?.outcome, .standingProcessesRemain)
        XCTAssertEqual(traces.first?.detail,
                       "учёт остановленных: процессы [200, 201] стояли на старте — "
                           + "продолжение отправлено, дальше их ведёт такт охраны")
        XCTAssertEqual(h.log.events.map(\.pid), [200, 201],
                       "журнал завершений объясняет каждое стояние, а не только своё")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200, 201],
                       "обязательство держится до наблюдения и после перезапуска")
        h.vm.stop()
    }

    /// Стоявшие с прошлой жизни weto пошли от SIGCONT восстановления, и пауза холодного
    /// старта ставит их снова. Их стояние уже объяснено эпизодом восстановления: второй
    /// записи про те же pid нет, а пилюля помнит, с какого времени они стоят.
    func test_the_cold_start_pause_after_recovery_writes_no_second_record() async {
        let ledgerStorage = InMemoryStoppedLedger()
        let moment = Date(timeIntervalSince1970: 1_000)
        ledgerStorage.save([
            StoppedProcess(pid: 100, executablePath: "/bin/zsh", stoppedAt: moment, isShell: true),
            StoppedProcess(pid: 200, executablePath: "/usr/bin/pico", stoppedAt: moment, isShell: false),
            StoppedProcess(pid: 201, executablePath: "/usr/bin/node", stoppedAt: moment, isShell: false)
        ])
        let (h, locator, _) = makeForegroundJobHarness(stopped: true, ledgerStorage: ledgerStorage)
        h.signaler.onSend = { signal, _ in
            if signal == .resume { locator.processes = self.foregroundJobTree(stopped: false) }
        }

        h.vm.start()

        XCTAssertEqual(h.signaler.batches.map(\.signal), [.resume, .stop],
                       "восстановление продолжило, холодный старт поставил снова")
        XCTAssertEqual(Set(h.log.events.map(\.reasonText)), [GuardVM.recoveryReasonText],
                       "стояние объяснено эпизодом восстановления, второй записи нет")
        XCTAssertEqual(h.log.events.count, 3)
        XCTAssertEqual(h.vm.pausedProcesses.first?.since, moment, "стоит она с прошлой жизни weto")
        h.vm.stop()
    }

    /// «Почему этот процесс стоял» спрашивают у журнала завершений, а не у `stopped.json`:
    /// учёт вычёркивает запись в тот миг, когда процесс увиден идущим, и заморозка
    /// становилась непрослеживаемой. Стоящие с прошлого запуска заводят свой эпизод —
    /// пробы за ними нет, и причина обязана говорить это прямо.
    func test_processes_found_standing_at_startup_get_their_own_journal_episode() async {
        let ledgerStorage = InMemoryStoppedLedger()
        let moment = Date(timeIntervalSince1970: 1_000)
        ledgerStorage.save([
            StoppedProcess(pid: 100, executablePath: "/bin/zsh", stoppedAt: moment, isShell: true),
            StoppedProcess(pid: 200, executablePath: "/usr/bin/pico", stoppedAt: moment, isShell: false),
            StoppedProcess(pid: 201, executablePath: "/usr/bin/node", stoppedAt: moment, isShell: false)
        ])
        let (h, locator, _) = makeForegroundJobHarness(stopped: true, ledgerStorage: ledgerStorage)

        h.vm.start()
        await answerTheColdStart(h)

        XCTAssertEqual(Set(h.log.events.map(\.pid)), [100, 200, 201],
                       "объяснён каждый, кого weto застал стоящим")
        XCTAssertEqual(Set(h.log.events.map(\.episodeID)).count, 1, "это один эпизод")
        XCTAssertEqual(Set(h.log.events.map(\.kind)), [.paused])
        XCTAssertEqual(Set(h.log.events.map(\.reasonText)), [GuardVM.recoveryReasonText])
        XCTAssertEqual(Set(h.log.events.map(\.date)), [moment],
                       "стоят они с прошлой жизни weto, а не с момента, когда мы это заметили")
        XCTAssertEqual(h.log.events.first { $0.pid == 100 }?.matchedBy, .shell,
                       "шелл остался шеллом и через перезапуск: это знает учёт")
        XCTAssertEqual(h.log.events.first { $0.pid == 100 }?.targetName, "zsh",
                       "цели у него нет — именем служит сам бинарник")
        XCTAssertEqual(h.log.events.first { $0.pid == 200 }?.targetName, "nano")
        XCTAssertEqual(h.log.events.first { $0.pid == 200 }?.matchedBy, .rule,
                       "цель совпала сама, а не как чей-то потомок")
        XCTAssertEqual(h.log.events.first { $0.pid == 201 }?.matchedBy, .descendant,
                       "201 — потомок 200, и это знает обход, а не только учёт: "
                           + "иначе карточка теряла бы «потомок 200»")
        // Исход дописывается по тому же правилу, что и эпизоду паузы: SIGCONT ушёл
        // на старте, а первый же такт увидел их всё ещё стоящими — это ответ, и журнал
        // называет его, не выдавая отправку сигнала за возобновление.
        XCTAssertEqual(
            Set(h.log.events.map(\.resolutionText)),
            ["не возобновлено: процесс остался остановленным — "
                + "задание ушло в фон, продолжите его в терминале командой fg"],
            "исход один на весь эпизод, включая шелл"
        )

        // Пользователь ввёл `fg`: процессы пошли, обязательство снято наблюдением —
        // и второго эпизода про то же стояние журнал не заводит.
        let events = h.log.events.count
        locator.processes = foregroundJobTree(stopped: false)
        h.vm.handle(.tick)

        XCTAssertEqual(h.log.events.count, events, "эпизод восстановления один на запуск")
        XCTAssertEqual(ledgerStorage.load(), .entries([]), "обязательство снимает наблюдение")
        h.vm.stop()
    }

    /// Плохой результат внутри окна наблюдения: SIGCONT ушёл, цель ожила, эпизод уже
    /// закрыт исходом — и вердикт снова стал плохим. Цель честно останавливается заново,
    /// и это событие: прежде запись в учёте, дожившая с прошлой паузы, глушила его совсем
    /// (ни записи, ни пилюли, ни уведомления про стоящий процесс).
    func test_a_target_stopped_again_after_the_episode_closed_is_recorded_anew() async {
        let (h, locator, _) = makeBackgroundJobHarness()

        await pauseWithABadResult(h, after: 0)
        let firstEpisode = h.log.events.first?.episodeID
        XCTAssertEqual(h.log.events.map(\.pid), [200, 201])

        // Цели стоят, проверка сказала «безопасно» — SIGCONT ушёл, ответ ещё не наблюдался.
        locator.processes = backgroundJobTree(stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        // Следующий проход видит их стоящими: это ответ, и эпизод получает исход.
        h.vm.handle(.tick)
        XCTAssertNotNil(h.log.events.first?.resolutionText)

        // Пользователь ввёл `fg`, цели пошли — а вердикт тем же проходом стал плохим.
        locator.processes = backgroundJobTree(stopped: false)
        await pauseWithABadResult(h, after: 2)

        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume, .resume, .stop])
        XCTAssertEqual(h.signaler.batches.last?.pids, [200, 201], "ожившая цель встаёт заново")
        XCTAssertEqual(h.log.events.count, 4, "новое стояние — новые записи")
        XCTAssertEqual(h.log.events.prefix(2).map(\.pid), [200, 201], "свежие записи первыми")
        XCTAssertNotEqual(h.log.events.first?.episodeID, firstEpisode, "эпизод другой")
        XCTAssertNil(h.log.events.first?.resolutionText, "новое стояние ещё не кончилось")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200])

        // Внутри одного эпизода повтора нет: цель, ожившая под паузой, получает SIGSTOP
        // снова, но второй записи о том же pid журнал не заводит.
        locator.processes = backgroundJobTree(stopped: false)
        h.vm.handle(.appLaunched(bundleID: targetBundleID))

        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume, .resume, .stop, .stop])
        XCTAssertEqual(h.log.events.count, 4, "повторной записи о том же pid эпизод не допускает")
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200], "и второй пилюли тоже")
    }

    /// Пилюля, дожившая до нового эпизода, обязана взять его момент: отсчёт на ней идёт
    /// до потолка паузы, а потолок считается от начала ЭТОЙ паузы. Со старым `since`
    /// пилюля показывала стояние тем более давнее, чем дольше цель простояла в прошлый
    /// раз, — то есть отсчёт, который у охраны не значит ничего.
    func test_a_pill_surviving_into_a_new_episode_adopts_the_new_moment() async {
        let clock = TestClock()
        let (h, locator, _) = makeBackgroundJobHarness(now: { clock.now })

        await pauseWithABadResult(h, after: 0)
        let firstMoment = h.vm.pausedProcesses.first?.since
        XCTAssertEqual(firstMoment, clock.now, "первая пауза началась сейчас")

        // Проверка сказала «безопасно»: SIGCONT ушёл, следующий проход увидел цели
        // идущими — эпизод закрыт исходом. Пилюля при этом уходит вместе с эпизодом.
        locator.processes = backgroundJobTree(stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        h.vm.handle(.tick)

        // Цель всё ещё стоит по своему SIGTTIN, поэтому пилюля с прошлого эпизода жива —
        // и именно она доживает до нового стояния.
        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200], "пилюля дожила до нового эпизода")
        XCTAssertEqual(h.vm.pausedProcesses.first?.since, firstMoment, "пока эпизод один — момент прежний")

        clock.advance(by: 120)
        locator.processes = backgroundJobTree(stopped: false)
        await pauseWithABadResult(h, after: 2)

        XCTAssertEqual(h.vm.pausedProcesses.map(\.pid), [200])
        XCTAssertEqual(h.vm.pausedProcesses.first?.since, clock.now,
                       "новый эпизод — новый момент: отсчёт идёт от начала этой паузы")
        XCTAssertEqual(h.vm.pausedProcesses.first?.isBackgrounded, true,
                       "признак «вернулось в фон» остаётся от наблюдения, а не от догадки плана")
    }

    /// Настоящее фоновое задание отвечает стопом на каждый SIGCONT, и досылать ему
    /// сигнал вечно нельзя: свои запись и уведомление weto не повторяет, а `notify`
    /// у zsh включён по умолчанию — терминал печатал `suspended (tty input)` раз
    /// в секунду до самого `fg`. Обязательство при этом остаётся: его исполняет
    /// штатный выход.
    func test_a_job_that_keeps_answering_with_a_stop_is_no_longer_poked() async {
        let (h, locator, ledgerStorage) = makeBackgroundJobHarness()

        await pauseWithABadResult(h, after: 0)
        locator.processes = backgroundJobTree(stopped: true)

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        for _ in 0..<10 { h.vm.handle(.tick) }

        let resumes = h.signaler.batches.filter { $0.signal == .resume }
        XCTAssertEqual(resumes.count, Constants.resumeRetryLimit + 1,
                       "первый сигнал плюс попытки — и ни одной сверх лимита")
        XCTAssertTrue(resumes.allSatisfy { $0.pids == [201, 200] }, "порядок продолжения не меняется")
        XCTAssertEqual(ledgerStorage.load().entries.map(\.pid), [200, 201],
                       "перестали трогать — не значит забыли: обязательство держит учёт")
        XCTAssertEqual(h.notifier.backgrounded, ["nano"], "уведомление одно на стояние")

        h.vm.stop()

        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(h.signaler.batches.last?.pids, [201, 200],
                       "штатный выход исполняет обязательство несмотря на остановленные попытки")
    }

    /// Потолок паузы виден интерфейсу только пока цели стоят — со старта, который
    /// ставит их до ответа, и до отмены паузы.
    func test_pause_deadline_exists_only_while_the_targets_stand() async {
        let harness = makeDelayedHarness(snapshot: utun5Snapshot())
        harness.vm.start()

        XCTAssertNotNil(harness.vm.pauseDeadline, "цели стоят с холодного старта")

        await harness.probe.waitUntilStarted()
        await harness.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await harness.vm.awaitPendingProbe()

        XCTAssertEqual(
            harness.vm.pauseDeadline?.timeIntervalSince(harness.vm.phase.pausedSince ?? Date()),
            PauseCeiling.standard.seconds
        )

        harness.vm.handle(.geoSchedule)
        await harness.probe.waitUntilStarted(atLeast: 2)
        await harness.probe.resumeFirst(with: geoOutcome())
        await harness.vm.awaitPendingProbe()

        XCTAssertNil(harness.vm.pauseDeadline, "цели работают — отсчёта нет")
        harness.vm.stop()
    }

    /// Учёт остановленных, не прочитавшийся с диска, обязан оставить след: обязательство
    /// «вернуть остановленным SIGCONT» в этот запуск выполнено не было, и молчаливое
    /// пустое чтение неотличимо от «нечего возобновлять».
    func test_a_corrupted_stopped_ledger_leaves_a_trace_in_the_check_log() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let harness = makeDelayedHarness(
            snapshot: utun5Snapshot(),
            checkLog: checks,
            ledger: StoppedLedger(storage: CorruptedStoppedLedger())
        )

        harness.vm.start()

        let trace = checks.all.first { $0.trigger == .startupRecovery }
        XCTAssertNotNil(trace, "старт с испорченным учётом обязан попасть в журнал проверок")
        XCTAssertEqual(trace?.outcome, .ledgerUnreadable)
        XCTAssertEqual(trace?.detail, "учёт остановленных процессов не прочитан: возобновлять нечего")
        harness.vm.stop()
    }

    /// Пилюля «Показать терминал» спрашивает границу про тот самый pid.
    func test_show_terminal_asks_the_locator_about_that_pid() {
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let terminals = SpyTerminalLocator()
        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: utun5Snapshot()),
            geoProbe: StubGeoProbe(geoOutcome()),
            ipChecker: StubIPChecker(),
            locator: StubLocator(
                bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
                processes: defaultProcesses
            ),
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            terminalLocator: terminals,
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 10
        )

        vm.showTerminal(for: 500)

        XCTAssertEqual(terminals.asked, [500])
    }

    // MARK: - Честность журнала: ревью задачи 15

    /// Завершение после «Помех» — первое завершение своего эпизода, а не «запуск запрещён».
    ///
    /// Дедупликация записей и причин снималась только на «На страже», а «Помехи» — путь
    /// рабочий: 429 от ipinfo приходит регулярно, и адрес называет резервный сервис.
    /// Доказательство после них получало `kind: .launchBlocked`, а при совпавшем pid
    /// не давало ни записи, ни уведомления — ровно в тот момент, когда цели умирают.
    func test_a_kill_after_interference_is_a_first_kill_again() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: defaultProcesses
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let notifier = SpyNotifier()
        let log = EventLogStore(storage: InMemoryEventLog())
        let probe = DelayedGeoProbe()
        let checker = StubIPChecker()
        let vm = GuardVM(
            settings: settings,
            eventLog: log,
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: probe,
            ipChecker: checker,
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: notifier,
            events: ManualEventSource(),
            debounceInterval: 0
        )

        vm.handle(.networkPath)
        await probe.waitUntilStarted()
        await probe.resumeFirst(with: geoOutcome())
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase.title, "На страже")

        // Клиент закрылся: доказательство и завершение.
        locator.processes = processesWithoutVPNApp
        vm.handle(.appTerminated(bundleID: vpnAppID))

        XCTAssertEqual(vm.phase, .danger(.vpnAppNotRunning))
        XCTAssertEqual(log.events.first?.kind, .terminated)
        XCTAssertEqual(notifier.terminated.count, 1)
        let firstEpisode = log.events.first?.episodeID
        let eventsAfterFirstKill = log.events.count

        // Сервисы адреса молчат, ipinfo называет прежний адрес — доказанная неизменность
        // выхода: цели работают, и клиент к этому времени снова поднят.
        locator.processes = defaultProcesses
        checker.mode = .silent
        vm.handle(.geoSchedule)
        await probe.waitUntilStarted(atLeast: 2)
        await probe.resumeFirst(with: geoOutcome())
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase.title, "На страже")
        XCTAssertEqual(vm.statusColor, .yellow, "адрес доказанно тот же, а не свежий safe — зелёный тут врал бы")
        XCTAssertEqual(vm.phase.action, .run, "цели снова работают")

        // Клиент закрылся снова: те же pid и та же улика, но эпизод новый.
        locator.processes = processesWithoutVPNApp
        vm.handle(.appTerminated(bundleID: vpnAppID))

        XCTAssertEqual(vm.phase, .danger(.vpnAppNotRunning))
        XCTAssertEqual(log.events.first?.kind, .terminated,
                       "первое завершение эпизода — не «запуск запрещён»")
        XCTAssertNotEqual(log.events.first?.episodeID, firstEpisode, "и эпизод у него свой")
        XCTAssertEqual(log.events.count, eventsAfterFirstKill + 2,
                       "две записи на проход: обе цели описаны заново")
        XCTAssertEqual(notifier.terminated.count, 2, "пользователь узнаёт и о втором завершении")
    }

    /// Смена пути под паузой ничего не меняет — ни фазу, ни причину, ни отсчёт.
    ///
    /// Потолок считается от начала паузы, а «вердикта нет» результатом не является:
    /// иначе минуту стояния можно было бы продлевать сменами пути без конца, и цели
    /// висели бы замороженными сколько угодно долго. Записи эпизода остаются при своей
    /// причине, вторых записей про те же pid не появляется.
    func test_a_path_change_under_the_pause_changes_neither_the_episode_nor_the_ceiling() async {
        let clock = TestClock()
        let h = makeDelayedHarness(snapshot: healthySnapshot(), now: { clock.now })
        h.vm.start()
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        await pauseWithABadResult(h, after: 1)
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.log.events.first?.reasonText,
                       "Не удалось определить внешний адрес: таймаут запроса")
        let episode = h.log.events.first?.episodeID
        let recordsBefore = h.log.events.count
        let deadline = h.vm.pauseDeadline

        // Туннель переподключился: выход другой, а цели те же и стоят.
        clock.advance(by: 20)
        h.network.snapshotValue = directSnapshot()
        h.vm.handle(.networkPath)

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён", "стоящую фазу смена пути не отменяет")
        XCTAssertEqual(h.vm.pauseDeadline, deadline, "и отсчёт не перезапускает")
        XCTAssertEqual(h.log.events.count, recordsBefore, "вторых записей про те же pid нет")
        let kept = h.log.events.filter { $0.episodeID == episode }
        XCTAssertEqual(kept.count, 2, "эпизод тот же, и записи в нём те же")
        XCTAssertEqual(
            Set(kept.map(\.reasonText)),
            ["Не удалось определить внешний адрес: таймаут запроса"],
            "весь эпизод говорит то, что цели и остановило"
        )

        // Потолок доедает минуту, начатую плохим результатом, а не смену пути.
        clock.advance(by: PauseCeiling.standard.seconds - 20 + 1)
        h.vm.handle(.tick)

        XCTAssertEqual(h.vm.phase, .danger(.pauseExpired(ceiling: 60)))
        let closed = h.log.events.filter { $0.episodeID == episode }
        XCTAssertEqual(
            Set(closed.map(\.resolutionText)),
            ["завершено по потолку: Подтверждение не получено за 1 мин"]
        )
        XCTAssertEqual(
            Set(closed.map(\.reasonText)),
            ["Не удалось определить внешний адрес: таймаут запроса"],
            "исход дописан к причине, которая действительно стояла"
        )
        h.vm.stop()
    }

    /// Цель, умершая под паузой сама, уходит из списка стоящих: отсчёт и кнопка
    /// «Показать терминал» у процесса, которого нет, — обещание, которое интерфейс
    /// не выполнит.
    func test_a_target_that_died_under_the_pause_leaves_the_standing_list() async {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: defaultProcesses
        )
        let settings = SettingsStore(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.vpnAppRule = vpnAppID
        settings.targets = [targetBundleID]

        let probe = DelayedGeoProbe()
        let vm = GuardVM(
            settings: settings,
            eventLog: EventLogStore(storage: InMemoryEventLog()),
            snapshotReader: StubSnapshotReader(snapshotValue: healthySnapshot()),
            geoProbe: probe,
            ipChecker: StubIPChecker(),
            locator: locator,
            resolver: StubResolver(mapping: [targetBundleID: targetPath, vpnAppID: vpnAppPath]),
            signaler: SpySignaler(),
            notifier: SpyNotifier(),
            events: ManualEventSource(),
            debounceInterval: 0
        )

        // Стоять цели начинают с плохого результата; следующие пробы теста висят
        // неотвеченными, поэтому «Пауза» за время проверки не снимается.
        vm.handle(.networkPath)
        await probe.waitUntilStarted()
        await probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await vm.awaitPendingProbe()
        XCTAssertEqual(vm.phase.title, "Выход не подтверждён")
        XCTAssertTrue(vm.pausedProcesses.contains { $0.pid == 500 }, "цель стоит и видна интерфейсу")

        // Цель ушла сама — под SIGSTOP это делает не она, а тот, кто её послал сигналом,
        // но для weto это просто исчезнувший pid.
        locator.processes = [.init(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ")]
        try? await Task.sleep(for: .seconds(Constants.watchdogIntervalSeconds + 0.15))

        XCTAssertTrue(vm.pausedProcesses.isEmpty, "стоять больше некому")
        XCTAssertEqual(vm.phase.title, "Выход не подтверждён", "смерть цели фазу не меняет")
        vm.stop()
    }
}

// MARK: - Туннель терминальной версии

extension GuardVMTests {

    /// Туннель несёт трафик: интерфейс поднят и вердиктный запрос уходит через него.
    private func tunnelSnapshot(up: [String] = ["en0", "wg0"]) -> NetworkSnapshot {
        NetworkSnapshot(outgoing: OutgoingRoute(interface: "wg0", address: "10.8.0.2"), upInterfaces: up)
    }

    private func makeTunnelHarness(snapshot: NetworkSnapshot) -> Harness {
        let h = makeHarness(snapshot: snapshot, geo: geoOutcome())
        h.settings.vpnTunnel = "wg0"
        return h
    }

    func test_a_tunnel_that_is_down_kills_targets_without_probing_network() async {
        let h = makeTunnelHarness(snapshot: tunnelSnapshot(up: ["en0"]))

        h.vm.handle(.networkPath)

        XCTAssertNil(h.settings.vpnAppRule, "туннель снял выбор приложения")
        XCTAssertEqual(h.vm.phase, .danger(.vpnTunnelDown("wg0")))
        // Выбор туннеля — правка настроек: охрана применила её сразу, ещё до события.
        XCTAssertEqual(h.signaler.killedBatches.last, [500, 501], "убиты только процессы цели")
        XCTAssertEqual(h.log.events.first?.reasonText, "VPN-туннель wg0 не поднят")
        XCTAssertNil(h.vm.currentCountryCode, "локальная улика про выход ничего не говорит")
        let probeCalls = await h.probe.calls()
        XCTAssertEqual(probeCalls, 0, "сетевая проба не должна была запускаться")
    }

    /// Туннель упал и поднялся снова на тот же адрес при действующем вердикте —
    /// улику снимает переоценка, без новой пробы: как с вернувшимся приложением.
    func test_a_tunnel_coming_back_is_reassessed_without_a_probe() async {
        let h = makeTunnelHarness(snapshot: tunnelSnapshot())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")
        let probesBefore = await h.probe.calls()

        h.network.snapshotValue = tunnelSnapshot(up: ["en0"])
        h.vm.handle(.tick)
        XCTAssertEqual(h.vm.phase, .danger(.vpnTunnelDown("wg0")))

        h.network.snapshotValue = tunnelSnapshot()
        h.vm.handle(.tick)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже", "туннель снова несёт трафик")
        let probesAfter = await h.probe.calls()
        XCTAssertEqual(probesAfter, probesBefore, "переоценка обходится без сети")
    }

    func test_traffic_going_around_the_tunnel_kills_targets() async {
        let h = makeTunnelHarness(snapshot: tunnelSnapshot())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "en0", address: "192.168.0.100"), upInterfaces: ["en0", "wg0"]
        )
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.trafficBypassesTunnel(tunnel: "wg0", via: "en0")))
        XCTAssertEqual(h.signaler.killedBatches.last, [500, 501])
        XCTAssertEqual(h.vm.currentVPNTunnelStatus(), .bypassed(via: "en0"))
    }

    // MARK: - Возврат цели в терминал

    /// Дерево панели tmux: сервер, шелл, цель. `foreground` — у кого сейчас терминал.
    private func tmuxPaneTree(foreground: Int32, stopped: Bool = false) -> [ProcessSnapshot] {
        [
            ProcessSnapshot(pid: 90, parentPID: 1, executablePath: "/opt/homebrew/bin/tmux"),
            ProcessSnapshot(pid: 100, parentPID: 90, executablePath: "/bin/zsh",
                            processGroup: 100, terminalForegroundGroup: foreground, terminalDevice: 7),
            ProcessSnapshot(pid: 200, parentPID: 100, executablePath: "/usr/bin/pico",
                            processGroup: 200, terminalForegroundGroup: foreground, terminalDevice: 7,
                            isStopped: stopped),
            ProcessSnapshot(pid: 700, executablePath: "\(vpnAppPath)/Contents/MacOS/Happ"),
        ]
    }

    private func makeReturnHarness(
        returner: FakeTerminalReturner,
        terminals: SpyTerminalLocator = SpyTerminalLocator(),
        modes: FakeTerminalModes = FakeTerminalModes()
    ) -> (DelayedHarness, MutableLocator) {
        let locator = MutableLocator(
            bundlePaths: [targetBundleID: targetPath, vpnAppID: vpnAppPath],
            processes: tmuxPaneTree(foreground: 200)
        )
        let h = makeDelayedHarness(snapshot: utun5Snapshot(), executables: ["nano"], locator: locator,
                                   terminalLocator: terminals, terminalModes: modes, terminalReturner: returner)
        return (h, locator)
    }

    /// Пауза, под которой шелл панели забрал терминал, и её снятие проверкой: цель идёт, но в фоне.
    private func liftPauseLeavingTargetInBackground(_ h: DelayedHarness, _ locator: MutableLocator) async {
        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 100, stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        locator.markAllRunning()
        h.vm.handle(.tick)
        await h.vm.awaitPendingTerminalReturns()
    }

    /// Живой случай: SIGCONT оставил `claude` в фоне, интерфейс нарисован, а клавиши идут
    /// шеллу. Охрана вводит `fg` сама и возвращает режим терминала.
    func test_a_target_left_in_the_background_returns_by_itself() async {
        let returner = FakeTerminalReturner()
        let modes = FakeTerminalModes()
        let (h, locator) = makeReturnHarness(returner: returner, modes: modes)
        returner.onReturn = { locator.processes = self.tmuxPaneTree(foreground: 200) }

        await liftPauseLeavingTargetInBackground(h, locator)

        XCTAssertEqual(returner.calls.map(\.target), [200], "одна попытка на снятие паузы")
        XCTAssertEqual(returner.calls.map(\.shell), [100])
        XCTAssertEqual(modes.restored, 1, "после fg терминал обязан быть снова в режиме цели")

        h.vm.handle(.tick)
        XCTAssertNil(h.vm.terminalReturns[200], "цель снова впереди: подписи и кнопки нет")
        XCTAssertEqual(returner.calls.count, 1)
        h.vm.stop()
    }

    /// Две цели одного конвейера: терминал один и `fg` один, второй ушёл бы в цель как ввод.
    func test_two_targets_on_one_terminal_get_one_fg() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)
        func tree(foreground: Int32, stopped: Bool = false) -> [ProcessSnapshot] {
            tmuxPaneTree(foreground: foreground, stopped: stopped) + [
                ProcessSnapshot(pid: 210, parentPID: 100, executablePath: "/usr/bin/pico",
                                processGroup: 200, terminalForegroundGroup: foreground, terminalDevice: 7,
                                isStopped: stopped),
            ]
        }
        locator.processes = tree(foreground: 200)
        returner.onReturn = { locator.processes = tree(foreground: 200) }

        await pauseWithABadResult(h, after: 0)
        locator.processes = tree(foreground: 100, stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        locator.markAllRunning()
        h.vm.handle(.tick)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 1, "\(returner.calls)")
        h.vm.stop()
    }

    /// То же на выходе: следующего такта нет, а обход один на всех.
    func test_quitting_types_one_fg_for_two_targets_on_one_terminal() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)
        func tree(foreground: Int32) -> [ProcessSnapshot] {
            tmuxPaneTree(foreground: foreground) + [
                ProcessSnapshot(pid: 210, parentPID: 100, executablePath: "/usr/bin/pico",
                                processGroup: 200, terminalForegroundGroup: foreground, terminalDevice: 7),
            ]
        }
        locator.processes = tree(foreground: 200)
        returner.onReturn = { locator.processes = tree(foreground: 200) }

        await pauseWithABadResult(h, after: 0)
        locator.processes = tree(foreground: 100)

        h.vm.stop()

        XCTAssertEqual(returner.calls.count, 1, "\(returner.calls)")
    }

    /// Попытка стояла в очереди, а началась новая пауза: `fg` под ней вернул бы цели терминал
    /// при неподтверждённом выходе.
    func test_a_queued_return_is_dropped_when_a_new_pause_begins() async {
        let returner = FakeTerminalReturner(result: .failure(.noWayToType))
        let (h, locator) = makeReturnHarness(returner: returner)
        await liftPauseLeavingTargetInBackground(h, locator)
        XCTAssertEqual(returner.calls.count, 1, "автоматическая попытка не удалась")

        // Нажатие ставит попытку в очередь, и смена выхода в том же проходе главного потока
        // ставит цели на паузу раньше, чем попытка начнётся.
        h.vm.returnToTerminal(pid: 200)
        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "10.9.9.9"), upInterfaces: ["utun9"]
        )
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.vm.phase.action, .pause)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 1, "\(returner.calls)")
        h.vm.stop()
    }

    /// Выход не висит на зависшем tmux: обещание вернуть цель не дороже закрытия приложения.
    func test_a_hung_tmux_does_not_hold_the_exit() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)
        returner.onReturn = { Thread.sleep(forTimeInterval: 20) }

        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 100)

        let started = Date()
        h.vm.stop()

        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// Закрытие могло сорваться, и приложение живёт дальше без тактов: кнопка, которую уже
    /// некому погасить, не должна остаться рабочей.
    func test_stopping_forgets_the_return_history() async {
        let returner = FakeTerminalReturner(result: .failure(.noWayToType))
        let (h, locator) = makeReturnHarness(returner: returner)

        await liftPauseLeavingTargetInBackground(h, locator)
        XCTAssertEqual(h.vm.terminalReturns[200], .offered)

        h.vm.stop()

        XCTAssertTrue(h.vm.terminalReturns.isEmpty)
    }

    /// На паузе цели возвращаться не должны, даже если терминал уже у шелла.
    func test_nothing_returns_while_the_pause_lasts() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)

        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 100, stopped: true)
        h.vm.handle(.tick)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 0)
        XCTAssertNil(h.vm.terminalReturns[200], "кнопки на паузе нет")
    }

    /// Автоматика не смогла — кнопка; кнопка не смогла — окно терминала и подсказка.
    func test_a_failed_return_offers_the_button_and_then_the_hint() async {
        let returner = FakeTerminalReturner(result: .failure(.noWayToType))
        let terminals = SpyTerminalLocator()
        let (h, locator) = makeReturnHarness(returner: returner, terminals: terminals)

        await liftPauseLeavingTargetInBackground(h, locator)
        XCTAssertEqual(h.vm.terminalReturns[200], .offered)
        XCTAssertEqual(returner.calls.count, 1)
        XCTAssertTrue(terminals.asked.isEmpty, "окно поднимает только нажатие")

        h.vm.returnToTerminal(pid: 200)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 2)
        XCTAssertEqual(h.vm.terminalReturns[200], .failed)
        XCTAssertEqual(terminals.asked, [200], "окно терминала открыто — подсказка говорит правду")

        h.vm.returnToTerminal(pid: 200)
        await h.vm.awaitPendingTerminalReturns()
        XCTAssertEqual(returner.calls.count, 2, "кнопка живёт до первого нажатия")
        h.vm.stop()
    }

    /// Пользователь запустил в шелле другую программу: `fg` достался бы ей.
    func test_nothing_is_typed_into_another_program() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)

        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 300, stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        locator.processes = tmuxPaneTree(foreground: 300)
        h.vm.handle(.tick)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 0)
        XCTAssertEqual(h.vm.terminalReturns[200], .offered)
        h.vm.stop()
    }

    /// Голый терминал: цель так и осталась впереди, вводить нечего, хватило SIGCONT.
    func test_a_target_that_kept_the_foreground_needs_no_return() async {
        let returner = FakeTerminalReturner()
        let (h, locator) = makeReturnHarness(returner: returner)

        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 200, stopped: true)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        locator.processes = tmuxPaneTree(foreground: 200)
        h.vm.handle(.tick)
        await h.vm.awaitPendingTerminalReturns()

        XCTAssertEqual(returner.calls.count, 0)
        XCTAssertNil(h.vm.terminalReturns[200])
        h.vm.stop()
    }

    /// Выход из Weto посреди паузы: следующего такта не будет, поэтому `fg` и режим
    /// терминала — здесь же и без ожидания окна разрешения Automation.
    func test_quitting_returns_the_target_before_leaving() async {
        let returner = FakeTerminalReturner()
        let modes = FakeTerminalModes()
        let (h, locator) = makeReturnHarness(returner: returner, modes: modes)
        returner.onReturn = { locator.processes = self.tmuxPaneTree(foreground: 200) }

        await pauseWithABadResult(h, after: 0)
        locator.processes = tmuxPaneTree(foreground: 100)

        h.vm.stop()

        XCTAssertEqual(returner.calls.map(\.target), [200])
        XCTAssertEqual(returner.calls.first?.usingAutomation, false)
        XCTAssertEqual(modes.restored, 1)
    }

    // MARK: - Сервисы адреса

    private func reading(ip: String, confirmed: String? = "KZ", primary: String = "KZ") -> GeoOutcome {
        .resolved(GeoReading(
            ip: ip, primaryCountry: primary, confirmedCountry: confirmed,
            confirmSource: confirmed == nil ? nil : .freeipapi
        ))
    }

    private func secondService() -> IPService {
        IPService.custom(name: "myip", url: "https://myip.example/ip", jsonField: nil, headers: [])
    }

    /// Плановая проверка спрашивает только сервисы адреса: страна у выхода, чей адрес не менялся,
    /// та же, и ipinfo с подтверждением на неё не тратятся.
    func test_the_schedule_with_an_unchanged_address_does_not_ask_ipinfo() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let probesAfterColdStart = await h.probe.calls()
        XCTAssertEqual(probesAfterColdStart, 1, "холодный старт — полная проба")

        for _ in 0..<3 {
            h.vm.handle(.geoSchedule)
            await h.vm.awaitPendingProbe()
        }

        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 1, "ipinfo не спрашивался ни разу")
        XCTAssertEqual(h.checker.calls, 4, "а сервисы адреса — на каждой проверке")
        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.vm.statusColor, .green)
        XCTAssertEqual(h.vm.lastAddressCheck?.agreement, .agreed("203.0.113.28"))
    }

    /// Кнопка «Проверить» — та же проверка адреса, что и плановая.
    func test_the_button_asks_only_the_address_services_while_the_address_is_unchanged() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.vm.recheckNow()
        await h.vm.awaitPendingProbe()

        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(h.checker.calls, 2)
    }

    /// Смена пути ставит цели на паузу, как и прежде; а вот адрес остался тем же —
    /// чтение переезжает на новый путь, и цели возвращаются без ipinfo: обычный safe,
    /// а не «Помехи».
    func test_the_same_address_on_a_new_path_resumes_the_targets_without_asking_ipinfo() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "198.18.0.1")
        )
        h.vm.handle(.networkPath)
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop, "цели встали на смене пути")
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.vm.statusColor, .green, "это не «Помехи»")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 1, "ipinfo не спрашивался")

        let batches = h.signaler.batches.count
        h.vm.handle(.tick)
        XCTAssertEqual(h.signaler.batches.count, batches, "вердикт переехал: второй паузы нет")
    }

    /// Новый адрес — страна неизвестна: цели встают сразу, а не после ответа ipinfo,
    /// затем идёт полная проба с поводом «адрес сменился».
    func test_a_new_address_pauses_at_once_and_then_asks_ipinfo() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "На страже")

        h.checker.mode = .address("198.51.100.7")
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)

        XCTAssertEqual(h.vm.phase.pausedReason, .addressChanged(observed: "198.51.100.7"))
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop, "пауза раньше ответа ipinfo")
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)

        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertEqual(
            checks.all.filter { $0.trigger == .addressChanged }.count, 1,
            "полная проба записана с поводом «адрес сменился»"
        )

        // Запомнен новый адрес: следующая проверка с ним ipinfo не спрашивает.
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()
        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 2)
    }

    /// Вернулись на прежний адрес — запоминается только последний, поэтому снова ipinfo.
    func test_returning_to_the_previous_address_asks_ipinfo_again() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address("198.51.100.7")
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address("203.0.113.28")
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 3)
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 3, "холодный старт, новый адрес, возврат на старый")
        XCTAssertEqual(h.vm.phase.title, "На страже")
    }

    /// Расхождение — «не доказано»: пауза со своей причиной, ipinfo не спрашивается,
    /// повтор на следующей проверке, а согласие возвращает цели.
    func test_disagreeing_address_services_pause_the_targets_without_asking_ipinfo() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.settings.addIPService(secondService())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.checker.mode = .byName(["geojs": "203.0.113.28", "myip": "198.51.100.7"])
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.vm.phase.pausedReason, .ipServicesDisagree([
            AddressGroup(address: "203.0.113.28", services: ["geojs"]),
            AddressGroup(address: "198.51.100.7", services: ["myip"]),
        ]))
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop)
        XCTAssertTrue(h.signaler.killedBatches.isEmpty, "расхождение — не доказательство")
        var probes = await h.probe.calls()
        XCTAssertEqual(probes, 1, "ipinfo при расхождении не спрашивается")

        h.checker.mode = .address("203.0.113.28")
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже", "согласие вернуло цели")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        probes = await h.probe.calls()
        XCTAssertEqual(probes, 1, "адрес тот же, что у запомненного чтения")
    }

    /// Молчание сервисов адреса — не расхождение. ipinfo назвал прежний адрес —
    /// тот же выход, цели работают, но зелёный тут врал бы.
    func test_silent_address_services_with_ipinfo_naming_the_same_address_show_interference() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let batches = h.signaler.batches.count

        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 2, "недостаточно ответов — ipinfo спрашивается как источник адреса")
        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.vm.statusColor, .yellow)
        XCTAssertEqual(h.vm.phase.action, .run, "цели работают")
        XCTAssertEqual(h.signaler.batches.count, batches, "ни паузы, ни завершения")
        XCTAssertEqual(h.vm.phase.reading?.ip, "203.0.113.28")
    }

    /// Недостаточно ответов, а ipinfo назвал другой адрес — решает его ответ, как обычно.
    func test_silent_address_services_with_ipinfo_naming_another_address_follow_ipinfo() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .protected(GeoReading(
            ip: "198.51.100.7", primaryCountry: "KZ", confirmedCountry: "KZ", confirmSource: .freeipapi
        )))
    }

    /// Недостаточно ответов, и ipinfo тоже молчит — адреса никто не назвал: пауза.
    func test_silent_address_services_and_silent_ipinfo_pause_the_targets() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        XCTAssertEqual(h.vm.phase.pausedReason, .geoUnavailable("таймаут запроса"))
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
    }

    /// Неполное чтение (страна без подтверждения) решением было «не доказано»:
    /// пока цели стоят, полная проба повторяется на каждой проверке.
    func test_an_incomplete_reading_repeats_the_full_probe_on_every_check() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(confirmed: nil))
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")

        for _ in 0..<2 {
            h.vm.handle(.geoSchedule)
            await h.vm.awaitPendingProbe()
        }

        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 3, "адрес тот же, но чтение неполное — ipinfo на каждой проверке")
        XCTAssertEqual(h.vm.phase.action, .pause)
    }

    /// Неудачная проверка адреса из расписания остаётся в журнале проверок — как и раньше
    /// неудачная проба: удача расписания — рутина, а молчание сервисов — нет.
    func test_a_failed_address_check_is_recorded_while_a_routine_one_is_not() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        let recordedAfterColdStart = checks.all.count

        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(checks.all.count, recordedAfterColdStart, "согласие по расписанию — рутина")

        h.checker.mode = .silent
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)

        // Молчание сервисов ведёт к полной пробе: запись одна, у пробы, а трассы сервисов адреса
        // идут в ней первыми. Пока проба в полёте, записи нет вовсе.
        XCTAssertEqual(checks.all.count, recordedAfterColdStart)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()

        let failed = checks.all.filter { $0.trigger == .schedule && $0.outcome == .failed }
        XCTAssertEqual(failed.count, 1, "одна запись на попытку")
        // У заглушки отказавшей пробы трасс нет, поэтому видны только трассы сервисов адреса:
        // они остаются в записи пробы, а не теряются вместе с отдельной записью проверки адреса.
        XCTAssertEqual(failed.first?.services.map(\.service), ["geojs"])
        XCTAssertEqual(checks.all.count, recordedAfterColdStart + 1)
        h.vm.stop()
    }

    /// Проверка адреса без последующей пробы записывается сама — по прежним правилам.
    /// Расхождение — неудача, и плановая проверка оставляет его в журнале с текстом расхождения.
    func test_a_disagreement_is_recorded_as_a_failed_address_check_with_the_reason_text() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)
        h.settings.addIPService(secondService())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        let before = checks.all.count

        h.checker.mode = .byName(["geojs": "203.0.113.28", "myip": "198.51.100.7"])
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(checks.all.count, before + 1)
        let record = checks.all.first
        XCTAssertEqual(record?.trigger, .schedule)
        XCTAssertEqual(record?.outcome, .failed)
        XCTAssertEqual(
            record?.detail, "Сервисы адреса разошлись: geojs — 203.0.113.28; myip — 198.51.100.7"
        )
        XCTAssertEqual(record?.services.map(\.service), ["geojs", "myip"])
    }

    /// Полная проба из-за нового адреса — одна запись с поводом «адрес сменился»:
    /// сначала трассы сервисов адреса, затем трассы пробы.
    func test_a_full_probe_after_an_address_check_is_one_record_with_both_sets_of_traces() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(checks.all.count, 1, "холодный старт — одна запись, а не две")
        XCTAssertEqual(checks.all.first?.trigger, .networkChange)
        XCTAssertEqual(checks.all.first?.services.map(\.service), ["geojs", "ipinfo"])

        h.checker.mode = .address("198.51.100.7")
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(checks.all.count, 2, "одна запись на попытку")
        let record = checks.all.first
        XCTAssertEqual(record?.trigger, .addressChanged)
        XCTAssertEqual(record?.outcome, .answered)
        XCTAssertEqual(record?.services.map(\.service), ["geojs", "ipinfo"])
        XCTAssertEqual(record?.ip, "198.51.100.7")
    }

    // MARK: - Отметка о конце проверки и расхождение после смены пути

    /// `weto check` ждёт отметку конца всей проверки: пока полная проба в полёте,
    /// отметка прежняя, а не время промежуточной проверки адреса.
    func test_the_last_check_time_moves_only_when_the_whole_check_is_over() async {
        let clock = TestClock()
        let h = makeDelayedHarness(snapshot: healthySnapshot(), now: { clock.now })
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()
        let coldStart = clock.now
        XCTAssertEqual(h.vm.lastCheckedAt, coldStart)

        clock.advance(by: 5)
        h.checker.mode = .address("198.51.100.7")
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)

        XCTAssertEqual(h.vm.lastAddressCheck?.checkedAt, clock.now, "проверка адреса уже состоялась")
        XCTAssertEqual(h.vm.lastCheckedAt, coldStart, "а вся проверка — ещё нет")

        clock.advance(by: 1)
        await h.probe.resumeFirst(with: reading(ip: "198.51.100.7"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.lastCheckedAt, clock.now)
    }

    /// Проверка, которой хватило адресов, кончается сразу — отметка тоже.
    func test_the_last_check_time_moves_after_an_address_check_that_needs_no_probe() async {
        let clock = TestClock()
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(), now: { clock.now })
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        clock.advance(by: 5)
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.lastCheckedAt, clock.now)
    }

    /// Новый адрес на новом пути, ipinfo молчит: ответ про путь есть, и такты его не повторяют.
    func test_a_new_address_waiting_for_ipinfo_is_not_asked_again_by_every_tick() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "198.18.0.1")
        )
        h.checker.mode = .address("198.51.100.7")
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .unavailable("таймаут запроса"))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.pausedReason, .addressChanged(observed: "198.51.100.7"))
        let calls = h.checker.calls

        for _ in 0..<5 {
            h.vm.handle(.tick)
            await h.vm.awaitPendingProbe()
        }

        XCTAssertEqual(h.checker.calls, calls)
    }

    /// Расхождение после смены отпечатка — это ответ про новый путь. Без отметки каждый такт
    /// заново объявлял потерю и просил проверку через 0,3 с: сервисы опрашивались раз в секунду
    /// с небольшим, и ключ с дневным лимитом выгорал. Повтор идёт по расписанию, цели стоят,
    /// а потолок паузы считается дальше.
    func test_a_disagreement_on_a_new_path_is_repeated_by_the_schedule_not_by_every_tick() async {
        let clock = TestClock()
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome(), now: { clock.now })
        h.settings.addIPService(secondService())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()

        h.network.snapshotValue = NetworkSnapshot(
            outgoing: OutgoingRoute(interface: "utun9", address: "198.18.0.1")
        )
        h.checker.mode = .byName(["geojs": "203.0.113.28", "myip": "198.51.100.7"])
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")
        let callsAfterTheAnswer = h.checker.calls
        let batches = h.signaler.batches.count
        let pausedSince = h.vm.phase.pausedSince

        for _ in 0..<5 {
            clock.advance(by: 1)
            h.vm.handle(.tick)
            await h.vm.awaitPendingProbe()
        }

        XCTAssertEqual(h.checker.calls, callsAfterTheAnswer, "такты сервисов адреса не спрашивают")
        XCTAssertEqual(h.signaler.batches.count, batches, "цели стоят, ничего нового им не послано")
        XCTAssertEqual(h.vm.phase.pausedSince, pausedSince, "отсчёт паузы не перезапускался")

        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.checker.calls, callsAfterTheAnswer + 1, "по расписанию — спрашивают")
        XCTAssertEqual(h.vm.phase.title, "Выход не подтверждён")

        // Отсчёт паузы не перезапускался: потолок по-прежнему от её начала.
        clock.advance(by: 120)
        h.vm.handle(.tick)
        XCTAssertFalse(h.signaler.killedBatches.isEmpty, "потолок паузы дошёл до завершения")
    }

    // MARK: - Сервисы согласились, а ipinfo назвал другой адрес

    private static let servicesSay = "198.51.100.231"
    private static let ipinfoSays = "198.51.100.99"
    private static let disagreementText =
        "Сервисы адреса разошлись: geojs — 198.51.100.231; ipinfo — 198.51.100.99"

    /// Холодный старт и затем смена адреса, на которой полная проба называет не тот адрес.
    private func pausedOnADiagreeingIPInfo(
        checks: CheckLogStore = CheckLogStore(storage: InMemoryCheckLog()), now: @escaping () -> Date = Date.init
    ) async -> DelayedHarness {
        let h = makeDelayedHarness(snapshot: healthySnapshot(), checkLog: checks, now: now)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        XCTAssertEqual(h.vm.phase.pausedReason, .addressChanged(observed: Self.servicesSay), "пауза раньше ответа ipinfo")
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays))
        await h.vm.awaitPendingProbe()
        return h
    }

    /// Сервисы согласились на A, а ipinfo назвал B ≠ A: какой адрес наш, неизвестно. Цели стоят,
    /// страна ipinfo про не тот адрес их не возвращает; пауза, начатая сменой адреса, получает
    /// настоящую причину — расхождение с ipinfo отдельной группой, и журнал называет её же.
    func test_an_ipinfo_address_that_differs_from_the_services_pauses_with_the_disagreement() async {
        let h = await pausedOnADiagreeingIPInfo()

        XCTAssertEqual(h.vm.phase.pausedReason, .ipServicesDisagree([
            AddressGroup(address: Self.servicesSay, services: ["geojs"]),
            AddressGroup(address: Self.ipinfoSays, services: ["ipinfo"]),
        ]))
        XCTAssertEqual(h.vm.phase.pausedReason?.displayText, Self.disagreementText)
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume, .stop],
                       "холодный старт встал и вернулся; смена адреса встала, страна ipinfo целей не возвращает")
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
        let newest = h.log.events.filter { $0.episodeID == h.log.events.first?.episodeID }
        XCTAssertEqual(Set(newest.map(\.reasonText)), [Self.disagreementText], "эпизод назвал настоящую причину")
    }

    /// Расхождение не перезапускает отсчёт: потолок — от начала паузы, начатой сменой адреса.
    func test_the_disagreement_does_not_restart_the_pause_countdown() async {
        let clock = TestClock()
        let h = makeDelayedHarness(snapshot: healthySnapshot(), now: { clock.now })
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        let started = h.vm.phase.pausedSince
        XCTAssertNotNil(started)

        clock.advance(by: 30)
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.pausedSince, started)
        XCTAssertEqual(h.vm.phase.pausedReason?.displayText, Self.disagreementText)

        clock.advance(by: 31)
        h.vm.handle(.tick)
        XCTAssertFalse(h.signaler.killedBatches.isEmpty, "потолок считается от начала паузы")
    }

    /// Чтение B не запоминается: вернулись к прежнему адресу — цели продолжают по запомненному
    /// чтению, а ipinfo не спрашивается.
    func test_the_ipinfo_address_is_not_remembered_as_the_established_reading() async {
        let h = await pausedOnADiagreeingIPInfo()
        let starts = await h.probe.starts()
        XCTAssertEqual(starts, 2)

        h.checker.mode = .address("203.0.113.28")
        h.vm.handle(.geoSchedule)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        let after = await h.probe.starts()
        XCTAssertEqual(after, 2, "запомненное чтение осталось прежним")
    }

    /// Чтение B не запоминается и в показаниях: ни попап, ни запись эпизода не называют ни адрес B,
    /// ни страну B — они описывают прежнее чтение. Адрес B виден только отдельной группой
    /// расхождения, трассы ipinfo остаются в отчёте.
    func test_the_ipinfo_reading_of_a_disagreement_reaches_neither_the_popup_nor_the_episode() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays, confirmed: "DE", primary: "DE"))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.pausedReason?.displayText, Self.disagreementText)
        XCTAssertEqual(h.vm.lastReading?.ip, "203.0.113.28", "в показаниях прежнее чтение")
        XCTAssertEqual(h.vm.lastReading?.primaryCountry, "KZ")
        XCTAssertEqual(
            h.vm.lastReport?.traces.map(\.service).contains("ipinfo"), true, "трассы ipinfo остались в отчёте"
        )

        let popup = StatusPresentation.lines(
            for: h.vm.phase, report: h.vm.lastReport, addressCheck: h.vm.lastAddressCheck,
            reading: h.vm.lastReading
        )
        XCTAssertFalse(popup.contains { $0.value.contains("DE") }, "страна B в попапе: \(popup)")

        let events = h.log.events
        XCTAssertFalse(events.isEmpty)
        XCTAssertEqual(Set(events.compactMap(\.ip)), ["203.0.113.28"], "адрес B в записях эпизода")
        XCTAssertEqual(Set(events.compactMap(\.country)), ["KZ"], "страна B в записях эпизода")
        XCTAssertFalse(events.contains { $0.confirmedCountry == "DE" })
    }

    /// Холодный старт: прежнего чтения нет, и чтение B его не заменяет — показаний нет вовсе.
    func test_a_cold_start_disagreement_leaves_no_reading_to_show() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays, confirmed: "DE", primary: "DE"))
        await h.vm.awaitPendingProbe()

        XCTAssertNil(h.vm.lastReading)
        XCTAssertNil(h.log.events.compactMap(\.ip).first)
        XCTAssertNil(h.log.events.compactMap(\.country).first)
    }

    /// Дальше обычный цикл: проверка адреса и полная проба повторяются, пока ipinfo расходится;
    /// когда сошлись — решение обычное, и цели продолжают.
    func test_the_check_repeats_until_ipinfo_and_the_services_agree() async {
        let h = await pausedOnADiagreeingIPInfo()

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 3)
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays))
        await h.vm.awaitPendingProbe()
        XCTAssertEqual(h.vm.phase.pausedReason?.displayText, Self.disagreementText, "расходятся — стоят дальше")
        XCTAssertEqual(h.signaler.batches.map(\.signal), [.stop, .resume, .stop], "второго стопа нет")

        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 4)
        await h.probe.resumeFirst(with: reading(ip: Self.servicesSay))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.signaler.batches.last?.signal, .resume)
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
    }

    /// Холодный старт: запомненного чтения нет, пауза ждала ответа — расхождение становится её причиной.
    func test_a_cold_start_with_a_diverging_ipinfo_pauses_with_the_disagreement_as_the_reason() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: reading(ip: Self.ipinfoSays))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.pausedReason?.displayText, Self.disagreementText)
        XCTAssertEqual(h.signaler.batches.last?.signal, .stop)
        XCTAssertTrue(h.signaler.killedBatches.isEmpty)
    }

    /// Ответ получен — любой, включая расхождение: повтор идёт по расписанию, а не на каждом такте.
    func test_a_diverging_ipinfo_is_repeated_by_the_schedule_not_by_every_tick() async {
        let h = await pausedOnADiagreeingIPInfo()
        let calls = h.checker.calls
        let starts = await h.probe.starts()

        for _ in 0..<5 {
            h.vm.handle(.tick)
            await h.vm.awaitPendingProbe()
        }

        XCTAssertEqual(h.checker.calls, calls, "такт сервисов адреса не просит")
        let after = await h.probe.starts()
        XCTAssertEqual(after, starts, "и полной пробы тоже")
    }

    /// Расхождение — неудача проверки с подробностью, а трассы ipinfo лежат рядом с трассами сервисов.
    func test_an_ipinfo_divergence_is_recorded_as_a_failed_check_with_both_traces() async {
        let checks = CheckLogStore(storage: InMemoryCheckLog())
        _ = await pausedOnADiagreeingIPInfo(checks: checks)

        let record = checks.all.first
        XCTAssertEqual(record?.outcome, .failed)
        XCTAssertEqual(record?.detail, Self.disagreementText)
        XCTAssertEqual(record?.services.map(\.service), ["geojs", "ipinfo"])
        XCTAssertNil(record?.country, "страна про не тот адрес в запись не идёт")
    }

    /// Сервисы и ipinfo сошлись на новом адресе — ничего необычного: решает страна.
    func test_an_ipinfo_address_equal_to_the_services_is_decided_as_before() async {
        let h = makeDelayedHarness(snapshot: healthySnapshot())
        h.vm.handle(.networkPath)
        await h.probe.waitUntilStarted()
        await h.probe.resumeFirst(with: geoOutcome())
        await h.vm.awaitPendingProbe()

        h.checker.mode = .address(Self.servicesSay)
        h.vm.handle(.geoSchedule)
        await h.probe.waitUntilStarted(atLeast: 2)
        await h.probe.resumeFirst(with: .resolved(GeoReading(
            ip: Self.servicesSay, primaryCountry: "RU", confirmedCountry: "RU", confirmSource: .freeipapi
        )))
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase, .danger(.blockedCountry(code: "RU", source: "ipinfo")))
    }

    /// Правка списка сервисов цели не трогает и вердикт не обесценивает.
    func test_editing_the_address_services_does_not_touch_the_targets_or_the_verdict() async {
        let h = makeHarness(snapshot: healthySnapshot(), geo: geoOutcome())
        h.vm.handle(.networkPath)
        await h.vm.awaitPendingProbe()
        let batches = h.signaler.batches.count

        h.settings.addIPService(secondService())
        h.vm.handle(.tick)
        await h.vm.awaitPendingProbe()

        XCTAssertEqual(h.vm.phase.title, "На страже")
        XCTAssertEqual(h.signaler.batches.count, batches)
        let probes = await h.probe.calls()
        XCTAssertEqual(probes, 1)
    }
}

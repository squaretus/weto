import Foundation
import WetoCore
import WetoSystem

/// Машина состояний охраны: владеет редьюсером `GuardMachine`, сетевой пробой и свежестью
/// вердикта. Сам он не решает ничего — только готовит входы и отдаёт наружу то, что решил
/// редьюсер.
///
/// Три инварианта:
///
/// 1. **Пауза начинается с результата, а не с его ожидания.** Нет вердикта про текущий путь —
///    объявляем потерю и просим пробу, а цели работают: решает ответ. Первый же ответ
///    «не доказано» ставит на паузу — счёта неудачных проб нет; потолок паузы — завершение.
///    Переходы считает `GuardMachine`, здесь только входы.
/// 2. **Устаревший результат не возвращает safe.** У каждой пробы своя ревизия и отпечаток на старте;
///    результат применяется, только если оба ещё актуальны.
/// 3. **Свежесть вердикта — только отпечаток выхода.** Правка настроек вердикт не обесценивает:
///    решение пересчитывается по установленному чтению синхронно, без пробы и без паузы.
@MainActor
final class GuardController {

    private let settings: SettingsStore
    private let snapshotReader: NetworkSnapshotReading
    private let geoProbe: GeoProbing
    private let ipChecker: IPChecking
    private let debounceInterval: TimeInterval
    private let now: () -> Date

    /// Статус выбранного VPN-приложения. Приходит снаружи: процессы обходит `GuardVM`.
    /// Статус туннеля приходить снаружи не должен: он считается из снимка сети,
    /// а снимок прохода снимает сам контроллер (`VPNTunnelStatus(chosen:snapshot:)`).
    private let vpnAppStatus: () -> VPNAppStatus

    /// Фаза, эффект над целями и происхождение показаний (для журнала).
    private let onPhase: (GuardPhase, GuardEffect, VerdictOrigin?) -> Void
    private let onCheck: (CheckEvent) -> Void
    /// `nil` гасит показания: устаревшие адрес и страна на экране читаются как «я всё ещё под VPN».
    private let onReport: (GeoProbeReport?) -> Void
    /// Отчёт пробы, чьё чтение запоминать нельзя (ipinfo назвал не тот адрес, что сервисы):
    /// он нужен только ради трасс — адрес и страна из него ни на экран, ни в журнал не идут.
    private let onTraceOnlyReport: (GeoProbeReport) -> Void
    /// Итог последней проверки адреса; `nil` гасит его вместе с показаниями.
    private let onAddressCheck: (AddressCheckReport?) -> Void
    /// Конец проверки целиком — после применения ответа. Кто ждёт её (`weto check`),
    /// прочтёт рядом с отметкой уже фазу, которую этот ответ принёс.
    private let onCheckFinished: (Date) -> Void

    private(set) var machine: GuardMachine
    private var lastEmittedPhase: GuardPhase?

    /// Ревизия настроек — защита от результата пробы, начатой при старых настройках. Свежесть
    /// вердикта от неё больше не зависит.
    private(set) var revision = 0

    /// Разбор свежести — только для той единственной записи журнала, которую этот результат
    /// и завёл: эпизод начинается плохим результатом пробы, и разбор описывает состояние
    /// выхода ровно на тот момент. Взводится перед применением вердикта и гасится сразу
    /// после: не погашенный, он приклеивался бы и к эпизоду таймаута через минуты после
    /// того, как вердикт устоялся.
    private(set) var lastStaleness: VerdictStaleness?
    private(set) var lastSnapshot: NetworkSnapshot?

    private var probeTask: Task<Void, Never>?
    private var isProbeInFlight = false
    private var pendingTrigger: CheckEvent.Trigger?

    /// Чтение, на котором стоит последний состоявшийся вердикт, и отпечаток, при котором он получен.
    /// Единственный носитель свежести: совпал отпечаток — вердикт про этот путь есть.
    private var established: EstablishedReading?

    /// Потеря вердикта, про которую показания на экране уже погашены.
    ///
    /// Редьюсеру повтор объявления не мешает — он идемпотентен: одинаковая причина
    /// не меняет «Проверку», под паузой «вердикта нет» не перезапускает отсчёт,
    /// а «Опасно» не смягчает. Но гасить показания второй раз нельзя: такт идёт раз
    /// в секунду и затирал бы свежий отчёт пробы, которая ответила уже про этот путь, —
    /// а попап обязан показать, кто именно молчал.
    private var announcedLoss: AnnouncedLoss?

    private struct EstablishedReading {
        let reading: GeoReading
        let fingerprint: String
        /// Ревизия настроек в момент, когда вердикт установился — единственный способ
        /// сказать позже, изменились ли настройки со времени этого вердикта. Без неё
        /// `previousRevision` в объявлении потери пришлось бы подделывать текущей
        /// ревизией, и причина `configurationAndNetworkChanged` не приходила бы никогда.
        let revision: Int

        /// Чтение полное: страна названа и подтверждена. Только на полное чтение можно
        /// опереться, не спрашивая ipinfo, — неполное решение было «не доказано»,
        /// и ipinfo спрашивается на каждой проверке, пока оно не станет полным.
        var isComplete: Bool { reading.confirmedCountry != nil }
    }

    private struct AnnouncedLoss: Equatable {
        let cause: VerdictStaleness.Cause
        let fingerprint: String
    }

    /// Путь и настройки, про которые проверка уже ответила, хотя чтения для них нет:
    /// расхождение сервисов адреса и новый адрес ждут ответа ipinfo. Для вердикта это
    /// не знание о выходе (`established` остаётся прежним), но и не потеря: без отметки
    /// каждый такт заново объявлял бы потерю и просил проверку через `debounceInterval` —
    /// сервисы адреса спрашивались бы раз в секунду с небольшим вместо расписания в 5 с.
    /// Правка настроек поднимает ревизию и отметку снимает: список сервисов мог измениться.
    private var answeredPath: AnsweredPath?

    private struct AnsweredPath: Equatable {
        let revision: Int
        let fingerprint: String
    }

    init(
        settings: SettingsStore,
        snapshotReader: NetworkSnapshotReading,
        geoProbe: GeoProbing,
        ipChecker: IPChecking,
        debounceInterval: TimeInterval,
        now: @escaping () -> Date = Date.init,
        machine: GuardMachine = GuardMachine(),
        vpnAppStatus: @escaping () -> VPNAppStatus,
        onPhase: @escaping (GuardPhase, GuardEffect, VerdictOrigin?) -> Void,
        onReport: @escaping (GeoProbeReport?) -> Void,
        onTraceOnlyReport: @escaping (GeoProbeReport) -> Void = { _ in },
        onAddressCheck: @escaping (AddressCheckReport?) -> Void = { _ in },
        onCheckFinished: @escaping (Date) -> Void = { _ in },
        onCheck: @escaping (CheckEvent) -> Void = { _ in }
    ) {
        self.onCheckFinished = onCheckFinished
        self.settings = settings
        self.snapshotReader = snapshotReader
        self.geoProbe = geoProbe
        self.ipChecker = ipChecker
        self.onAddressCheck = onAddressCheck
        self.debounceInterval = debounceInterval
        self.now = now
        self.machine = machine
        self.vpnAppStatus = vpnAppStatus
        self.onPhase = onPhase
        self.onReport = onReport
        self.onTraceOnlyReport = onTraceOnlyReport
        self.onCheck = onCheck

        // Источник потолка один — настройки, в том числе для машины, переданной
        // тестом: иначе дедлайн на экране и порог такта могли бы разойтись.
        self.machine.setPauseCeiling(settings.pauseCeiling.seconds)
        settings.onPauseCeilingChange { [weak self] ceiling in
            self?.machine.setPauseCeiling(ceiling.seconds)
        }

        // Подписка живёт с момента создания, а не со `start()`: настройка, изменённая
        // до старта охраны, обязана быть учтена в первом же решении.
        settings.onGuardConfigurationChange { [weak self] _ in
            self?.configurationChanged()
        }
    }

    var phase: GuardPhase { machine.phase }

    var pauseCeiling: TimeInterval { machine.pauseCeiling }

    func remainingPause() -> TimeInterval? { machine.remainingPause(at: now()) }

    func stop() {
        probeTask?.cancel()
        probeTask = nil
        // Иначе повод снятой пробы остался бы «кнопкой» навсегда и блокировал
        // автоматические пробы после следующего старта.
        pendingTrigger = nil
        // Иначе первый emit следующей жизни мог бы быть погашен сравнением
        // с фазой и объявлением потери из прошлой жизни, а не из этой.
        lastEmittedPhase = nil
        announcedLoss = nil
        answeredPath = nil
    }

    func awaitPendingProbe() async {
        await probeTask?.value
    }

    /// Такт охраны: локальные основания, свежесть вердикта, потолок паузы.
    func evaluate() {
        evaluate(probeTrigger: .networkChange)
    }

    private func evaluate(probeTrigger: CheckEvent.Trigger) {
        let config = settings.guardConfig
        let snapshot = snapshotReader.snapshot()
        lastSnapshot = snapshot
        let moment = now()

        guard settings.isEnabled, config.hasTargets else {
            announcedLoss = nil
            answeredPath = nil
            emit(machine.apply(.disarmed, at: moment), origin: nil)
            probeTask?.cancel()
            probeTask = nil
            return
        }

        let fingerprint = snapshot.verdictFingerprint
        let vpn = vpnAppStatus()
        let tunnel = VPNTunnelStatus(chosen: config.vpnTunnel, snapshot: snapshot)
        let hasVerdictForPath = established?.fingerprint == fingerprint
        let hasAnswerForPath = hasVerdictForPath || answeredPath == AnsweredPath(revision: revision, fingerprint: fingerprint)

        // Локальное доказательство применяется сразу, до сети: закрытый клиент
        // или упавший туннель — завершение.
        if case .kill(let evidence)? = GuardPolicy.decideLocal(
            isEnabled: settings.isEnabled, vpn: vpn, tunnel: tunnel, config: config
        ) {
            emit(machine.apply(.evidence(evidence), at: moment), origin: hasVerdictForPath ? .established : nil)
            if !hasAnswerForPath {
                // Экран не должен показывать защиту, которой нет; проба нужна ради показаний.
                onReport(nil)
                onAddressCheck(nil)
                startProbe(after: debounceInterval, trigger: probeTrigger)
            }
            return
        }

        guard hasVerdictForPath, let established else {
            // Ответ про этот путь уже получен, но чтения за ним нет (сервисы адреса разошлись,
            // адрес новый и ждёт ipinfo): потери нет, повтор — по расписанию. Цели стоят,
            // а потолок паузы считает такт: отсчёт не перезапускается.
            if hasAnswerForPath {
                emit(machine.apply(.tick, at: moment), origin: self.established == nil ? nil : .established)
                return
            }
            // Вердикта про этот путь нет: объявляем потерю и просим пробу — цели стоят
            // до ответа. Потолок считает лишь `.tick`, поэтому он идёт тем же тактом: пауза,
            // начатая до смены пути, иначе не доехала бы до завершения — «вердикта нет»
            // её не снимает и не продлевает.
            announceLoss(fingerprint: fingerprint, at: moment)
            startProbe(after: debounceInterval, trigger: probeTrigger)
            return
        }

        // Вердикт про этот путь есть — прошлая потеря закрыта. Забыть её обязательно:
        // иначе возврат на тот же чужой путь уже не объявлялся бы вовсе.
        let returnedFromAnnouncedLoss = announcedLoss != nil
        announcedLoss = nil

        // Локальная улика больше не подтверждается (приложение вернулось, туннель снова
        // несёт трафик) при действующем вердикте — переоценка без пробы.
        if case .danger(let evidence) = machine.phase, evidence.isLocal {
            let decision = GuardPolicy.decide(GuardSignals(
                isEnabled: settings.isEnabled, vpn: vpn, tunnel: tunnel,
                geo: .resolved(established.reading), config: config
            ))
            emit(machine.apply(.reassessment(decision, reading: established.reading), at: moment), origin: .established)
        }

        emit(machine.apply(.tick, at: moment), origin: .established)

        // Мигающая сеть вернулась на путь, про который вердикт есть: `.tick` выше
        // пробы не просит, и без явного запроса здесь охрана дождалась бы только
        // расписания (5 с) — на каждый флап заново. Ускорение имеет смысл, только
        // пока цели стоят или уже завершены — `probeIfStanding` ничего не делает,
        // если такт оставил фазу «Проверка» (цели работают, проба уже запрошена
        // при объявлении потери).
        // Только на самом возврате, не на каждом такте: частота пробы иначе слилась бы
        // с частотой опроса системы (раз в секунду).
        if returnedFromAnnouncedLoss {
            probeIfStanding(trigger: probeTrigger)
        }
    }

    /// Просит внеплановую пробу только пока цели стоят или уже завершены
    /// (`phase.action != .run`) — без неё расписание (5 с) добралось бы само.
    /// Для «Проверка» (цели работают) не срабатывает: эта фаза не стоящая,
    /// и проба для неё уже запрошена там, где потеря вердикта объявлялась.
    private func probeIfStanding(trigger: CheckEvent.Trigger) {
        guard machine.phase.action != .run else { return }
        startProbe(after: 0, trigger: trigger)
    }

    /// Объявление потери вердикта: цели встают до ответа пробы, потолок паузы
    /// считается тем же тактом, наружу уходит один эффект.
    ///
    /// Эпизод паузы заводит сама потеря, поэтому разбор свежести взводится здесь —
    /// на время применения, как и у плохого результата пробы.
    private func announceLoss(fingerprint: String, at moment: Date) {
        let staleness = stalenessNow(fingerprint: fingerprint)
        let loss = AnnouncedLoss(cause: staleness.cause, fingerprint: fingerprint)

        // Показания гасим один раз на потерю: они про путь, которого уже нет.
        if announcedLoss != loss, established != nil {
            onReport(nil)
            onAddressCheck(nil)
        }
        announcedLoss = loss
        // Про этот путь ответа нет: отметка про другой путь вернувшемуся сюда не принадлежит.
        answeredPath = nil

        // Эффекта на проход один: потеря ставит на паузу, а такт сразу за ней
        // ничего к этому не добавит — потолок от только что начатой паузы не истёк.
        let lost = machine.apply(.verdictLost(staleness.cause), at: moment)
        let tick = machine.apply(.tick, at: moment)
        if lost == .pause { lastStaleness = staleness }
        emit(lost == .none ? tick : lost, origin: nil)
        lastStaleness = nil
    }

    /// Чем прежний вердикт перестал описывать наш выход — на этот самый момент.
    /// Считается из установленного вердикта и текущего отпечатка, а не запоминается:
    /// разбор обязан описывать момент своего применения, а не прошлое объявление.
    private func stalenessNow(fingerprint: String) -> VerdictStaleness {
        VerdictStaleness(
            previousRevision: established?.revision,
            revision: revision,
            previousFingerprint: established?.fingerprint,
            fingerprint: fingerprint
        )
    }

    /// Проверка по кнопке: локальное доказательство применяется сразу, запрос уходит всегда.
    func probeNow() {
        let config = settings.guardConfig
        let snapshot = snapshotReader.snapshot()
        if settings.isEnabled, config.hasTargets,
           case .kill(let evidence)? = GuardPolicy.decideLocal(
               isEnabled: settings.isEnabled, vpn: vpnAppStatus(),
               tunnel: VPNTunnelStatus(chosen: config.vpnTunnel, snapshot: snapshot), config: config
           ) {
            lastSnapshot = snapshot
            emit(machine.apply(.evidence(evidence), at: now()), origin: nil)
        }
        startProbe(after: 0, trigger: .manual)
    }

    /// Расписание гео. Пол между пробами обязателен: таймаут ipinfo равен периоду расписания.
    /// Пока цели стоят, ритм тот же: проба и есть путь из паузы.
    func probeOnSchedule() {
        let config = settings.guardConfig
        guard settings.isEnabled, config.hasTargets, !isProbeInFlight else { return }
        startProbe(after: 0, trigger: .schedule)
    }

    /// Правка настроек: вердикт — знание о сети, от состава целей и списков он не зависит.
    /// Решение пересчитывается по установленному чтению синхронно; пробу требует только смена пути.
    private func configurationChanged() {
        revision += 1
        let config = settings.guardConfig
        guard settings.isEnabled, config.hasTargets else {
            evaluate(probeTrigger: .settingsChange)
            return
        }
        let snapshot = snapshotReader.snapshot()
        guard let established, established.fingerprint == snapshot.verdictFingerprint else {
            evaluate(probeTrigger: .settingsChange)
            return
        }
        lastSnapshot = snapshot
        let decision = GuardPolicy.decide(GuardSignals(
            isEnabled: settings.isEnabled, vpn: vpnAppStatus(),
            tunnel: VPNTunnelStatus(chosen: config.vpnTunnel, snapshot: snapshot),
            geo: .resolved(established.reading), config: config
        ))
        emit(machine.apply(.reassessment(decision, reading: established.reading), at: now()), origin: .established)
        probeIfStanding(trigger: .settingsChange)
    }

    /// Запрос уходит один и доводится до конца.
    ///
    /// Отменять можно только ожидание в окне коалесценции — ради него `cancel`
    /// здесь и стоит. Отменять сам запрос нельзя: пока вердикт несвеж, каждый такт
    /// заново просит пробу, а такт идёт раз в секунду против пятисекундного таймаута
    /// ipinfo. На медленном канале проба не успевала ответить никогда, вердикт
    /// не приходил вовсе, и кнопка «проверить» не давала ничего.
    private func startProbe(after interval: TimeInterval, trigger: CheckEvent.Trigger) {
        // Отпечаток на момент старта: ответ про прежний путь нельзя применять к новому.
        let expectedFingerprint = snapshotReader.snapshot().verdictFingerprint

        guard !isProbeInFlight else {
            // Записывается только нажатие: автоматические поводы приходят каждый такт,
            // и их пропуски — рабочее состояние, а не событие.
            if trigger == .manual {
                onCheck(CheckEvent(date: now(), trigger: trigger, outcome: .skippedProbeInFlight,
                                   fingerprint: expectedFingerprint))
            }
            return
        }
        // Проба по кнопке не уступает автоматической: пользователь нажал, и его запрос
        // обязан уйти — даже если расписание подошло в зазор между созданием задачи и её запросом.
        if pendingTrigger == .manual, trigger != .manual { return }

        let expected = revision
        pendingTrigger = trigger
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            await self?.runCheck(trigger: trigger, revision: expected, fingerprint: expectedFingerprint)
        }
    }

    /// Одна проверка: сперва адрес у сервисов адреса, и только если нужна страна — полная проба.
    ///
    /// Полная проба (ipinfo и подтверждение) спрашивается, когда: запомненного чтения нет;
    /// согласованный адрес отличается от адреса чтения; чтение неполное; сервисы адреса
    /// не дали согласия по молчанию (ipinfo тогда — источник адреса). Расхождение сервисов
    /// пробы не просит: пока адреса не сойдутся, спрашивать про страну нечего.
    ///
    /// Вся проверка — один «полёт»: второй не начинается, пока идёт первый. Журнал проверок
    /// получает одну запись на попытку: если за проверкой адреса идёт полная проба, запись
    /// у пробы, а трассы сервисов адреса идут в ней первыми.
    private func runCheck(trigger: CheckEvent.Trigger, revision expected: Int, fingerprint expectedFingerprint: String) async {
        guard await performCheck(trigger: trigger, revision: expected, fingerprint: expectedFingerprint) else { return }
        // Отметка конца — после применения ответа, а не после промежуточной проверки адреса.
        onCheckFinished(now())
    }

    /// `false` — проверку сняли (остановка охраны), и конца у неё нет.
    private func performCheck(
        trigger: CheckEvent.Trigger, revision expected: Int, fingerprint expectedFingerprint: String
    ) async -> Bool {
        pendingTrigger = nil
        isProbeInFlight = true

        let started = ContinuousClock.now
        let readings = await ipChecker.check(settings.activeIPServiceRequests)
        guard !Task.isCancelled else {
            isProbeInFlight = false
            return false
        }
        let address = AddressCheckReport(readings: readings, checkedAt: now(), durationMilliseconds: Self.milliseconds(since: started))

        // Проверка адреса — такой же ответ про путь, как и проба: к чужим настройкам
        // и чужому пути она не применяется.
        guard let fingerprint = admissibleFingerprint(
            revision: expected, fingerprint: expectedFingerprint,
            discarded: { outcome in self.note(address, trigger: trigger, outcome: outcome, fingerprint: expectedFingerprint) }
        ) else {
            isProbeInFlight = false
            return true
        }

        onAddressCheck(address)

        switch address.agreement {
        case .disagreed(let groups):
            isProbeInFlight = false
            note(address, trigger: trigger, outcome: .failed, fingerprint: fingerprint)
            applyDisagreement(groups, fingerprint: fingerprint)
            return true

        case .agreed(let agreed):
            if let established, established.isComplete, established.reading.ip == agreed {
                isProbeInFlight = false
                note(address, trigger: trigger, outcome: .answered, fingerprint: fingerprint)
                carryOver(established.reading, to: fingerprint)
                return true
            }

        case .insufficient:
            break
        }

        // Дальше идёт полная проба, и запись попытки — её: записи проверки адреса отдельно нет.
        // Адрес новый — страна о нём неизвестна: цели встают сразу, а не после ответа ipinfo.
        var probeTrigger = trigger
        if case .agreed(let agreed) = address.agreement, let established, established.reading.ip != agreed {
            probeTrigger = .addressChanged
            applyAddressChanged(agreed, previous: established.reading, fingerprint: fingerprint)
        }

        let probeStarted = ContinuousClock.now
        let report = await geoProbe.probe()
        isProbeInFlight = false
        guard !Task.isCancelled else { return false }

        applyLatestNetworkOutcome(
            report, address: address,
            revision: expected, fingerprint: expectedFingerprint,
            trigger: probeTrigger, durationMilliseconds: Self.milliseconds(since: probeStarted)
        )
        return true
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int((Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * 1000)
    }

    /// Барьер ответа: ревизия настроек и отпечаток выхода, снятые на старте, обязаны
    /// совпасть с нынешними. Возвращает нынешний отпечаток или `nil`, сообщив `discarded` причину.
    ///
    /// Барьер ревизии технически можно сузить — настройки и снимок читаются непосредственно
    /// перед применением, а от чужого пути защищает отпечаток, — но он держит инвариант
    /// «устаревший результат не возвращает safe» структурно, а не рассуждением, и он же
    /// единственный источник `discardedSettingsChanged` в общей схеме выгрузки. Цена — один
    /// запрос на правку настроек, событие редкое и пользовательское.
    private func admissibleFingerprint(
        revision expected: Int,
        fingerprint expectedFingerprint: String,
        discarded: (CheckEvent.Outcome) -> Void
    ) -> String? {
        guard revision == expected else {
            discarded(.discardedSettingsChanged)
            return nil
        }
        // Путь наружу сменился, пока проверка летела: её ответ описывает уже не нас.
        let fingerprint = snapshotReader.snapshot().verdictFingerprint
        guard fingerprint == expectedFingerprint else {
            discarded(.discardedPathChanged)
            return nil
        }
        return fingerprint
    }

    /// Адрес тот же, что у полного запомненного чтения: чтение переезжает на новый отпечаток
    /// и текущую ревизию настроек, решение принимается по нему — без ipinfo.
    private func carryOver(_ reading: GeoReading, to fingerprint: String) {
        established = EstablishedReading(reading: reading, fingerprint: fingerprint, revision: revision)
        announcedLoss = nil
        applyDecision(geo: .resolved(reading), origin: .established, fingerprint: fingerprint)
    }

    /// Сервисы адреса разошлись: пауза со своей причиной, прежнее чтение не трогается.
    /// Одна и та же пауза у обоих расхождений: между сервисами адреса и между ними и ipinfo.
    private func applyDisagreement(_ groups: [AddressGroup], fingerprint: String) {
        markAnswered(fingerprint)
        applyDecision(
            geo: .unavailable("сервисы адреса разошлись"), origin: established == nil ? nil : .established,
            fingerprint: fingerprint, unproven: .ipServicesDisagree(groups)
        )
    }

    /// Про этот путь при текущих настройках ответ получен — любой, включая «адреса разошлись»
    /// и «адрес сменился»: такт больше не объявляет потерю и не просит проверку, повтор —
    /// по расписанию.
    private func markAnswered(_ fingerprint: String) {
        answeredPath = AnsweredPath(revision: revision, fingerprint: fingerprint)
    }

    private func applyAddressChanged(_ observed: String, previous: GeoReading, fingerprint: String) {
        markAnswered(fingerprint)
        applyDecision(
            geo: .addressChanged(observed: observed, previous: previous), origin: .established,
            fingerprint: fingerprint
        )
    }

    private func applyLatestNetworkOutcome(
        _ report: GeoProbeReport,
        address: AddressCheckReport,
        revision expected: Int,
        fingerprint expectedFingerprint: String,
        trigger: CheckEvent.Trigger,
        durationMilliseconds: Int
    ) {
        let agreement = address.agreement
        let addressTraces = address.traces
        guard let fingerprint = admissibleFingerprint(
            revision: expected, fingerprint: expectedFingerprint,
            discarded: { outcome in
                self.note(report, addressTraces: addressTraces, trigger: trigger, outcome: outcome,
                          fingerprint: expectedFingerprint, milliseconds: durationMilliseconds)
            }
        ) else { return }

        // Сервисы согласились на A, а ipinfo назвал B ≠ A: провайдер выпустил их разными
        // выходами, и какой адрес наш, неизвестно. Это расхождение — пауза, а чтение B
        // не запоминается: вердикт про адрес A страны не получил.
        var ipinfoAddress: String?
        if case .resolved(let reading) = report.outcome { ipinfoAddress = reading.ip }
        if let groups = address.ipinfoDisagreement(ipinfoAddress: ipinfoAddress) {
            note(report, addressTraces: addressTraces, trigger: trigger, outcome: .failed,
                 fingerprint: fingerprint, milliseconds: durationMilliseconds, disagreement: groups)
            // Отчёт отдаётся ради трасс: трасса ipinfo объясняет расхождение. Само чтение B
            // не запоминается нигде, в том числе в показаниях: иначе попап и записи эпизода
            // называли бы адрес и страну, про которые решения нет.
            onTraceOnlyReport(report)
            applyDisagreement(groups, fingerprint: fingerprint)
            return
        }

        note(report, addressTraces: addressTraces, trigger: trigger,
             outcome: report.outcome.isResolved ? .answered : .failed,
             fingerprint: fingerprint, milliseconds: durationMilliseconds)
        // Отчёт отдаётся и при отказе: попап обязан показать, кто именно молчал.
        onReport(report)

        let geo = admissibleOutcome(of: report, agreement: agreement)
        switch geo {
        case .resolved(let reading):
            established = EstablishedReading(reading: reading, fingerprint: fingerprint, revision: revision)
            announcedLoss = nil
        case .degraded(let previous, _):
            // Тот же адрес — тот же выход, через какой бы интерфейс он ни шёл: вердикт
            // переходит на новый путь, иначе следующий же такт снова объявил бы потерю.
            established = EstablishedReading(
                reading: previous, fingerprint: fingerprint, revision: established?.revision ?? revision
            )
            announcedLoss = nil
        default:
            break
        }
        applyDecision(
            geo: geo, origin: geo.isResolved ? .current : (established == nil ? nil : .established),
            fingerprint: fingerprint
        )
    }

    /// Решение по чтению и его применение: общий хвост всех исходов проверки.
    /// `unproven` — причина «не доказано», когда политика её не знает (расхождение сервисов).
    private func applyDecision(
        geo: GeoOutcome, origin: VerdictOrigin?, fingerprint: String, unproven: UnprovenReason? = nil
    ) {
        let config = settings.guardConfig
        let snapshot = snapshotReader.snapshot()
        lastSnapshot = snapshot

        guard settings.isEnabled, config.hasTargets else {
            announcedLoss = nil
            emit(machine.apply(.disarmed, at: now()), origin: nil)
            return
        }

        let vpn = vpnAppStatus()
        let tunnel = VPNTunnelStatus(chosen: config.vpnTunnel, snapshot: snapshot)
        var decision = GuardPolicy.decide(GuardSignals(
            isEnabled: settings.isEnabled, vpn: vpn, tunnel: tunnel, geo: geo, config: config
        ))
        if let unproven, case .unproven = decision { decision = .unproven(unproven) }

        // Этот ответ откроет эпизод паузы — значит журналу нужен разбор свежести:
        // что было с выходом в момент, когда цели встали. Разбор есть только тогда,
        // когда прежний вердикт правда перестал описывать наш выход: молчание сервисов
        // при неизменном отпечатке свежести не теряет, и `nil` там — ответ, а не пробел
        // (состояние выхода в этот момент показания несут отдельными полями).
        if case .unproven = decision, established?.fingerprint != fingerprint {
            lastStaleness = stalenessNow(fingerprint: fingerprint)
        }
        emit(machine.apply(.verdict(decision, geo: geo), at: now()), origin: origin)
        lastStaleness = nil
    }

    /// Запись о состоявшейся пробе: показания и трассы сервисов как есть. Проба идёт за проверкой
    /// адреса, и это одна попытка — трассы сервисов адреса стоят в записи первыми.
    /// `disagreement` — проба ответила, но её адрес разошёлся с сервисами адреса: запись — неудача
    /// с текстом расхождения, а страна про не тот адрес в неё не идёт.
    private func note(_ report: GeoProbeReport, addressTraces: [GeoServiceTrace], trigger: CheckEvent.Trigger,
                      outcome: CheckEvent.Outcome, fingerprint: String, milliseconds: Int,
                      disagreement: [AddressGroup]? = nil) {
        var reading: GeoReading?
        if disagreement == nil, case .resolved(let value) = report.outcome { reading = value }
        onCheck(CheckEvent(
            date: now(), trigger: trigger, outcome: outcome, fingerprint: fingerprint,
            durationMilliseconds: milliseconds, ip: report.ip, country: reading?.primaryCountry,
            confirmedCountry: reading?.confirmedCountry, confirmSource: reading?.confirmSource?.rawValue,
            services: addressTraces + report.traces,
            detail: disagreement.map { UnprovenReason.ipServicesDisagree($0).displayText }
                ?? report.outcome.unavailableDetail
        ))
    }

    /// Запись о проверке адреса: трассы сервисов, согласованный адрес, причина неудачи.
    /// «Расхождение» и «недостаточно» — неудача, поэтому плановая проверка оставляет их в журнале.
    private func note(_ address: AddressCheckReport, trigger: CheckEvent.Trigger, outcome: CheckEvent.Outcome,
                      fingerprint: String) {
        onCheck(CheckEvent(
            date: now(), trigger: trigger, outcome: outcome, fingerprint: fingerprint,
            durationMilliseconds: address.durationMilliseconds, ip: address.agreedAddress,
            services: address.traces, detail: address.failureDetail
        ))
    }

    /// Что вышло из ответа ipinfo с учётом проверки адреса.
    ///
    /// ipinfo ответил, а сервисы адреса не дали согласия, и он назвал адрес полного запомненного
    /// чтения — `.degraded`: тот же адрес — тот же выход, цели работают, но зелёный тут врал бы.
    /// ipinfo молчит, а сервисы согласились на адрес, которого у чтения нет, — `.addressChanged`:
    /// страна не проверена, прошлое чтение к новому адресу не относится. Путь значения не имеет:
    /// тот же адрес означает тот же выход и после смены интерфейса.
    private func admissibleOutcome(of report: GeoProbeReport, agreement: AddressAgreement) -> GeoOutcome {
        switch report.outcome {
        case .resolved(let reading):
            if case .insufficient = agreement, let established, established.isComplete,
               established.reading.ip == reading.ip {
                return .degraded(previous: established.reading, detail: "сервисы адреса не ответили")
            }
            return .resolved(reading)
        case .unavailable(let detail):
            if case .agreed(let agreed) = agreement, let established, established.reading.ip != agreed {
                return .addressChanged(observed: agreed, previous: established.reading)
            }
            return .unavailable(detail)
        case .degraded, .addressChanged:
            return report.outcome
        }
    }

    /// Фаза уходит наружу, когда есть эффект, фаза сменилась или цели не работают.
    ///
    /// Такт без новостей при работающих целях экран не трогает. А вот стоящие и завершённые
    /// цели объявляются заново каждый такт: «запуск запрещён» — обязательство про процессы,
    /// которых на прошлом такте ещё не было, и снимать его молчанием нельзя.
    private func emit(_ effect: GuardEffect, origin: VerdictOrigin?) {
        let phase = machine.phase
        guard effect != .none || phase != lastEmittedPhase || phase.action != .run else { return }
        lastEmittedPhase = phase
        onPhase(phase, effect, origin)
    }
}

import Foundation

/// Что охрана делает с целями. Выводится из фазы, а не хранится рядом с ней:
/// две оси спеки — знание о выходе и действие над целями — связаны детерминированно.
public enum GuardAction: Equatable, Sendable {
    case run
    case pause
    case terminate
}

/// Шесть состояний охраны — то, что видит пользователь в заголовке статуса.
/// Причина прикладывается к состоянию как улика и его не определяет.
public enum GuardPhase: Equatable, Sendable {
    /// Охрана выключена или целей нет.
    case disabled
    /// Изменились одни настройки, проба в полёте. Цели работают: про выход
    /// правка не говорит ничего. Потеря вердикта по сети сюда не ведёт — она
    /// ставит цели на паузу (`exitNotVerified`).
    case verifying(cause: VerdictStaleness.Cause)
    /// Свежий safe. Цели работают.
    case protected(GeoReading)
    /// Ipinfo молчит, но резервный сервис назвал прежний адрес: это ответ, а не тишина,
    /// и он доказывает неизменность выхода. Цели работают, предупреждение.
    case interference(GeoReading, reason: UnprovenReason)
    /// Проба вернула «не доказано». Цели стоят, идёт отсчёт до потолка.
    case paused(since: Date, reason: UnprovenReason)
    /// Доказательство. Цели завершены, запуск запрещён.
    case danger(UnsafeEvidence)

    public var action: GuardAction {
        switch self {
        case .disabled, .verifying, .protected, .interference: return .run
        case .paused: return .pause
        case .danger: return .terminate
        }
    }

    /// Заголовок отвечает на «я защищён?», а не называет причину: причина — в строке
    /// объяснения (`StatusPresentation.explanation`), не здесь. Поэтому «На страже»
    /// и «Помехи» из прежней версии слились в одно слово: степень уверенности у обеих —
    /// «цели работают», и разница — в улике снизу и в цвете щита, а не в заголовке.
    public var title: String {
        switch self {
        case .disabled: return "Охрана выключена"
        case .verifying: return "Проверяю выход"
        case .protected: return "На страже"
        case .interference: return "На страже"
        // Пауза, ждущая первого ответа, плохого результата не видела: это проверка,
        // во время которой цели стоят, а не отказ.
        case .paused(_, .exitNotVerified): return "Проверяю выход"
        case .paused: return "Выход не подтверждён"
        case .danger: return "Небезопасно"
        }
    }

    /// Когда цели встали. `nil` — не стоят. Стоящая фаза ровно одна: «Пауза».
    public var pausedSince: Date? {
        switch self {
        case .paused(let since, _): return since
        default: return nil
        }
    }

    /// Причина стояния. `nil` — не стоят.
    public var pausedReason: UnprovenReason? {
        if case .paused(_, let reason) = self { return reason }
        return nil
    }

    /// Чтение, на котором стоит фаза. У стоящих и опасных фаз его нет.
    public var reading: GeoReading? {
        switch self {
        case .protected(let reading), .interference(let reading, _): return reading
        default: return nil
        }
    }
}

public enum GuardInput: Equatable, Sendable {
    /// Ответ пробы, пропущенный через политику. `geo` отличает свежий safe
    /// от safe по доказанной неизменности адреса (`.degraded`).
    case verdict(GuardDecision, geo: GeoOutcome)
    /// Переоценка по установленному чтению без пробы: правка настроек
    /// или возвращение VPN-приложения. Паузу не снимает — её снимает только проба.
    case reassessment(GuardDecision, reading: GeoReading)
    /// Локальное доказательство между пробами: VPN-приложение закрылось.
    case evidence(UnsafeEvidence)
    /// Вердикта про текущий путь нет.
    case verdictLost(VerdictStaleness.Cause)
    /// Такт часов: истечение потолка.
    case tick
    /// Охрана выключена или целей нет.
    case disarmed
}

public enum GuardEffect: Equatable, Sendable {
    case none
    case pause
    case resume
    case terminate
}

/// Переходы между шестью состояниями. Чистая функция состояния и входа:
/// контроллер — единственный владелец экземпляра, но правила живут здесь и проверяются
/// синхронно, без единой границы. Голден-фикстура — `shared/fixtures/guard-transitions.json`.
///
/// Цели работают только по ответу пробы. Холодный старт и смена пути обесценивают
/// вердикт и ставят цели на паузу сразу, до ответа: выключенный в клиенте VPN иначе
/// выпускал бы их напрямую всё время запроса. Снимает паузу safe — свежий или
/// доказанно тот же адрес. Счёта неудачных проб нет вовсе — первый же ответ
/// «сервисы не ответили» ставит на паузу, потолок считается только от её начала.
public struct GuardMachine: Equatable, Sendable {

    public private(set) var phase: GuardPhase

    /// Сколько цели могут стоять до завершения. Меняется настройкой и действует
    /// на текущую паузу сразу: отсчёт идёт от `pausedSince`, а не от смены.
    public private(set) var pauseCeiling: TimeInterval

    public init(
        phase: GuardPhase = .disabled,
        pauseCeiling: TimeInterval = PauseCeiling.standard.seconds
    ) {
        self.phase = phase
        self.pauseCeiling = pauseCeiling
    }

    /// Параметр, а не вход: фаза и момент постановки не меняются, меняется
    /// только порог `.tick`. Урезанный ниже простоянного потолок завершит цели
    /// на ближайшем такте.
    public mutating func setPauseCeiling(_ ceiling: TimeInterval) {
        pauseCeiling = ceiling
    }

    public func remainingPause(at now: Date) -> TimeInterval? {
        guard let since = phase.pausedSince else { return nil }
        return max(0, pauseCeiling - now.timeIntervalSince(since))
    }

    public mutating func apply(_ input: GuardInput, at now: Date) -> GuardEffect {
        switch input {
        case .disarmed:
            let effect: GuardEffect = phase.action == .pause ? .resume : .none
            phase = .disabled
            return effect

        case .verdictLost(let cause):
            switch phase {
            case .paused:
                // Уже стоим, и потолок считается от первого плохого известия.
                // Новая потеря ни возобновить, ни перезапустить отсчёт не вправе,
                // иначе минуту можно было бы продлевать вечно сменами пути.
                return .none
            case .danger:
                // Из «Опасно» выпускает только настоящий ответ пробы. Прежде
                // «Проверка» была стоящей фазой и переход туда был послаблением,
                // теперь он разрешал бы запуск целей без единой улики в пользу этого.
                return .none
            case .disabled, .protected, .interference, .verifying:
                // Правка одних настроек про выход не говорит ничего: цели работают,
                // а проба отвечает.
                guard cause != .configurationChanged else {
                    phase = .verifying(cause: cause)
                    return .none
                }
                // Сеть сменилась или вердикта не было вовсе — цели стоят до ответа.
                phase = .paused(since: now, reason: .exitNotVerified(cause))
                return .pause
            }

        case .evidence(let evidence):
            phase = .danger(evidence)
            return .terminate

        case .tick:
            guard let since = phase.pausedSince, now.timeIntervalSince(since) >= pauseCeiling else {
                return .none
            }
            phase = .danger(.pauseExpired(ceiling: pauseCeiling))
            return .terminate

        case .verdict(let decision, let geo):
            return applyVerdict(decision, geo: geo, at: now)

        case .reassessment(let decision, let reading):
            // Из «Выключено» переоценка — полноценный вердикт: цель добавили при
            // действующем чтении, и охране есть на чём стоять.
            if phase == .disabled {
                return applyVerdict(decision, geo: .resolved(reading), at: now)
            }
            switch decision {
            case .kill(let evidence):
                phase = .danger(evidence)
                return .terminate
            case .safe:
                // Снимается только доказательство, которое переоценка способна опровергнуть:
                // истёкший потолок опровергается лишь настоящей пробой.
                if case .danger(let evidence) = phase, !evidence.isPauseExpired {
                    phase = .protected(reading)
                }
                return .none
            case .unproven:
                return .none
            }
        }
    }

    private mutating func applyVerdict(_ decision: GuardDecision, geo: GeoOutcome, at now: Date) -> GuardEffect {
        switch decision {
        case .kill(let evidence):
            phase = .danger(evidence)
            return .terminate

        case .safe:
            let wasPaused = phase.action == .pause
            switch geo {
            case .degraded(let previous, let detail):
                // Адрес доказанно тот же — цели работают, но зелёный тут врал бы.
                phase = .interference(previous, reason: .geoUnavailable(detail))
            default:
                guard let reading = geo.reading else { return .none }
                phase = .protected(reading)
            }
            return wasPaused ? .resume : .none

        case .unproven(let reason):
            switch phase {
            case .disabled, .verifying, .protected, .interference:
                // Первый же ответ «не доказано» ставит на паузу: терпимости к молчанию
                // сервисов больше нет — она обменивала минуты работы целей на догадку,
                // что молчание временное.
                phase = .paused(since: now, reason: reason)
                return .pause
            case .paused(let since, .exitNotVerified):
                // Пауза ждала ответа, и ответ «не доказано» — её настоящая причина.
                // Отсчёт остаётся от потери вердикта.
                phase = .paused(since: since, reason: reason)
                return .none
            case .paused(let since, .addressChanged):
                // Пауза начата сменой адреса («страна не проверена»), а полная проба назвала
                // не тот адрес, что сервисы адреса: настоящая причина — расхождение, и она
                // заменяет временную. Прочие «не доказано» причину смены адреса не заменяют:
                // она остаётся самой точной. Отсчёт — от начала паузы.
                if case .ipServicesDisagree = reason { phase = .paused(since: since, reason: reason) }
                return .none
            case .paused, .danger:
                // Стоим или уже завершили: непроверенность ничего не добавляет,
                // потолок считает `tick` от начала паузы.
                return .none
            }
        }
    }
}

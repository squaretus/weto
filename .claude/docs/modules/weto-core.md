# WetoCore

## Purpose
Pure decision core of the kill switch: given a config, a network snapshot, a geo reading and a
process list, it decides whether targets must die and which pids to kill. It owns no I/O, so the
bulk of the project's tests stay synchronous and mock-free. Everything that talks to macOS lives
in `WetoSystem`; everything that holds state lives in `WetoShared`.

## Key files
- `macos/Sources/WetoCore/GuardPolicy.swift` — `GuardConfig`, `GuardSignals`, `UnprovenReason`
  (pauses), `UnsafeEvidence` (kills), `GuardDecision` (`.safe`/`.unproven`/`.kill`), the two
  decision entry points
- `macos/Sources/WetoCore/ProcessMatcher.swift` — rules × processes → pids to kill / rows to show
- `macos/Sources/WetoCore/ProcessTree.swift` — parent/child index shared by both matcher passes
- `macos/Sources/WetoCore/ProgramPath.swift` — `sameProgramAcrossVersions`: two absolute paths name
  the same program of a neighbouring version (text only, the disk is not read)
- `macos/Sources/WetoCore/IPAddress.swift`, `IPRange.swift` — `inet_pton` parsing, CIDR containment
- `macos/Sources/WetoCore/GeoResponses.swift` — DTOs and decoding for ipinfo / freeipapi / geojs
- `macos/Sources/WetoCore/GeoFailure.swift` — HTTP status / `URLError` code → wording shown to the user;
  `-1200` → `.tlsFailed` «ошибка защищённого соединения (TLS)» (the system text is English), the other
  certificate codes (`-1201…-1206`) still go through `.other` with the system text
- `macos/Sources/WetoCore/VoidResult.swift`, `Constants.swift`
- `macos/Sources/WetoCore/GuardMachine.swift` — `GuardPhase` (six phases, five titles — see
  `docs/design-system.md` "Щит статуса"), `GuardInput`, `GuardEffect`, the pure reducer
  `GuardMachine.apply(_:at:)`. Pinned by the shared golden fixture
  `shared/fixtures/guard-transitions.json` (version 5), run by both `GuardMachineTests` here
  and the Rust counterpart in `linux-guard`. Since v5: a pause that began as `addressChanged`
  changes its reason to `ipServicesDisagree` (countdown kept), and the boundary — no other
  "unproven" replaces it.
- `macos/Sources/WetoCore/AddressCheck.swift` — the address-service answers and what they mean:
  `IPServiceReading`/`IPServiceAnswer`/`IPServiceFailure` (texts shared with the journal and the
  add-time check), `AddressAgreement` (`agreed`/`disagreed(groups)`/`insufficient`),
  `AddressCheckReport` (`ipinfoDisagreement(ipinfoAddress:)` — services agreed on A, ipinfo named
  B), `AddressGroup` (`ipinfoName` = "ipinfo"), `IPServiceVerdict` (the add-time test result),
  and `AddressCheck.agreement/extractAddress/verdict/consensusText`. Pure; the port is
  `weto-core/src/ip_service.rs`.
- `macos/Sources/WetoCore/IPService.swift` — `IPService` (id, name, https URL, `jsonField` path,
  `IPServiceHeader`s with `secret`, `enabled`, `builtin`), the built-in `geojs`
  (`Constants.geojsIPURL`), `IPServiceList` (invariants: built-in is not removable, at least one
  active, a bad stored list is repaired on read) and `IPServiceListError` with the shared texts.
  Secret header values are never in `IPService`: `IPServiceSecrets` is the shape of the protected
  record (`Constants.ipServiceSecretsAccount` = `ip-service-secrets`).
- `macos/Sources/WetoCore/PauseCeiling.swift` — the four pause-ceiling choices (1/2/5/10 min,
  `standard` = 1 min), `init(storedSeconds:)` (unknown → 1 min) and `durationText` («5 мин»,
  «90 с») shared by the settings segments and the `pauseExpired` wording
- `macos/Sources/WetoCore/PausePlan.swift` — `PausePlanner.plan(matched:processes:)`: who gets
  SIGSTOP and in what order (shell before its target, parent before descendants; `resumeOrder`
  is the reverse), which roots are already stopped (`skipped`), which lost their foreground
  job (`backgrounded`) and, for every shell in the plan, the target whose terminal it holds
  (`shellTargets` — the journal record of a stopped shell is named after that target). A target is in the foreground when the leader of the tty's foreground
  group is the target itself or a descendant of it — subtree membership, not group equality:
  a tool the target started with its own job control (`setpgid` + `tcsetpgrp`) holds the group,
  and equality called such a target backgrounded and left its shell out of the plan. The shell
  candidate must therefore also share the target's terminal, otherwise the shell's own parent
  (`script`, tmux, Terminal) would be signalled — and it must actually be a shell
  (`PausePlanner.shellNames`): `login -fp user` from a real Terminal.app tree
  (`Terminal → login → -zsh`) holds the *same* controlling tty in its own process group, so
  when the matched root is itself the interactive shell nothing structural tells `login` from
  the zsh of a `script`/tmux session (both are session leaders — session leadership excludes
  exactly the shell we need). Only the job control does: `login` never takes the terminal back
  from a stopped target, so SIGSTOP to it is a signal off the point. `foregroundRoots` lists the
  rule roots that held the foreground when paused — the ones whose terminal mode `ProcessEnforcer`
  captures and later restores; `PausePlanner.holdsForeground(_:among:)` is the same foreground
  rule made public for that restore check. `PausePlanner.shellHoldingTerminal(of:among:)` — шелл, в который
  можно ввести `fg`: ближайший предок-шелл на терминале цели, и только пока терминал у него
- `macos/Sources/WetoCore/TerminalReturnTracker.swift` — история возврата цели в терминал, чистая и
  с `now` снаружи: `returning`, затем `offered` (кнопка) и `expired` (5 минут от снятия паузы),
  или `failed` (нажатие не помогло). `observe(waiting:at:)` на такт, `press`, `finished`.
  Порт — `weto-core/src/terminal_return.rs`
- `macos/Sources/WetoCore/Model/GeoModels.swift` — also `VPNAppStatus` and `VPNTunnelStatus`
  (`notChosen | down | bypassed(via:) | carrying`, built by `init(chosen:snapshot:)`)
- `macos/Sources/WetoCore/Model/` — `GeoModels`, `GeoProbeReport`, `NetworkSnapshot`, `ProcessSnapshot`
  (`terminalDevice` — the controlling tty, `e_tdev`, `0` without one),
  `TargetRule`, `KillEvent`, `KillDiagnostics`, `JournalExport`, `NetworkPhases` (per-request DNS /
  connect / TLS / first-byte timings, `stalledPhase` tells a dead tunnel from a slow service),
  `CheckEvent` (one connectivity-check attempt — trigger, outcome, fingerprint; the second journal,
  see `weto-shared.md`; trigger `addressChanged` = a full probe started because the services named a
  new address). `JournalExport.currentSchemaVersion` is 5: `settings.ipServices` (name, url,
  `jsonField` as an explicit `null`, enabled, builtin, headers) with secret values replaced by
  `IPServiceExport.Header.maskedValue` (`••••`); fixture `shared/fixtures/journal-export.json` v8,
  keys `ipServiceKeys` / `ipServiceHeaderKeys`
- `macos/Sources/WetoCore/Model/JournalEpisode.swift` — the journal as the window and `weto journal`
  read it: `group(_:)` folds `KillEvent`s by `episodeID`, ordered by the episode's newest record.
  Title — distinct target names joined by «, »; summary and readout from the earliest record;
  `resolutionLine` — distinct outcomes of non-shell records joined by «; » (the shell's own only
  when there is nothing else); `diagnosticsText` adds «процессов: N» for N > 1, never a pid. When
  `diagnostics.verdictOrigin == .established` and the IP is known, the readout is «последний
  подтверждённый выход: <ip>, <ipinfo country>» instead of «IP · ipinfo · <confirmer>»: a pause on
  silent services carries the previous verdict's address and countries, and «ipinfo: KZ · geojs: KZ»
  under «таймаут запроса» read as "everything said KZ, yet targets stopped". Display only — the
  record and the export are unchanged. Texts match `weto_config::journal::Episode` verbatim. `keepingLatest(_:of:)` is the journal's capacity
  rule: keeps the newest `limit` episodes whole (by the same newest-record order), never cuts one —
  a truncated episode lies about how many processes stopped. Used by `EventLogStore` with
  `Constants.eventLogEpisodeCapacity` (100, mirrors Linux `journal::EPISODE_CAPACITY`; the former
  record-count `eventLogCapacity = 100` is gone)
- Tests: `macos/Tests/WetoCoreTests/` (~100 cases; `ProcessMatcherTests`, `GuardPolicyTests` and
  `GuardMachineTests` are the load-bearing ones)

## Entry points
- `GuardPolicy.decideLocal(isEnabled:vpn:tunnel:config:) → GuardDecision?` — tri-state, see
  invariants; `vpn` is a `VPNAppStatus` computed by the caller from the process scan, `tunnel` a
  `VPNTunnelStatus` (default `.notChosen`) computed from the same pass's snapshot
- `VPNTunnelStatus(chosen: config.vpnTunnel, snapshot:)` — pure: not in `upInterfaces` → `.down`;
  up, but `snapshot.outgoing` names another interface → `.bypassed(via:)`; otherwise (carrier is
  the tunnel, or there is no carrier at all) → `.carrying`
- `UnsafeEvidence.isLocal` — `vpnAppNotRunning`, `vpnTunnelDown`, `trafficBypassesTunnel`
- `GuardPolicy.decide(GuardSignals) → GuardDecision` — full ordered chain. `pendingVerification`
  is gone: a lost verdict is `GuardMachine.apply(.verdictLost(cause:))` now, a reducer input,
  not a policy outcome — see `GuardMachine.swift` below.
- `GuardMachine.apply(_ input: GuardInput, at: Date) → GuardEffect` — the pure reducer:
  `.verdict`/`.reassessment`/`.evidence`/`.verdictLost`/`.tick`/`.disarmed` in,
  `.none`/`.pause`/`.resume`/`.terminate` out. `GuardController` owns the one live instance.
- `GuardMachine.setPauseCeiling(_:)` — the ceiling is a parameter, not a `GuardInput`
- `PausePlanner.plan(matched:processes:) → PausePlan` (`stopOrder`, `shells`, `shellTargets`,
  `backgrounded`, `skipped`, `foregroundRoots`)
- `PausePlanner.holdsForeground(_ target:, among processes:) → Bool` — `false` without a tty
- `GuardConfig.hasTargets`, `GuardConfig.hasWhitelist` — the whitelist stage is skipped entirely
  when the latter is `false`
- `ProcessMatcher.matches(in:rules:) → [MatchedProcess]`, `.pids(in:rules:) → [Int32]`
- `ProcessMatcher.runningTargets(in:rules:) → [RunningTarget]` — UI rows, one per session
- `NetworkSnapshot.verdictFingerprint → String` — the interface carrying the verdict request plus its local address, nothing else
- `AddressCheck.agreement(of: [IPServiceReading]) → AddressAgreement` — the rule: N=1 must answer;
  N=2 both, equal; N≥3 two equal and none different (silence is `insufficient`, never a disagreement)
- `AddressCheck.extractAddress(from:field:) → Result<String, IPServiceFailure>` — field path through
  `.` (a number segment indexes an array) or the whole body; IPv6 is a refusal (`.ipv6`), the guard compares IPv4
- `AddressCheck.verdict(of:reference:) → IPServiceVerdict` — add-time test against the current exit
  address; only `matchesExit` and `noReference` are `isAcceptable`
- `IPServiceList(stored:)`, `.add/.setEnabled/.remove`, `IPService.isValidURL` (https only)
- `IPAddress.isValid(_:)`, `IPRange.init?(_:)`, `IPRange.contains(_:)`
- `GeoResponses.decodeIPInfo/decodeFreeIPAPI/decodeGeoJS/makeReading`
- `ReleaseParser.parse(_:currentVersion:) → Result<UpdateInfo, Error>`, `ReleaseParser.latestReleaseURL`
- `UnprovenReason.displayText`, `UnsafeEvidence.displayText`, `GuardPhase.title` — user-facing
  wording lives here, not in the views (ported word-for-word to `weto-core::presentation` on Linux)
- `Result<Void, _>.isSuccess / .failureValue`
- `ProcessTree` is `public` but has no call site outside `ProcessMatcher`

## Dependencies
- Package deps: none. `macos/Package.swift` declares `.target(name: "WetoCore")` with an empty dependency list.
- Imports: `Foundation` only, plus `Darwin` in `IPAddress.swift` and `IPRange.swift` for `inet_pton`.
- Service / DB / queue / external API: none — the module never performs a request or a write.
- Consumers: `WetoSystem` (`GeoProbe`, `ProcessRegistry`, `TargetResolver`, `NetworkSnapshotReader`),
  `WetoShared` (`GuardController`, `ProcessEnforcer`, `GuardVM`, `SettingsStore`),
  `WetoMenuBar`, `WetoCLI`, `WetoHelper` (entry point only). Release parsing, versions and the download
  host allow-list moved to `UpdateKitCore` — see `modules/update-kit.md`.

## Side effects
<!-- generated, verify -->
- None by design; every public function is `static` and pure over its arguments.
- One exception: `Constants.appVersion` is a lazy `static let` that reads `Bundle.main.bundleIdentifier`
  and `CFBundleShortVersionString` on first access, and caches the result for the process lifetime.
  It is the only host-environment read in the module and yields `"dev"` whenever `Bundle.main` is not
  the `com.weto.app` bundle (i.e. under `swift test` and `swift run`).
- `GeoResponses` keeps a single shared `JSONDecoder` instance; it is stateless in current use but is
  not `Sendable`-annotated shared state to add configuration to.

## Invariants / assumptions
<!-- generated, verify -->
- **No system frameworks.** `Network`, `SystemConfiguration`, `AppKit`, `SwiftUI` and `URLSession`
  must never appear here. Every model type is a `Sendable` value type, so decisions can be computed
  off the main actor and compared in tests without mocks. Breaking this is the project's most
  expensive mistake.
- **`decideLocal` is tri-state and `nil` is not safe.** `nil` means "no local grounds, a network
  verdict is required"; `.safe` is returned only when the guard is off or no targets are configured.
  `GuardController` depends on that distinction — a caller that coalesces `nil` into `.safe` disables
  the whole geo half of the policy.
- **Both `GuardPolicy` entry points re-check `isEnabled && config.hasTargets` first.** That guard is
  what makes a disabled switch inert; it is duplicated on purpose in `decide` and `decideLocal`.
  `GuardMachine.apply(.disarmed)` is the reducer's own version of the same check — it always wins
  and returns to `.disabled` regardless of the current phase.
- **`.verdictLost` pauses unless the cause is `configurationChanged`.** From `disabled`,
  `protected`, `interference` or `verifying`, a network cause (`coldStart`, `networkChanged`,
  `configurationAndNetworkChanged`) goes to `.paused(since: now, reason: .exitNotVerified(cause))`
  with `.pause`; only `configurationChanged` goes to the running `.verifying`. `exitNotVerified`
  is never a policy decision — only this input sets it. Its title is «Проверяю выход», not «Выход
  не подтверждён». An `.unproven` verdict on such a pause replaces the reason and keeps `since`
  (effect `.none`); `.safe` without a reading keeps it standing. Already `paused`/`danger` —
  `.verdictLost` changes nothing, so a path change can neither resume nor restart the ceiling.
  Decision: the 2026-10-30 amendment in `decisions/pause-instead-of-kill.md`.
- **`ipServicesDisagree` is a pause reason, decided outside `decide`.** `GuardPolicy.decide` knows
  the reason (`UnprovenReason.ipServicesDisagree([AddressGroup])`, text «Сервисы адреса разошлись:
  geojs, myip — A; ipinfo — B») but never produces it: `GuardController` substitutes it into an
  `unproven` decision when the address check or the probe-vs-services comparison disagrees. In
  `GuardMachine` it replaces **only** the reason `addressChanged`, keeping `since`; every other
  "unproven" leaves that pause as it is. Groups are ordered by service count, then by first place
  in the list. Rule and rationale: `decisions/ip-address-services.md`.
- **Address services are validated at the door, not inside.** `IPService.isValidURL` (https +
  host) and `IPServiceList` run in the settings store; the guard trusts the list. https is not a
  style choice — secret headers must not travel in clear, and the transport adds "no redirects"
  (a 3xx is the service's refusal, `IPServiceFailure.http`).
- **Country comparison is case-insensitive at compare time**, not at storage time: both the blocked
  and the allowed sets, and the readings, are uppercased inside `decide`, so persisted settings may
  hold any casing.
- **The whitelist narrows, it never rescues.** It is asked last and only of an already agreed
  verdict: an empty list returns `.safe` unchanged, and a non-empty one demands the address be
  inside an allowed CIDR *or* the agreed country be in the allowed set. Blacklist, missing
  confirmation and country conflict all decide earlier by design — an allowed country must not be
  able to cancel strict fail-closed. Consequence: the same country in both lists is not a data
  entry error, the blacklist simply wins.
- **The whitelist reason is a diagnostic choice, not a decision.** `notWhitelistedIP` is reported
  when the list contains any ranges, `notWhitelistedCountry` when it is countries only. Both mean
  the same kill; swapping them changes only the sentence the user reads.
- **Rule order is significant.** `matches` uses `rules.first(where:)` and `runningTargets` uses
  `rules.firstIndex(where:)`, so the earliest matching rule names the process and owns the UI row.
- **`TargetRule.launchPaths` always starts with `path`** — the initializer prepends it and de-duplicates,
  so a rule built with an empty `launchPaths` still matches its own path.
- **Matching semantics per kind:** `appBundle` compares an `executablePath` prefix with an appended
  `"/"` (so sibling bundles sharing a name prefix do not match, and a trailing slash in the stored
  path is tolerated); `binary` compares full-path equality against `launchPaths`; `script` requires an
  exact equality with one `argv` element — never a substring, and never the interpreter path.
  `binary` and `script` also accept the same program of a neighbouring version
  (`ProgramPath.sameProgramAcrossVersions`): same segment count, identical file name, and every
  differing directory segment differs only in its first dotted series of two or more numbers, with
  the text before and after it identical (`/Applications/Tool/1.0.9/Tool` ↔ `…/1.1.0/Tool`,
  `~/.nvm/versions/node/v20.11.0/…` ↔ `v22.1.0`). A lone number is not a version (`Python311`), and
  the file name is exact (`python3.11` ≠ `python3.12`). The rule is shared with
  `path_text::same_program_across_versions` in `weto-core`; on macOS case is significant, as in all
  matching. `appBundle` does not use it.
- **Cycles in the process tree are assumed possible.** `ProcessTree.descendants` relies on a shared
  `seen` set plus `stepLimit = processes.count * 2`, and `topmostMatch` is bounded by the pid count.
  A snapshot where a parent points at its own descendant must terminate, not hang.
- **`verdictFingerprint` covers the traffic carrier and nothing else:** the interface the kernel
  picks for the verdict request plus that interface's local address. The address is in there because
  a tunnel can keep its name and change its address — that is a different network state. The set of
  interfaces is deliberately absent: a second VPN reconnecting on its own used to change the
  machine-wide fingerprint and pause, then kill, targets while the traffic never moved (before the
  pause model, that state was `verificationPending` and killed immediately — see
  `decisions/pause-instead-of-kill.md`). `out=-` (no carrier, or the geo host not resolved yet) is
  its own state, and a verdict cannot exist in it.
- **`VPNAppStatus` is the caller's answer, not the core's.** The core never scans processes; it only
  knows whether something was chosen (`config.vpnAppRule`) and what the caller reports. Each local
  check runs only when its source is chosen: app first (`config.vpnAppRule != nil`), then tunnel
  (`config.vpnTunnel != nil`); neither chosen → `nil`, geo alone decides. The two are mutually
  exclusive in settings (`SettingsStore` / `Settings` setters), never in the core.
- **The tunnel is the terminal version's choice only** (`GuardConfig.vpnTunnel`, set from
  `weto vpn set`). Its evidence — `vpnTunnelDown(name)`, `trafficBypassesTunnel(tunnel:via:)`,
  texts «VPN-туннель wg0 не поднят» / «трафик идёт мимо туннеля wg0 — через eth0», word for word on
  Linux — is **local** like `vpnAppNotRunning`: everywhere code used to special-case
  `vpnAppNotRunning` (reassessment without a probe, hiding the stale country, `StatusPresentation`)
  it now asks `isLocal`. A new local evidence must be added to `isLocal`, or the guard never lifts
  it without a probe and the popup shows the old country as if the exit were known.
- **`NetworkSnapshot.upInterfaces` is outside `verdictFingerprint`.** Only the tunnel status reads
  it. Putting it in the fingerprint would bring back the second-VPN trap: a corporate client
  reconnecting next to the working tunnel would void the verdict every time. `bypassed` is judged
  by the kernel route to the ipinfo host (`outgoing.interface`), so a tunnel that does not carry
  the verdict request is "bypassed" even when it carries other prefixes. No carrier at all is
  `carrying`, not `bypassed`: nothing leaves, so there is no leak — geo answers (probe fails →
  pause). Fixtures: `guard-policy.json` v5, two tunnel cases in `guard-transitions.json`.
- **`ProcessSnapshot.arguments` stays an array.** A joined command line must never be used for matching.
- **"Shell first" keeps the foreground only on a bare pty.** Under tmux, and GNU screen on Linux, the
  server continues the stopped shell at once and it takes the terminal anyway; the order is kept (it
  still works without them). Последствия чинит не план: режим терминала возвращают `foregroundRoots`
  и enforcer, передний план — ввод `fg` после паузы.
- **Отправленная команда возвратом не считается.** `fg` мог достаться другому заданию, поэтому
  `TerminalReturnTracker.finished(succeeded: true)` только запускает окно проверки в 3 с, а историю
  заканчивает наблюдение: цели больше нет в `waiting`. Срок кнопки считается от снятия паузы, а не от
  её показа. Пустой `waiting` на паузе стирает записи, и после новой паузы положена новая попытка.
  [bugs/tmux-takes-the-terminal-from-a-paused-target](../bugs/tmux-takes-the-terminal-from-a-paused-target.md).
- **The pause ceiling is a machine parameter, not an input.** `setPauseCeiling` touches neither
  the phase nor `pausedSince`; only the `.tick` threshold moves, and the deadline is always
  `pausedSince + pauseCeiling`. A change therefore applies to the current pause at once: raising
  it extends the pause, lowering it below the time already paused terminates on the next tick.
  `UnsafeEvidence.pauseExpired(ceiling:)` carries the ceiling that fired, because the setting may
  change afterwards and the record must name the number that was in force. Compare by
  `isPauseExpired`, not `==`: equality now includes the ceiling. The evidence is not serialized —
  the journal export format did not change.

## Failure hotspots
<!-- generated, verify -->
- **The check order in `GuardPolicy.decide` is the security contract**, not a style choice: blacklist
  before country, primary country before `confirmationUnavailable`, `countryConflict` before the
  whitelist stage, which is last of all. Reordering compiles, keeps most tests green and silently
  weakens fail-closed. The canonical order is in
  `.claude/rules/ARCHITECTURE.md` → "Инварианты, общие для обеих реализаций".
- **`decide` has an unreachable branch:** the `geoUnavailable("нет данных")` fallback can only fire if
  `GeoOutcome` gains a third case. Adding one routes it into a generic reason instead of a compile error.
- **`GeoFailure.other` is load-bearing, not a leftover:** it is the escape hatch for codes the
  classifier does not know. Replacing it with a fixed wording would present an unknown failure
  as a known one — the popup would say "нет сети" about a certificate error.
- **`matches` and `runningTargets` implement root selection and de-duplication separately** and share
  only `ProcessTree`. A fix applied to one (session ownership, child counting, app-bundle collapsing)
  is easy to forget in the other; both have dedicated cycle tests for that reason.
- **`runningTargets` merges `appBundle` rows by `entry`.** Two rules pointing at the same entry with a
  different `kind`, or the same app reached through two different entries, will not collapse into one row.
- **`Constants.appVersion == "dev"` outside the app bundle** makes `ReleaseParser.parse` (now in
  `UpdateKitCore`) fail with `invalidVersion`. This is why `UpdateController` takes the current
  version as a parameter instead of reading the constant directly; a new caller that reads it will
  "work" in the app and fail in tests.
- **`WetoUpdate.configuration` is the single place that names the repository and the daemon.**
  `Constants.githubRepoURL` is derived from it; a second copy of those strings is a bug.
- **Architecture is a compile-time fact.** `MacArchitecture.current` (`#if arch(x86_64)`, raw values
  = `uname -m`) feeds `WetoUpdate.assetNameTemplate(for:)` (`Weto-{version}.pkg` / `Weto-Intel-{version}.pkg`)
  and `CLIUpdate.assetName(version:architecture:)`; binaries are never universal, so an Intel copy
  updates only from Intel assets. Do not rename the arm64 package (see `runbooks/release.md`).
- **`IPRange.contains` returns `false` for a family mismatch or unparsable input.** Errors are absent
  by design: an entry that survived `IPRange.init?` but is compared against the wrong family simply
  never matches, and no reason surfaces to the user.

## Related docs
- Map and cross-module contracts: `.claude/rules/ARCHITECTURE.md` (check order, fail-closed rules,
  VPN qualification, script-vs-argv matching)
- Project pitfalls that shape this module (symlinked binaries, shebang scripts, GUI-only workspace
  notifications): `.claude/CLAUDE.md` → "Ловушки предметной области"
- `features/geo-whitelist.md` — the optional allowed-exits list and where its stage sits
- `features/pause-instead-of-kill.md` — the six-phase reducer and the SIGSTOP/SIGCONT plan
- `features/terminal-version.md`, `modules/weto-cli.md` — the only place a tunnel is chosen
- `bugs/`, `decisions/` — `decisions/vpn-app-instead-of-tunnel.md`,
  `decisions/vpn-tunnel-in-terminal-version.md`,
  `decisions/geo-confirmation-services.md`, `decisions/ip-address-services.md`,
  `decisions/pause-instead-of-kill.md`,
  `bugs/tmux-takes-the-terminal-from-a-paused-target.md`,
  `bugs/target-named-by-its-version-directory.md`

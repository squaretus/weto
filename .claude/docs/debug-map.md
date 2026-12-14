# Debug Map

<!-- Add entries as recurring bug categories surface:
     ## If X is broken — see file1, file2, serviceY -->

## If targets die while the VPN looks perfectly healthy

Read the journal first — the reason is stored per episode and it splits the search in two.
On macOS it is a file, not `UserDefaults` any more:
`~/Library/Application Support/weto/journal.json` (Linux: `~/.local/state/weto/journal.json`).

Killing requires *proof* (`UnsafeEvidence`) — everything else pauses (`UnprovenReason`), so a
`kind: .terminated` record with no clear local cause is the one worth chasing here; a
`kind: .paused` record for the same episode means the guard is only *waiting*, not accusing
anything, and belongs in the section below instead.

- **A lost verdict (no evidence yet, «Проверяю выход»)** — the previous verdict was declared stale
  by a fingerprint or revision change. A network cause (cold start, path change) pauses the targets
  at once with `exitNotVerified` («Выход ещё не проверен: …», «Цели остановлены»); only a
  settings-only revision bump (`GuardPhase.verifying`, Linux) keeps them running — see the
  2026-10-30 amendment in `decisions/pause-instead-of-kill.md`. If something died, the bad actor
  is that pause's ceiling (the chosen 1–10 min with no answer, counted from the loss,
  `UnsafeEvidence.pauseExpired(ceiling:)`) or actual proof, not the lost verdict itself. Suspect the
  freshness pair: `GuardController.evaluate`/`applyLatestNetworkOutcome` and
  `NetworkSnapshot.verdictFingerprint` (Linux: `controller.rs::run`,
  `network.rs::verdict_fingerprint`). Anything entering the fingerprint that the verdict does
  not actually depend on shows up as spurious pauses/kills — that is how a second VPN reconnecting
  beside the chosen tunnel used to kill the targets outright, before the pause model existed.
- **`vpnAppNotRunning`** (`UnsafeEvidence`, always kills — an unchosen app is not a reason for
  anything) — a local reason, no network involved. The suspects are the process scan and the
  rule: `ProcessEnforcer.vpnAppRule` (resolution follows symlinks and version-numbered paths, and
  is refreshed every 2 s) and `ProcessMatcher`. A client that updated itself and moved to a new
  path is the usual trap.
  Before suspecting either, check that the sweep sees the process at all: compare
  `NSWorkspace.runningApplications` (or `proc_pidpath` on the pid) against the list
  `ProcessRegistry.allProcesses` returns. A pid that exists but is absent from the list means the
  enumeration is truncated — `bugs/a-quarter-of-the-process-list.md`. The same truncation makes a
  long-lived target silently unkillable, which looks like nothing at all rather than a wrong reason.
- **A lost verdict right after the tunnel came up or went down** — the traffic carrier changed,
  so the fingerprint changed. Suspects: `KernelRouteProbe` (is the ipinfo host resolved? `out=-`
  means it is not) and the `PF_ROUTE` subscription. This alone pauses the targets until the check
  answers (the address services naming the remembered address resume them at once; services silent
  and ipinfo naming it resume them into «Помехи» on the new path); it
  becomes a kill only via proof or the pause ceiling.
- **`notWhitelistedIP` / `notWhitelistedCountry` («… не входит в белый список»)** — not a
  malfunction: a non-empty whitelist is in the settings and the exit matched none of it. The list
  lives under `allowedCountryCodes` / `allowedIPRangeTexts` (Linux: `allowed_countries` /
  `allowed_ip_ranges` in `config.toml`); an empty one cannot produce these reasons. Which of the two
  reasons appears depends only on whether the list contains ranges — see `features/geo-whitelist.md`.
- **`geoUnavailable` / `confirmationUnavailable`** — the boundary answered badly. `GeoProbe`,
  `GeoFailure`, and the rate limits in `decisions/geo-confirmation-services.md`.

## If targets pause with «Сервисы адреса разошлись» (`ipServicesDisagree`)

Not a malfunction of the guard: the address services named different addresses, or they agreed on
one and ipinfo named another (a group called `ipinfo` in the text). Which exit is ours is unknown,
so the targets pause; the ceiling then terminates them. Open `checks.json` — one record per attempt
with the traces of every service first (code, time, raw body) — and the card «Сервисы адреса»
(`weto ipservice list`): the last address each service named. The usual cause is a service the
provider releases through another exit than the chosen profile — switch it off
(`weto ipservice off <name>`) and re-run `runbooks/verify-geo-services.md` for it. Suspects in code:
`AddressCheck.agreement` / `weto_core::ip_service`, `GuardController.performCheck` +
`applyLatestNetworkOutcome` (macOS) / `controller.rs` (Linux). A service that answers IPv6 or has no
JSON field reads as *silent*, not as a disagreement. `decisions/ip-address-services.md`.

## If the guard asks ipinfo too often, or never

Only a new address, an incomplete reading (no confirmed country yet) or silent address services send
a check to ipinfo; check-log records of trigger `addressChanged` mark the first. An empty ipinfo line
next to a known address in the popup means the full probe has not run for it yet. The remembered reading is the last
*verified* address, so a disagreement does not replace it. `GuardController.performCheck`.

## If an update is refused with «Обновление не прошло проверку подписи»

Any platform, any path (macOS helper, `weto update`, Linux app, Windows installer). The reason says
which step: `релиз не подписан` (no `SHA256SUMS` or `SHA256SUMS.sig` in the release — the CI step
`Sign checksums` did not run or the files were not published), `подпись не совпала` (the key in the
code differs from the one CI signed with, or the file changed), `файла <имя> нет в списке
контрольных сумм` (the asset is not named from the tag's version), `контрольная сумма … не
совпала` (the download is damaged or replaced). `runbooks/release.md` → «Release signature»;
`decisions/release-signing-without-team-id.md`.

## If the app cannot update or uninstall the helper (macOS)

`/Library/Logs/weto-helper.log` (and `log show --predicate 'subsystem == "com.weto.helper"'`):
«соединение отклонено … закрепление приложения (cdhash) не найдено» — no
`/var/db/weto/client-cdhash`, `postinstall` did not pin the app; «закреплению … нельзя доверять» —
the file or `/var/db/weto` is not root-owned / is a link / has wide rights. An app re-signed by
hand has another cdhash and is refused. «Удаление отклонено: нет подтверждения администратора» —
the password was not given or the right `com.weto.helper.uninstall` is not registered
(`security authorizationdb read com.weto.helper.uninstall`). `modules/weto-helper.md`.

## If targets are stopped (SIGSTOP) but weto is not running

This is what weto crashing during a pause looks like from the outside: the targets froze and
nothing ever un-froze them because the process that owns the countdown is gone.

- Check `stopped.json` next to the journals
  (`~/Library/Application Support/weto/stopped.json`): a non-empty file after weto has been
  relaunched means `GuardVM.start() → ProcessEnforcer.resumeOrphans()` either has not run yet or
  refused every entry. `resumeOrphans` only sends `SIGCONT` when the live process at that pid is
  *still stopped* **and** *still has the same `executablePath`* — a pid reused by an unrelated
  process since the crash is deliberately left alone, which looks like "weto didn't resume it" but
  is the safe behaviour, not a bug.
- If the file itself does not decode, `StoppedFile.load()` returns `.corrupted` (read as empty, so
  startup is never blocked by it) and `GuardVM.start()` writes a `CheckEvent(trigger:
  .startupRecovery, outcome: .ledgerUnreadable)` into the check-journal
  (`~/Library/Application Support/weto/checks.json`) — that entry is the only trace that the
  "resume everyone we stopped" obligation went unmet this run. An entry that *survives* the
  recovery (the process is still stopped after its `SIGCONT`) writes a
  `standingProcessesRemain` entry with the same trigger and shows up as a badge with the `fg`
  hint in the popup — if a target is stopped after a relaunch and neither is there, the seeding
  in `GuardVM.surfaceRecovered` is the suspect.
- If weto was **uninstalled** while targets stood, nothing will ever resume them: the ledger was
  deleted with the app. That path is supposed to prevent exactly this — `GuardVM.confirmResumed()`
  / `GuardController::confirm_resumed` re-signal and re-read before the files go, and anything
  still standing is put in front of the user. A frozen target after an uninstall therefore means
  either «Удалить всё равно» was chosen (only `fg` in its own terminal will bring it back) or that
  confirmation step was skipped — see `MaintenanceCard.swift` / `settings_window.rs`.
- A target stuck stopped *while weto is running* is a different bug: check `GuardVM.phase.action`
  — if it is not `.pause`, `applyCurrentAction`/`pauseTargets` should not be touching it at all, and
  the suspect is `ProcessEnforcer.pause`'s "already stopped" de-dup (`StoppedIdentity`, keyed on
  pid **and** path — a stale ledger entry for a *different* process that reused the pid can mask a
  fresh target that genuinely needs `SIGSTOP`).

## If a Windows target stays frozen after a pause

Приостановка Windows считается по потокам, SIGSTOP — нет. Цель, которая стоит при работающем weto,
пустом `stopped.json` и без записи `startupRecovery` в `checks.json`, — лишние слои
`NtSuspendProcess`: учёт увидел новый поток идущим, одно «продолжить» сняло один слой, запись ушла.
Смотри память сигнальщика `held` и путь повторного стопа (`suspend_running_threads`) в
`windows/crates/weto-sys-windows/src/process_signaler.rs`, «стоит» — `process_table::is_suspended`.
Вернуть уже замороженную — Монитор ресурсов («Возобновить процесс») по разу на каждый слой или
перезапуск цели. `bugs/windows-target-frozen-by-stacked-suspensions.md`.

## If a target stopped being guarded after the program updated itself

Сначала — что записано целью. Симлинк, `.desktop` или `.lnk` охрана разрешает заново раз в 2 с
(`weto-guard/src/rules.rs`, `RuleCache`). Путь с версией в каталоге (`WindowsApps\…_6.28899.6.0_…`,
`app-1.0.9`, `v20.11.0`) держит матчер ядра: `path_text::same_program_across_versions`. Если версия
в каталоге не похожа на серию чисел через точку или сменилось имя файла, совпадения нет.
На macOS заново разрешает `ProcessEnforcer` (то же окно 2 с, `lastKnownRules`), а версионный путь
держит `ProgramPath.sameProgramAcrossVersions` в `ProcessMatcher`.
`bugs/target-named-by-its-version-directory.md`.

## If the Windows update is offered again and again

Тихий `setup.exe` прервался, и `DeinitializeSetup` поднял прежнюю версию. Первым делом —
`%LOCALAPPDATA%\weto\cache\updates\setup.log`: код 5 после повторов замены `Weto.exe` /
`weto_ffi.dll` — файл ещё занят выходящим процессом (`WaitForWetoToExit` в `windows/installer/weto.iss`
не дождался или WMI не прочитался — строки `weto: Weto still running after 30 s` /
`weto: WMI failed: …`).
Пока охрана держит цели, установщик и не должен запускаться (`guard_holds_targets`).
`bugs/windows-update-offered-again-and-again.md`.

## If a target is not killed at all, or never shows up as running

The process sweep is the first suspect, not the policy: `ProcessRegistry.allProcesses` must return
every pid the kernel has (`launchd` is the cheap check), and only then does `ProcessMatcher`
matter. See `bugs/a-quarter-of-the-process-list.md`.

On Windows, «Небезопасно» with an empty kill journal means the rule matched nothing: look at the
target entry in the export. A bare name not on `PATH` (Store/MSIX apps have no `.lnk` and a
versioned `WindowsApps` path) must match by program name — `path_text::names_program` in
`process::matches_paths`. See `bugs/bare-name-target-on-windows-matched-nothing.md`.

## If a Linux target never matches, or is signed with a version number

The chain from a `.desktop` entry to the process is where this goes wrong, not the matcher.
`weto_core::launcher::command_from_desktop_entry` on the entry's `Exec` line is the first check: a
leading `env` or `sh -c` must have been dropped, and `steam`/`flatpak` must come back as
`Indirect` — a target resolved to `/usr/bin/steam` or `/usr/bin/env` matches far too much, one
that silently resolved to the launcher matches nothing at all. `NeedsPath` reaching the settings
window is not a failure: it is the second dialog asking the user for the program file. A target
labelled «2.1.241» instead of its application name means the name did not come from `Name=` —
`target_resolver::display_name_for` and the locale it derives from `LC_MESSAGES`/`LANG`.

## If Linux weto does not come back after a reboot, or survives its own uninstall

Both are the same class: something named the binary by a path that is not stable. The only stable
one is `~/.local/bin/weto` (`Paths::launcher`) — `bugs/launch-path-is-the-symlink-not-the-version.md`.
Check `~/.config/autostart/weto.desktop`'s `Exec=` (a versioned path there is the bug) and the kill
loop in `linux/scripts/uninstall.sh` (it must match on the process name plus `/proc/<pid>/exe`).

## If a Linux target stops being guarded after it updates, or the VPN app reads as closed

The guard's rules come from `weto_guard::rules::RuleCache`, re-resolved every 2 s — not from the
path stored at add time. Compare the target's `/proc/<pid>/exe` with what `locate_target(entry)`
returns now; a ` (deleted)` suffix must not reach the matcher (`ProcRegistry` strips it).
`bugs/linux-rules-resolved-once.md`.

## If a Linux script target (npm/pip tool, `Exec=node …`) is never guarded

`/proc/<pid>/exe` of a script is its interpreter, so the rule must be `Script` and match argv.
Check `locate_target_with_kind(entry).kind` and that `cmdline` carries the script by an absolute
path — bare names in `launch_paths` are ignored on purpose. A `.desktop` target equal to an
interpreter (`/usr/bin/node`) is the bug. `bugs/linux-script-targets-matched-as-binary.md`.

Past failures worth reading before guessing: `bugs/tunnel-without-network-service.md`
(a healthy tunnel reported as bypassed, and third-party 429s killing targets),
`bugs/a-quarter-of-the-process-list.md` (three quarters of the machine invisible to the guard).

## If the terminal version (`weto`) kills targets with «VPN-туннель … не поднят» / «трафик идёт мимо туннеля …»

Local evidence from `VPNTunnelStatus` / `tunnel_status` (`WetoCore/Model/GeoModels.swift`,
`weto-core/src/network.rs`): the name is not in `upInterfaces` (needs `IFF_UP` **and**
`IFF_RUNNING` — `RaisedInterfaces.swift`, `weto-sys/src/network_snapshot.rs` `KernelInterfaces`),
or the kernel route to the ipinfo host leaves elsewhere. `weto vpn list` shows both lists
as the guard sees them. If `vpn set X` picked app instead of tunnel (or back) — the auto-detection
order is in `CLI.vpnKind(of:…)` / `commands.rs` `detect_vpn_kind`; force with `--tunnel`/`--app`.
`decisions/vpn-tunnel-in-terminal-version.md`.

## If `weto` does not react to a settings command, or refuses to `run`

Edits reach a running guard by re-reading: Linux `weto-cli/src/store.rs` (`WatchedSettings`, file
stamp), macOS `SettingsStore.reloadFromDefaults()` from `WetoCLI/GuardRunner.swift`. Check the run
log for «настройки …». A command run **without `sudo`** next to a root guard is refused
(«охрана установлена на всю машину — sudo weto …»), and one run with `sudo` writes root's storage,
not the user's — euid picks it (`CLIEnvironment.live`, `context.rs` `Context::from_env`). macOS
root suite via `sudo` with preserved `HOME` is unverified live — suspect it first if edits never
arrive. `run` refusals: `run.lock` held (`RunLock`), or — for a **user** guard only — the GUI app
detected (`run.rs` `app_is_running`, `Boundaries.swift` `WetoAppProcessDetector`). A root guard
never refuses because of the app: it logs «… охрана всей машины продолжает работу» and keeps
guarding (`app_conflict` / `GuardRunner.appConflict`) — the app marker is a path any user can fake.
`modules/weto-cli.md`, `decisions/whole-machine-guard-from-root.md`.

## If a target added through `sudo weto target add` is never matched

A bare name not found by root is looked up in the `PATH` of `SUDO_USER` (login shell via
`su -l`/`runuser -l`, 3 s timeout, then `~/.local/bin`, `~/bin`, `~/.cargo/bin`, …) and stored as
the unresolved absolute path — check the third line «найдено в PATH пользователя …» of
`target add` and the `entry` in the config. No `SUDO_USER` (logged in as root directly) → root's
`PATH` only; add by full path. Linux: root inside a container or a unit without `CAP_SYS_PTRACE`
cannot read other users' `/proc/<pid>/exe`, so their targets look «не запущено». macOS: a target under `/tmp` or `/var` — `resolvingSymlinksInPath` strips
`/private`, while `proc_pidpath` reports `/private/tmp/…` (`WetoSystem/TargetResolver.swift`);
known and open, hits the GUI too.

## If `weto update` / the installer refuses, or a new release is not offered

`WetoCLI/Update.swift`, `weto-cli/src/update.rs`, `shared/cli/install.sh`. Asset names must agree
across `linux/scripts/build.sh`, `macos/scripts/make-cli.sh`, `release.yml` and both readers;
`SHA256SUMS` **and `SHA256SUMS.sig`** must be in the release («Обновление не прошло проверку подписи:
…» — see the entry below). «нет терминальной версии для этой системы» = an app-only
release (by design not "available"); «версия этой сборки неизвестна» = a `dev` build.
«архив … не годится» on macOS = `._weto` / xattrs in the tarball. Linux binary «not found» /
GLIBC errors on a server = a non-musl build slipped through. `sudo weto service install` refusing with
«Системная служба запускает weto от root, поэтому файл и его каталоги должны принадлежать root…» = the
binary or one of its directories is not root-owned or is writable by others: install into
`/usr/local/bin`. `runbooks/release.md`.

## If the probe times out for minutes while the VPN is fine

Look at `checks.json`: failures with DNS, connect and TLS all `0` mean the request went out over a
pooled connection that never answered. Fixed by a session per request (macOS); Linux builds an agent
per call. `bugs/stale-pooled-connection-under-fake-ip-tunnel.md`.

## If `fg` returns a paused terminal target that ignores the keyboard

tmux continues the stopped pane shell at once, so the shell takes the terminal and changes its mode;
`claude` does not restore raw mode. The guard restores the mode itself once the target is in front
again — check that the snapshot has `terminalDevice`/`tty_nr`, that the target was in
`PausePlan.foregroundRoots`, and that the ledger let it go. Restoring is in-memory: a weto restart
between pause and `fg` loses it. `bugs/tmux-takes-the-terminal-from-a-paused-target.md`.

## If a target is drawn after a pause, but the keys go to the shell

Цель осталась в фоне: сервер tmux или GNU screen (Linux) продолжил шелл посреди паузы, и шелл забрал
терминал. Охрана вводит `fg` сама, поэтому смотри, что показывает попап:

- кнопка «Вернуть в терминал» — автоматика не смогла. Терминал не у шелла этой цели
  (`shellHoldingTerminal` / `shell_holding_terminal`), шелл незнакомый по имени, родитель шелла
  не tmux и не screen, бинарник мультиплексора или каталог сокетов не прошли проверку, отказ в Automation;
- «в фоне: введите fg» — кнопку не нажали за 5 минут;
- ничего — weto перезапускался между паузой и возвратом (`savedModes` в памяти), либо цель ушла в фон
  не с паузы. У терминальной версии от root ввода нет вовсе (`mayType` / `may_type`).

`macos/Sources/WetoShared/GuardVM.swift`, `macos/Sources/WetoSystem/TerminalForegroundReturner.swift`,
`linux/crates/weto-guard/src/controller.rs`, `linux/crates/weto-sys/src/terminal_return.rs`.

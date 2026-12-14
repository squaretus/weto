# Linux guard (Rust)

The Linux implementation of weto's guard: same product, same policy, no shared code with
the Swift side — only shared data (`shared/fixtures`, `shared/icon`, `shared/tokens`).
Five of its crates — `weto-core`, `weto-config`, `weto-sys`, `weto-guard`, `weto-update` — are
also the guard of the upcoming Windows build and must compile there; see "Shared with Windows".

## Key files

| Crate | File | Responsibility |
|---|---|---|
| `weto-core` | `policy.rs` | `decide`, `decide_local` — port of `GuardPolicy`, three-outcome `GuardDecision` |
| `weto-core` | `network.rs` | `NetworkSnapshot` (`up_interfaces`, outside the fingerprint), `verdict_fingerprint`, `VpnTunnelStatus` + `tunnel_status` (terminal version only) |
| `weto-core` | `process.rs` | target matching, descendant walk — port of `ProcessMatcher`/`ProcessTree` |
| `weto-core` | `geo.rs` | readings, failures, `GeoProbeReport`, response parsing; `GeoFailure` mirrors macOS codes and texts (`from_transport(-1200)` → `TlsFailed`), though `weto-sys::translate_transport` never emits `-1200`: ureq TLS errors arrive as `Io`/`ConnectionFailed` and read «сервис недоступен» |
| `weto-core` | `ip.rs` | address validation and CIDR |
| `weto-core` | `ip_service.rs` | port of `AddressCheck` + `IPService`: `IpService`/`IpServiceHeader`, `AddressCheck` and `AddressAgreement` (the rule: 1 must answer, 2 both equal, 3+ two equal and none different; silence is `Insufficient`), `ipinfo_disagreement`, `test_verdict`, `answer_from_reply`/`trace_of`, `normalize_ip_services` (repair on load), `HeaderSecrets` (the shape of the protected record), the shared texts (`CONSENT_HINT`, `URL_HINT`, `LAST_ACTIVE_TEXT`, …). The only copy of the rule on the Rust side — also the Windows bridge's |
| `weto-core` | `guard_machine.rs` | `GuardMachine` — the pure reducer: six phases, `GuardEffect`, the pause ceiling as a parameter (`set_pause_ceiling`) |
| `weto-core` | `pause_ceiling.rs` | `PauseCeiling` (1/2/5/10 min, default 1 min, unknown → 1 min), `duration_text`, `countdown_text` — port of macOS `PauseCeiling` and `WetoPauseBadge.remainingText`; `countdown_until(deadline, now)` (seconds rounded up, no deadline → «пауза») — one for the GTK badge and the Windows status model |
| `weto-core` | `path_text.rs` | paths as text for both systems: `file_name` (by `/` or `\`), `program_stem` (without `.exe`), `is_absolute` (`/…`, `C:\…`, `C:/…`, `\\server`), `same_path` (case-insensitive on Windows only), `names_program` (Windows only: a bare name matches by program stem), `same_program_across_versions` (both systems: the same file name under a directory that differs only by its dotted version run); used by process matching, pause-plan shell names, `target_fallback_name`, `RuleCache`, the controller and `locate_with_launch_paths` |
| `weto-core` | `pause_plan.rs` | who gets `SIGSTOP` and in what order; `foreground_roots`, public `holds_foreground`; `shell_holding_terminal` — шелл, в который можно ввести `fg`; `PausedProcess`, `RecoveredProcess` |
| `weto-core` | `terminal_return.rs` | `TerminalReturnTracker`, порт macOS: `Returning`, `Offered`, `Failed`, `Expired`; `VERIFY_WINDOW` 3 с, `OFFER_WINDOW` 5 минут |
| `weto-core` | `presentation.rs` | status wording built straight from `GuardPhase`: `shield_color`, `explanation(phase)`/`should_explain` (no countdown — that is on the pills), `status_lines`, `idle_targets`; notification texts `terminated_notification` / `backgrounded_notification` (`NotificationText`), shared by the D-Bus notifier and the Windows bridge; `target_description` treats `C:\…` as a path |
| `weto-sys` | `network_snapshot.rs` | kernel route probe: who carries the traffic; `InterfaceListing` / `KernelInterfaces` (`getifaddrs`, `IFF_UP` and `IFF_RUNNING`) |
| `weto-sys` | `network_events.rs` | netlink subscription |
| `weto-sys` | `process_registry.rs` | `/proc` reader with a swappable root; process group, tty foreground group, controlling tty (`tty_nr` → `terminal_device`), `T` state |
| `weto-sys` | `process_signaler.rs` | `SIGSTOP` / `SIGCONT` / `SIGKILL`, strictly in list order; `SignalResult::is_delivered` treats `PROCESS_GONE` as delivered (`ESRCH` on Linux, `87` `ERROR_INVALID_PARAMETER` on Windows — the Windows signaler also maps ACCESS_DENIED for an exited process to it, `modules/windows.md`). Stop must be idempotent like `SIGSTOP`: `ProcessEnforcer::pause` re-sends it every pass to a ledger entry that looks not stopped — on Windows suspension is counted, so the signaler remembers its own (`bugs/windows-target-frozen-by-stacked-suspensions.md`) |
| `weto-sys` | `geo_probe.rs` | blocking HTTP probe over ureq; `ureq::get` builds an agent per call, so no connection pool between probes |
| `weto-sys` | `ip_check.rs` | `IpChecking` (`check(&[IpService])` — all active services in parallel, answers in list order; `fetch` — one raw request for the add-time test and `weto ipservice test`) and `HttpIpChecker`: an agent per request with **`redirects(0)`**, so a 3xx is a refusal and a secret header never follows `Location`; 5 s timeout (`REQUEST_TIMEOUT_SECONDS`) |
| `weto-sys` | `header_secrets.rs` | `HeaderSecretStore` over `SecretStoring`: one JSON record `{id: {header: value}}` in the file `ip-service-secrets` (0600, next to `token`). `load()` reads a broken record as empty (the guard keeps running, the header just is not sent); writes use `read()` with the error, so an unreadable record is never overwritten |
| `weto-sys` | `terminal_mode.rs` | `TerminalModeKeeping` / `TerminalModeKeeper`: `termios` of a target's tty captured before the pause, restored after `fg`; `path_of` finds the device by the kernel's `tty_nr` encoding; `NoTerminalModes` — portable no-op, the default off Linux |
| `weto-sys` | `terminal_return.rs` | `TerminalForegroundReturning` / `MultiplexerForegroundReturner`: ввод `fg` через tmux и GNU screen; проверки бинарника и каталога сокетов; потолок 2 с на команду; `NoForegroundReturn` — переносимая заглушка, умолчание вне Linux |
| `weto-sys` | `background.rs` | the background track: one thread per probe, so a pass never waits for a request |
| `weto-core` | `terminal.rs` | which ancestor is the terminal; bus name and object path from a desktop id |
| `weto-core` | `launcher.rs` | `.desktop` text: `DesktopCommand`, `name_from_desktop_entry`, wrapper stripping |
| `weto-sys` | `target_resolver.rs` | the same chain on disk: `Resolution`, `display_name_for`; `TargetResolving` / `LaunchTargetResolver` for the guard; `launch_paths_for` (the `PATH` file stored on add); `settings_target` — the one way to build a stored `Target`, shared by the settings window and `weto-cli` |
| `weto-sys` | `desktop_entries.rs` | the `.desktop` index over the XDG application directories |
| `weto-sys` | `terminal.rs` | raises it: `org.freedesktop.Application.Activate` over the session bus |
| `weto-sys` | `session_bus.rs` | one session-bus connection for the whole process, 3 s method ceiling |
| `weto-sys` | `notifications.rs` | notifications over D-Bus (texts from `weto_core::presentation`); the `default` action opens the status window |
| `weto-sys` | `secret_store.rs` | token file, mode `0600` |
| `weto-config` | `settings.rs`, `journal.rs`, `paths.rs` | TOML settings (`set_vpn_app` / `set_vpn_tunnel` clear each other, `add_target` with `TargetEntryError`, `validate_tunnel_name`), journal capped at `EPISODE_CAPACITY` (100) whole episodes and its per-episode view (`episodes`, `Episode`), XDG paths (`from_env_named(APP_DIR \| CLI_DIR)`, `status_file`, `run_lock_file`); Windows layout `from_windows_env` / `windows_under` |
| `weto-config` | `stopped.rs` | the stopped ledger: the obligation to send `SIGCONT`, atomic on disk |
| `weto-guard` | `controller.rs` | owns the reducer, the probe, verdict freshness and the pause bookkeeping; `new` (Linux only, `LaunchTargetResolver`) delegates to portable `with_target_resolution(…, resolver)`; tunnel status next to `vpn_app_status`, from the same pass's snapshot; `GuardSnapshot` also carries `outgoing`, `vpn_app`, `vpn_tunnel`, `probed_at` for `weto-cli`'s status file |
| `weto-guard` | (`controller.rs`, address check) | the same flow as `GuardController.performCheck` on macOS: `with_ip_checker(Box<dyn IpChecking>)` (`runtime::system_ip_checker(paths)` builds the real one), address check first, the full probe only for a new address / incomplete reading / no agreement; `mark_answered(revision, fingerprint)` is `answeredPath`. Same texts and the same journal rules; tests in `weto-guard/tests/ip_services.rs` |
| `weto-guard` | `enforcer.rs` | one `/proc` walk per pass: pause, resume, terminate, the ledger, terminal modes (`restore_terminal_modes`) |
| `weto-guard` | `runtime.rs` | the guard loop and its journal writers, shared by `weto-app` and `weto-cli`: `JournalWriter`, `CheckWriter`, `PauseEpisodes`/`StandingEpisode`, `system_controller` and `os_version` (both Linux only), `run_guard`/`spawn_guard` (with an `after_pass` hook), `tick_interval` — moved out of the GTK crate `weto-app/src/state.rs` unchanged |
| `weto-guard` | `shared_settings.rs` | `SharedSettings` (`edit` bumps the revision, `edit_untracked` does not) and `SettingsSource` — moved unchanged from `weto-app/src/state.rs`, because the Windows bridge holds the same object |
| `weto-guard` | `rules.rs` | `RuleCache`: target and VPN-app rules re-resolved on a target-list change or every `TARGET_RULE_REFRESH` (2 s), never narrowed |
| `weto-app` | `lifecycle.rs` | whether the process outlives its windows (`holds_application`) |
| `wetod` | `main.rs` | test harness: `--dump-network`, `--check`, `--watch` |

## Boundary invariant

`weto-core` may depend only on `serde`, `serde_json` and `thiserror`.
`scripts/tests/core-boundary-contract.sh` fails the build if tokio, zbus, reqwest,
netlink, procfs, gtk4 or rustix ever appear in its dependency graph. Same invariant as
`WetoCore` on macOS, and for the same reason: it keeps the bulk of the tests synchronous
and mock-free.

## Shared with Windows

The five shared crates build for Windows; everything that talks to Linux is under
`cfg(target_os = "linux")`, and so are the `rustix`, `libc` and `zbus` dependencies of `weto-sys`.

- **Portable:** every boundary trait, `geo_probe`, `ip_check`, `header_secrets` (over the shared
  `SecretStoring`; Windows supplies the Credential Manager one), `background`, `KernelRouteProbe`,
  `KernelNetworkReader::with_sources`, `target_resolver` (Linux semantics, but it compiles;
  `locate_with_launch_paths` checks `Path::is_absolute`, not a leading `/`), `NoTerminalModes`,
  `NoForegroundReturn`; in `weto-update` — checker (`with_asset_suffix` for the Windows
  `-<arch>-windows-setup.exe`), policy, scheduler, `updates` (`Updates`, `Progress`,
  `UpdateInstalling`, footer hints), `installer::download`, `ALLOWED_HOSTS` / `is_trusted_url`, and
  the release signature (`signature`: `verified_checksum`, `linux_archive_name`, `windows_setup_name`;
  `installer::signed_checksum` / `verify_downloaded` / `names_the_asset`) — the Windows installer
  uses the same functions; in `weto-config` — `Paths::from_windows_env`.
- **Linux only:** `ProcRegistry`, `ProcessSignaler`, `FileSecretStore`, `NetlinkEventSource`,
  `DesktopNotifier`, `session_bus`, `DesktopTerminalActivator`, `TerminalModeKeeper`,
  `MultiplexerForegroundReturner`, `KernelInterfaces`, `KernelNetworkReader::new`/`with_probe`;
  `GuardController::new`, `runtime::system_controller`, `os_version`; `weto-update`'s `layout`,
  `rollback` and `Installer` (tar.zst + `current` symlink) with its `UpdateInstalling` impl. Linux-only integration tests carry
  `#![cfg(target_os = "linux")]`.
- **A path with the version in a directory matches the neighbouring version** (`path_text::
  same_program_across_versions`, called by `process::matches_paths` for `Binary` and `Script`).
  Re-resolution (`RuleCache`) follows only a stable entry — a symlink or a `.desktop`/`.lnk`; an entry
  that *is* the versioned path (Store `WindowsApps\Claude_6.28899.6.0_x64__…\app\Claude.exe`,
  Squirrel `app-1.0.9`, nvm `v20.11.0`) vanishes with the update, and the new session used to stay
  unguarded while the VPN app on such a path read as closed. A segment matches when only its first
  run of ≥2 dot-separated numbers differs and the text around it (Store: package, arch, publisher)
  is the same; the file name must be equal, single numbers are not versions (`Python311`, snap
  revisions). No disk access — `WindowsApps` cannot be listed by a standard user. The settings
  window still describes the stale entry as «не найдено», which is true of the file.
  [bugs/target-named-by-its-version-directory](../bugs/target-named-by-its-version-directory.md).
- **No default target resolver off Linux, on purpose:** a guard without real resolution would
  match no target and still look working, so the caller must pass one to
  `GuardController::with_target_resolution`. The terminal-mode keeper and the `fg` returner do
  get defaults by `cfg` — the no-ops, since Windows has no job control.
- **Two `cfg!(windows)` forks inside the shared crates.** A bare `Binary` name also matches by
  program name (`path_text::names_program` in `process::matches_paths`: `Claude` ↔ `…\claude.exe`,
  case-insensitive) — never on Linux, where the native claude's last path segment is a version
  and bare names go through `PATH`. The journal export names its platform (`export.rs`,
  `platform_name`). `app.version` of the export is `WETO_VERSION` baked by `build.sh` on both
  platforms (the crate itself is `0.0.0`, which every export used to report); so is
  `diagnostics.appVersion` of every journal record (`weto-guard/src/controller.rs`).
- Windows adapters implement the same traits in `windows/crates/weto-sys-windows`, the app state
  and C ABI live in `weto-ffi` — `modules/windows.md`. `weto-sys::autostart` (XDG) is Linux only;
  Windows has its own Run-key adapter.

Windows paths (`Paths::windows_under`): settings `%APPDATA%\weto\config.toml` (roaming);
journals, checks and the stopped ledger in `%LOCALAPPDATA%\weto` — pids and paths are per machine
and must not roam; cache `%LOCALAPPDATA%\weto\cache`; install `%LOCALAPPDATA%\Programs\weto`,
launcher `Weto.exe`. Without the variables (service accounts) the root falls back to the temp dir.

How it is checked — `runbooks/tests.md`, section 4b.

## Why the route is probed, not read

`wg-quick` installs the default route into table 51820 behind an `ip rule`, leaving the
old Ethernet default in the main table. Reading `/proc/net/route` therefore reports the
wrong interface and the guard would kill targets while the VPN is perfectly healthy.
`KernelRouteProbe` instead opens a UDP socket, `connect`s to a public address (no packet
is sent) and reads back the local address the kernel picked, then maps it to an interface.
Verified against `ip route get` in `policy-routing-contract.sh`.

## The UI is a port, not a redesign

Both windows mirror their macOS counterparts element for element, with the same texts word for
word — the app is «Weto» in window titles, dialogs, notifications, the tray tooltip and `Name=` of
both desktop entries. The table is the whole list of what the Linux side differs in; a difference
missing from it is a bug, not a platform trait.

| macOS | Linux | Why |
|---|---|---|
| popup anchored to the menu bar icon | ordinary window «Weto», fixed size | SNI reports no coordinates; Wayland forbids self-positioning |
| hidden title bar: three system circles, no title | the system GTK header bar with a title («Weto», «Weto — настройки», «Обновление Weto»); `.weto-panel` inside it is fill and padding only, no frame of its own | owner decision, 2026-10-06 |
| settings window 500 × 640, not resizable | resizable, floor 500 × 480; the content column stays 500 wide | a tiling compositor hands the window its whole cell whatever `resizable(false)` says — see "The settings window holds its own width" |
| SF Symbols | symbolic icons of the icon theme (`security-high-symbolic`, `view-refresh-symbolic`, `emblem-system-symbolic`, `user-trash-symbolic`, `dialog-question-symbolic`, …) | SF Symbols exist on macOS only; colour comes from our CSS, the shape from Adwaita/Breeze |
| SF Pro | `font-family: sans-serif` — whatever the system resolves; sizes, weights and `tnum` still come from the tokens | SF ships with macOS only |
| target hint mentions bundles | hint mentions command and path only | `appBundle` does not exist here |
| `NSAlert` for destructive confirmations | `Gtk.AlertDialog`; in close/uninstall confirmations Enter presses nothing (no default button) and Esc presses the safe button, as on macOS | each platform asks its own dialog |
| — | tray context menu: «Проверить сейчас», «Настройки», «Выход»; «Выход» asks the same «Закрыть Weto?» as «Закрыть приложение» (`settings_window::ask_to_close`) | SNI needs a menu; on macOS that dialog is the only way out, so a menu item must not bypass it |
| country flag and status dot in the menu bar | the app's grid glyph tinted with the status colour, the phase title in the tooltip; no country | flags ship with the macOS bundle only |
| target picker: `NSOpenPanel` in `/Applications` | «Выбрать…» opens `Gtk.FileDialog` in the first XDG applications directory; a `.desktop` entry stands in for a bundle | the platform's own picker and its own notion of an app |
| VPN app: «не выбрано» + «Выбрать…» with a file panel; chosen → name over description and a trash «Снять выбор» | the same two states, but the unchosen one is «не выбрано», a «Команда или путь» field and «Выбрать» | deliberate (2026-10-06): the client is named the way a target is typed, by command or path |
| pill icon: app, brand or Terminal.app icon | `Icon=` of the target's `.desktop` entry (theme name or absolute file), else `utilities-terminal-symbolic`; the `terminal` label on every target not added through a `.desktop` entry (`presentation::is_command_line_target`) | no bundles: whether a target is an app is known only from what the user picked |
| `fg` is typed through tmux or AppleScript (Terminal.app, iTerm2) | через tmux и GNU screen, AppleScript нет | GNU screen 4.09 на Linux забирает терминал, как tmux; системный screen 4.00.03 на macOS ведёт себя как голый терминал. В голом терминале цель остаётся впереди сама |
| a failed press raises any terminal | окно поднимается только у эмулятора на сессионной шине, подсказка под строкой одна на всех | raising a window means asking the application itself (`org.freedesktop.Application.Activate`); an emulator that owns no bus name — xterm, alacritty, kitty, foot, xfce4-terminal, mate-terminal, terminator — cannot be asked, and nothing short of `wmctrl`/`xdotool` would change that. See "Raising the terminal" below |
| tapping the notification always opens the popup | tapping opens the status window when the notification server announces `actions` | the capability is the server's, not ours (`GetCapabilities`); without it the notification is still delivered, just not clickable |
| — | a second dialog asks for the program file when the picked entry launches through Steam or flatpak | a `.app` always *is* the program; a `.desktop` entry need not name one at all, and guessing would guard the launcher — see the `appBundle` row under "Contracts that differ from macOS" |
| «Автозапуск указывает на другую копию…» in Maintenance | no such line | the autostart entry always names the one launcher path, `~/.local/bin/weto` (`Paths::launcher`), so there is no other copy to point at |
| update window as `UpdateDialogView` | the same window minus the daemon texts and the «release has no package» case, plus three behaviour differences | listed under "Self-update" |

The settings window is the same seven cards in the same order (`Цели`, `Сеть и гео`,
`Сервисы адреса`, `Чёрный список`, `Белый список`, `Внешний вид`, `Обслуживание`) plus the same
footer (github link,
version, update tile); the «Журнал» tab shows the latest 20 episodes (one row per `episode_id`,
`weto_config::journal::episodes`) with «Показаны последние 20 из N
— выгрузите журнал целиком» when there are more. The status window, top to bottom:

1. shield, title, «Проверить сейчас» (a spinner in its place while a probe flies), settings;
2. the three explanation lines — what weto did, why, what next — hidden in `Disabled` and
   `Protected` (`presentation::should_explain`);
3. the geo readout, selectable — built with the address check in hand (`presentation::status_lines`):
   `IP`, who named it (and who was silent), the two countries, `Проверено`; on a disagreement one
   line per address, the later ones with an **empty key** (`data_row` renders no key and no «:» for
   it); a probe report older than the address check is not read as an answer to it;
4. the red permission-failure line while the kernel refuses a signal to a target — «Не удалось
   приостановить/возобновить/завершить процессы [pid] — недостаточно прав»
   (`GuardSnapshot::permission_failure`), gone once the targets run again;
5. the update banner, worded by the install phase (`UpdateStrings::banner_progress`: «Проверка
   релиза…», «Загрузка X… N %», «Установка…», the failure in the Warning tone, otherwise
   «Доступно обновление X» with «Подробнее»; a spinner replaces the button while in flight);
6. a divider and the live targets: one single-line pill each — name ellipsised in the middle,
   `terminal` label, the pause badge with its countdown under a pause or the «в фоне» label after it,
   `+N`; after the pill «Вернуть в терминал» at the row's height, under it the «Не удалось вернуть
   автоматически…» hint; with nothing running, the idle line in the shield
   colour; with no targets configured, neither the divider nor the list.

**There is no guard on/off switch, and that is deliberate.** `is_enabled` exists in the
settings model on both platforms and is exposed by neither. The same goes for a
"notify on kill" switch: macOS has no such setting, so notifications always fire.

## Raising the terminal

Окно терминала поднимается в одном случае: нажатие «Вернуть в терминал» не вернуло цель
(`GuardController::take_failed_returns` → `AppState::raise_terminals_of_failed_returns`). Своей кнопки
у этого действия больше нет, а на паузе нет ни кнопки, ни подсказки. Сам ввод `fg` описан в "How a
pause plays out here". What differs from macOS is the mechanism:
macOS activates an `NSRunningApplication`, here the application is asked over the session bus.

Two facts are collected about every ancestor of the standing target, and neither is enough
alone:

- the `.desktop` entry (`weto-sys/desktop_entries.rs`, XDG order: `$XDG_DATA_HOME`, then
  `$XDG_DATA_DIRS`) says **who this ancestor is** — every emulator declares
  `Categories=…TerminalEmulator…`, and that is what tells the terminal apart from the rest
  of the ancestry;
- the session bus says **whether it can be raised**: the well-known names owned by that pid
  (`ListNames` + `GetConnectionUnixProcessID`), kept only when the object behind the name
  really exports `org.freedesktop.Application` (`Introspect`).

`weto_core::terminal::choose` then picks, nearest ancestor first: a declared terminal that can
be raised, else any ancestor that can be raised, else a declared terminal that cannot. Nearest,
not topmost — the macOS rule ("topmost process owning a bundle") does not translate, because
above the terminal there is always `systemd --user`, which owns a bus name of its own.

Rule two exists for GNOME Terminal, the default on Ubuntu: its entry declares
`Exec=gnome-terminal` while the shell actually sits under `/usr/libexec/gnome-terminal-server`,
so it is not in the index by executable at all — but it owns `org.gnome.Terminal` and exports
the application interface like every GApplication. `DBusActivatable=true` is deliberately *not*
the test: that flag is about the bus being allowed to **start** the app, and gnome-terminal does
not set it, while the running server answers `Activate` perfectly well.

What the mechanism covers, from the desktop files as shipped by Debian trixie: GNOME Terminal
(`org.gnome.Terminal`, owned by the server), GNOME Console (`org.gnome.Console.desktop`,
`DBusActivatable=true`), Tilix (`com.gexperts.Tilix.desktop`, `DBusActivatable=true`) and, by the
same rule, KDE's Konsole, which registers `org.kde.konsole-<pid>` (the `-<pid>` tail is stripped
when the object path is derived — the KDE convention). What it cannot cover: xterm, alacritty,
kitty, foot, xfce4-terminal, mate-terminal, terminator — they never appear on the session bus,
so there is no one to ask. Окно такой цели не поднимется, а подсказка «Не удалось вернуть автоматически.
В терминале введите fg» останется: она окна не обещает.

The answer costs a `/proc` pass plus one `ListNames` and a `GetConnectionUnixProcessID` per name,
поэтому спрашивается только после неудачного нажатия и своим потоком: такт охраны его не ждёт.
Every bus call is capped at 3 s (`session_bus::METHOD_TIMEOUT`) instead of zbus's 25 s default,
and `Activate` itself is sent from a detached thread, so a hung emulator
cannot freeze the window.

Notifications moved to the same bus for the same reason: `notify-send` cannot report a click,
and clicking is what opens the popup on macOS. weto sends `Notify` with the `default` action when
the server announces `actions`, remembers the ids of its own notifications and opens the status
window on `ActionInvoked`. No session bus at all means no notifications — same contract as before,
when the missing tool meant the same thing.

## Contracts that differ from macOS

Everything the policy decides is shared. What the system dictates is not:

- **The VPN is a chosen application, same as on macOS.** Interface names (`wg0`, `tun0`) meant
  nothing to the user and changed between runs; sysfs reading and the tunnel qualification
  (`DEVTYPE`, `tun_flags`, ARPHRD) went away with the picker. What survived is the route probe —
  it answers whether traffic flows, which is the only thing the verdict needs.
- **A VPN without a process cannot be chosen in the window.** `wg-quick` brings an interface up
  and exits; there is nothing to watch. In the GUI such a setup leaves the choice empty and geo
  alone decides. The terminal version (`weto vpn set wg0`) can name the interface instead —
  `Settings.vpn_tunnel`, mutually exclusive with `vpn_app`; the window never shows it because the
  CLI keeps its own config (`~/.config/weto-cli/config.toml`, from root `/etc/weto/config.toml`).
  [decisions/vpn-tunnel-in-terminal-version](../decisions/vpn-tunnel-in-terminal-version.md).
- **Network events come from a netlink subscription**, the replacement for
  `NWPathMonitor`: single-digit milliseconds instead of waiting out a five-second tick.
  Locked down by `netlink-events-contract.sh`.
- **The poll stays** (1 s while safe, 250 ms while unsafe). Catching launches through the netlink
  connector needs `CAP_NET_ADMIN`, and the whole installation is designed to be unprivileged.
- **The kernel solves the plumbing of two macOS traps, not the traps themselves.**
  `readlink /proc/<pid>/exe` returns an already-resolved path, so the `nano`→`pico` symlink never
  appears; argv arrives as a ready-made array in `cmdline`, so no `KERN_PROCARGS2` parsing is
  needed. The script trap stays: for a shebang file (`qwen` from npm → `cli.js` with
  `#!/usr/bin/env node`) `exe` is `/usr/bin/node`, so the target must be a `Script` matched by
  argv, exactly as on macOS. The kind comes from the file: `target_resolver::locate_target_with_kind`
  reads at most four bytes of the canonical file — `#!` → `Script`, ELF magic → `Binary`, any
  other readable content → `Script` (the kernel executes only ELF directly; everything else, a
  shebang script or a binfmt_misc format, runs under an interpreter whose path is `exe`). An
  unreadable file or one shorter than the ELF magic gives **no answer** (`kind_of_file` → `None`,
  `locate` → `None`): that is a package reinstall caught mid-write, and guessing `Binary` there
  flipped a live script's kind for one refresh. The settings window stores that kind on add
  (`target_kind_for`, `Binary` when there is no answer), and `RuleCache` re-derives it with the
  fresh path on every refresh, so a config saved before the fix (everything was `Binary`) heals by
  itself. `Script` matching looks at **the script position only**: the process must be an
  interpreter (`exe` or `argv[0]` basename, version suffix stripped, in
  `weto_core::process::INTERPRETER_NAMES` or `pause_plan::SHELL_NAMES`), and the script is its
  first argument after `argv[0]` that does not start with `-` (`node /p`, `node --inspect /p`,
  `/usr/bin/node --harmony /p` from shebang options, `python3 -u /p`). Any-element matching took
  `vim /p/qwen`, `less /p/qwen` and `code /p/qwen` with their trees, and an old config storing
  `/usr/bin/node` as a script path caught every `#!/usr/bin/node` script through `argv[0]`. The
  price is the same as with `SHELL_NAMES`: a script under an unknown interpreter is not matched.
  The script must also be an **absolute** path: the window stores the typed bare name (`qwen`)
  among `launch_paths`; that filter sits in `matches_rule` because rules are assembled in two
  places (`Target::rule`, `RuleCache` memory). `RuleCache` additionally drops ELF files from the
  script paths it builds (`TargetResolving::kind_of`): an interpreter stored by an old config is
  never a script, and `python3 /usr/bin/node` must not match.
  [bugs/linux-script-targets-matched-as-binary](../bugs/linux-script-targets-matched-as-binary.md).
- **Rules are re-resolved by the guard, not once by the settings window** — the macOS rule cache
  (`ProcessEnforcer.rules()`), ported as `weto_guard::rules::RuleCache`. The resolved path of a
  versioned tool (`~/.local/share/claude/versions/2.1.228`) changes with every update; a rule
  copied from `config.toml` on every pass silently stopped matching the new session, and a
  self-updated VPN client read as closed → `Kill(VpnAppNotRunning)` every pass. The cache asks
  `TargetResolving` (real: `LaunchTargetResolver` = `locate_target_with_kind`, path plus kind;
  bare names go through the process's own `PATH`, which the desktop session provides) when the
  `targets` / `vpn_app` value
  changed or `TARGET_RULE_REFRESH` (2 s, = `Constants.targetRuleRefreshSeconds`) elapsed on the
  guard clock — never per 250 ms pass, and it never walks `/proc`, so the pass keeps its single
  walk. Re-resolution never narrows the guard: the new rule is the fresh path plus every launch
  path seen before (seeded from the stored `path`/`launch_paths`), a failed resolution (the file
  is mid-replacement or empty, `NeedsPath`) keeps the last known rule, and memory of removed
  entries is dropped. A **kind change keeps the previous kind**: a tool that moved npm ↔ native
  leaves sessions on the old form, so paths seen under the previous kind stay in
  `TargetRule::other_kind_paths` and match by that kind's rules (`matches_rule` checks both
  lists). Only an *observed* kind counts as previous: the kind stored in `config.toml` is
  reinterpreted in the fresh one, and an unresolved entry is not remembered at all — otherwise an
  old config with `/usr/bin/node` as a `Binary` would catch every Node process. The entry is
  tried first, then the absolute stored launch paths: on add the settings window stores the
  `PATH` file a bare name was found at (`~/.local/bin/claude`, unresolved — the symlink survives
  updates), so a guard whose `PATH` lacks it still finds the target. The chain is one function,
  `target_resolver::locate_with_launch_paths`, shared with the settings window's target
  description, so a target the guard finds is never described as «не найдено». All
  five controller call sites (`run`, `recover_stopped`, `resume_from_ledger`, `apply_probe`,
  `vpn_app_status`) read the cache; `Settings::target_rules()` stays only as the seed and for
  tests. The registry strips the kernel's ` (deleted)` suffix from `exe`, so a session on a
  version the update has removed still matches its remembered path; the stopped ledger strips it
  on read too (`weto_core::process::without_deleted_suffix`), because a ledger written before the
  registry did would otherwise never match its `(pid, path)` pair and stay frozen. Pinned by
  `weto-guard/tests/rules.rs`. [bugs/linux-rules-resolved-once](../bugs/linux-rules-resolved-once.md).
- **`appBundle` targets do not exist here.** A `.desktop` entry points at a file — an ordinary
  binary or a script handed to an interpreter — and the file decides the kind, as above; getting
  from the entry to that file is a chain, not a field.
  `weto_core::launcher::command_from_desktop_entry` walks the `Exec` line and answers with a
  `DesktopCommand`: wrappers are dropped (a leading `env` with its assignments, one level
  of `sh -c "…"` — taking the first word would have guarded `/usr/bin/env` or `/bin/sh`, i.e. half
  the machine), and `steam` / `flatpak` come back as `Indirect { launcher }` because they start the
  program themselves and the entry does not say what the process will be. Guessing there would
  have made `/usr/bin/steam` the target, so a VPN drop closed every game at once.
  An interpreter followed by a script file (`node /opt/app/cli.js`, `python3.12 /opt/app/app.py`,
  `deno run --allow-net /opt/app/main.ts`, and a shell given a file: `bash /opt/app/start.sh`)
  comes back as `Script(path)`: the target is the file, and the resolver marks it `Script` even
  without a shebang — otherwise `/usr/bin/node` would have been the target and a VPN drop would
  have killed every Node process. Only long flags and deno/bun's `run` are skipped; a short flag
  (`-m`, `-e`, `-jar`) or a non-absolute script stops the parse, and an interpreter then answers
  `Indirect { launcher }` (→ `NeedsPath`), while a shell without a file stays a target as before
  (`/bin/sh --login`).
  `target_resolver::resolve_launch_entry` carries that verdict to disk as a `Resolution`:
  `NeedsPath { launcher }` is the honest answer, and the settings window asks the user for the
  program file with a second dialog (`ask_for_program_path`). `resolve_launch_target` stays as the
  string façade for callers that only want a path — a foreign launcher looks the same there as a
  target that is not installed: the entry is kept as typed.
- **A target's name comes from the entry's `Name=`, not from the last path segment.**
  `name_from_desktop_entry` prefers `Name[<locale>]` (locale being the first two letters of
  `LC_MESSAGES`/`LANG` — `ru_RU.UTF-8` matches no key as-is) and reads the `[Desktop Entry]`
  section only, so a `[Desktop Action …]` cannot sign the target «Новое окно». Tools living in a
  versioned directory made the old rule produce «2.1.241» instead of «Claude», and the journal then
  could not say what had been closed. The name the user picked survives the second dialog too: when
  the file comes from `ask_for_program_path`, `add_target_named` keeps the entry's name.
- **The app outlives its windows when, and only when, the tray icon came up.** GApplication quits
  once the last window closes, so the window's close button silently dropped the guard: the icon
  disappeared, the targets were left unwatched and the user had merely closed a window. `main.rs`
  therefore takes `app.hold()` when `tray::install` reports success (`lifecycle::holds_application`),
  and the hold guard is kept in a thread-local — dropped on the spot it would hold nothing. Without
  a tray (vanilla GNOME) the old behaviour stays, because a held windowless app could only be closed
  with `kill`. The exit funnel is untouched: the tray's «Выход» and «Закрыть приложение» both ask
  «Закрыть Weto?» (`settings_window::ask_to_close`) and only then quit, through `connect_shutdown`.
  The cost of holding is that per-window timers now have to end with their window — `status_window.rs` breaks its 500 ms refresh on
  `connect_destroy`, or every reopen would leave another one running.
- **The settings window holds its own width.** A tiling compositor hands the window the whole cell
  and ignores `default_width`, so card rows (label, `spacer()` with `hexpand`, control) spread to
  its edges. `ui::content_column` wraps the panel at `WINDOW_WIDTH`, centred, with an explicit
  `hexpand(false)` — GTK4 derives a container's expand flag from its children, and one `spacer()`
  deep inside would stretch the column again. The window itself only keeps a floor
  (`MIN_WINDOW_HEIGHT`, 480), below which the segments and the first card start to clip.
- **CSS variables are not used:** `var()` arrived in GTK 4.16 and the project floor is 4.14
  (Ubuntu 24.04 LTS), where such rules are silently dropped. Values are substituted by the
  generator instead — one stylesheet per theme, and `css.rs` fails if a `var(--` survives.
- **The stock theme paints buttons with a gradient.** Breeze and Adwaita put a
  `background-image` on top of our `background-color`, so without an explicit
  `background-image: none` the button stays light and light text on it disappears. The reset
  is mandatory on every control we fill; `css.rs` fails the build if one is missing.
- **`min-height` in GTK is the content box, and the border adds to it.** Every pill, the
  entry and the dropdown therefore declare `min-height: calc({{controlHeight}} - 2px)` plus
  a 1px border — transparent on the primary and destructive kinds, coloured on the muted one.
  Without that transparent border the primary button was 2px shorter than the muted one
  standing next to it, and the update window's action row visibly tilted. `controls.rs`
  measures live widgets rather than reading the CSS: the height is a sum of three
  declarations and an error in any of them only shows in the total.
- **A row of buttons is `homogeneous`, not three `hexpand` children.** `hexpand` splits only
  the leftover space, and the natural width of the labels differs, so the buttons came out
  different sizes. `ui::action_row()` owns both that and the vertical centring; a GTK button
  fills the row height by default and needs `valign: Center` to stay a pill.
- **The geo readout refreshes on every network change**, not only when the verdict needs the
  network — same contract as `WetoShared`. The geo schedule (5 s) and a fingerprint change are what
  send a request; the stale report is dropped first. The fingerprint is `verdict_fingerprint()` —
  the traffic carrier and its local address, never the interface list: a second tunnel appearing or
  vanishing beside the working one must not cost the user their targets.
- **No connection pool between geo probes — here by construction.** `ureq::get` in ureq 2.x
  builds a fresh `Agent` per call, so the dead pooled connection that cost macOS minutes of
  timeouts under a fake-IP tunnel cannot happen; `weto-sys/tests/geo_probe.rs::
  a_silent_pooled_connection_is_not_reused_by_the_next_request` pins it against a future shared
  `Agent`. [bugs/stale-pooled-connection-under-fake-ip-tunnel](../bugs/stale-pooled-connection-under-fake-ip-tunnel.md).
- **`tty_nr` is in the kernel's encoding, not glibc's.** `terminal_mode::kernel_device_numbers`
  decodes `new_encode_dev` (minor above 255 lives in the upper bits) before matching `st_rdev`
  of `/dev/pts/*`, then `/dev/tty*`; comparing the raw numbers misses every pty with a large minor.
- **The address check is identical to macOS** (agreement rule, disagreement pause with the ipinfo group,
  replacement of the «Адрес сменился» reason, `answered` mark, trigger `addressChanged`, https only,
  no redirects, the fixtures `guard-transitions.json` v5 and `journal-export.json` v8 / schemaVersion 5):
  [decisions/ip-address-services](../decisions/ip-address-services.md).
- **The confirmation cache, the cooldown and the reference-address fallback are identical to
  macOS** (they now belong to the *full* probe, which runs rarely), down to the 60 s / 15 min ceilings and the 300 s `CONFIRMATION_COOLDOWN`: the freeipapi
  quota counts per exit address and is shared with everyone else on that node, so its 429 must
  neither kill targets nor be spent again right away. The two confirmers are substitutes here too,
  and `GeoServiceTrace::COOLING_DOWN` is the same text as on macOS.
- **The address services card is a port, with two Linux-only mechanics.** `weto-app/src/ip_services_card.rs`
  repeats `IPServicesCard` (list with switch and trash, «Согласие», «URL + Проверить», «Поле JSON»,
  headers with a lock toggle, raw answer, verdict, «Сохранить» only after an acceptable check);
  the form expands inside the card (variant A of the mock-up). The request is blocking (`ureq`),
  so the add-time test runs on the GIO pool and the answer returns to the main loop — the window
  does not freeze for the 5 s timeout. Handlers hold the card weakly (its widgets hold the handlers);
  the one strong reference is the window tick. List invariants live in `Settings`
  (`add_ip_service`, `set_ip_service_enabled`, `remove_ip_service`, `normalize_ip_services` on load,
  `active_ip_services` falls back to the built-in when a hand-edited file has none active); the card
  only calls them. Secret values go to `HeaderSecretStore` and never into `config.toml`.
  Components added to `weto-ui` for it: `response_block(body, highlight)` (Pango markup, colours
  taken from two invisible probe labels so they stay in the CSS, 120 px then scroll; the body is
  escaped — it comes from a foreign server), `note(text, NoteTone::{Ok,Warn,Bad})`,
  `warn_data_value`, `text_link_button`, `icon_toggle` (a `ToggleButton` styled as `icon_button`),
  `icon_button_gap` (an invisible spacer of exactly an `icon_button`'s width, so rows without a
  trash button stay on the same verticals) and an empty key in `data_row`.
- **Both geo lists share one builder and one storage path.** `geo_list_card(state, kind, title)` is
  called twice, and `Settings::entries/add_entry/remove_entry` take a `GeoListKind`; the
  `…_blocked_entry` / `…_allowed_entry` functions only delegate. Same shape as macOS, and for the
  same reason — a second copy of the parse-and-dedupe algorithm would drift silently.
  `allowed_countries` / `allowed_ip_ranges` are `serde(default)`, so a config written before the
  whitelist existed loads as an empty one.
- **The pause ceiling is saved past the revision.** `Settings.pause_ceiling_seconds` in
  `config.toml` (a config without the key loads as 60; an unknown number reads as one minute via
  `Settings::pause_ceiling()`, not at load time). the «Таймаут» row of `network_card` saves it with
  `SharedSettings::edit_untracked`, which does not bump `revision`: the revision invalidates the
  verdict, so a ceiling change would have sent the guard into «Проверка» with a probe — the macOS
  counterpart is the separate `onPauseCeilingChange` bus. There is no subscriber here:
  `GuardController::feed` sets the machine's ceiling from the settings before every input, so a
  change reaches the current pause on the next tick, and `pause_deadline` in the snapshot is
  `paused_since + machine.pause_ceiling()` — screen and threshold share one source.
- **The journal keeps one record per killed process and one `episode_id` per pass**, same
  contract as `WetoShared`. `KillReporting` carries a `KillContext` — reason, geo readout,
  diagnostics — instead of a bare `&str`. `Journal::refine_episode` rewrites every record of the
  episode; `refine_basis` rewrites only the records of one `MatchBasis`. A record's `id` is
  `{episode}-{n}` and `n` keeps counting across the passes of one episode (`StandingEpisode` in
  `weto-guard/src/runtime.rs`): a pause lasts, and a target that joins it on a second pass — born under the pause,
  or resumed and stopped again — would otherwise repeat `{episode}-0`. macOS gives every record
  a UUID, and `id` is part of the shared export format.
- **Everything weto sends `SIGSTOP` is explainable from the journal alone.** `KillReporting::paused`
  takes the targets, their descendants and the shell dragged along for the terminal
  (`MatchBasis::Shell`, named after the target it stood for); `recovered` opens its own episode for
  processes found standing at start-up, dated when they stopped rather than when weto noticed;
  `pause_resolved` appends the outcome to both. One episode per standing, no second record for the
  same pid, and a shell released while its target is killed gets «продолжен …» instead of
  «завершено» — it is alive. Outcomes are per process: `pause_resolved(outcome, shell_outcome,
  exceptions, context)` writes the common outcome to the episode, then each `OutcomeException`
  (`controller.rs`: `pids` + `text`, port of macOS `EpisodeException`) through
  `Journal::refine_pids` (renamed from `refine_released`; it also writes the released-target
  outcome), skipping released pids. A settled resume where some pids stopped again or refused is
  «возобновлено …» for the rest and `not_resumed_text(refused)` for them; shutdown builds its pair
  with `shutdown_exceptions`. Texts are about one process, name no pid, and match macOS verbatim;
  the window joins distinct outcomes into «Итог: a; b».
- **Capacity is counted in episodes.** `Journal::append` keeps the latest `EPISODE_CAPACITY` (100)
  episodes whole, ordered by each episode's freshest record (so a record joining a running
  episode takes no new slot), and never cuts one. The former `CAPACITY = 100` records let one
  pause over ~170 processes evict all history and survive as a stub; the file is large on purpose
  (the window is the short version). Same number as macOS `Constants.eventLogEpisodeCapacity`.
- **Stored per process, shown per episode** — port of macOS `JournalEpisode`:
  `weto_config::journal::episodes` → `Episode` feeds `journal_page` / `weto_ui::components::journal_row`
  and `weto journal`. Title — distinct target names joined by «, »; summary and readout from the
  earliest record; «Итог:» — distinct outcomes of non-shell records joined by «; » (the shell's own
  only when there is nothing else); the readout adds «процессов: N» for N > 1 and never a pid;
  with `diagnostics.verdict_origin == "established"` and a known IP it reads «последний
  подтверждённый выход: <ip>, <country>» instead of «IP · ipinfo · <confirmer>» (a pause on silent
  services carries the previous verdict, see `weto-core.md` → `JournalEpisode`).
  The row sits where the episode last wrote, so a process stopped later in a running pause moves
  its episode up. `MatchBasis::detail_text` is gone; pids live in the export only. The reason "not verified yet" no longer exists as a journal entry:
  «Проверка» does not touch targets, so a kill is explained by its real cause from the first record.
- **Terminating uses `SIGKILL`, not `SIGTERM`.** A stopped process runs no handler, so `SIGTERM`
  would queue until something resumed it and the target would stay alive and frozen. The canon
  names `SIGKILL` for both platforms, so the boundary does not offer a soft signal at all:
  `ProcessSignal` is `Kill` / `Stop` / `Resume`, and a `Terminate` variant nothing sent was
  removed rather than left as an invitation.
- The episode ledger lives in `weto_core::episode::EpisodeLedger`, not in the app layer:
  the rule is identical on both platforms, and the app crate is all but untestable — a mistake in
  it showed up only on a live machine, as "launch blocked" records for a process killed for the
  first time. What little of it can be tested is tested in place: per-record journal ids in
  `weto-guard/src/runtime.rs` (moved there with the writers), the exit funnel in `weto-app` `main.rs`.
  `episode_finished` fires on **every** transition to safe, not just for an episode
  that began before the verdict: that call is where the ledger is reset.
- Dedup is by the pair **reason + pid**. It used to be by reason alone, which never let a target
  launched mid-episode into the journal at all: the user saw a kill the journal did not remember,
  and no notification either.
- Records carry ip and countries now. They used to be `None` always — not a storage gap but a
  wiring one: the reporter was never handed the readout.
- **One journal, not two.** `AppState` and `JournalWriter` each held their own `Mutex<Journal>`
  loaded from the same file and never synced: new kills never appeared in the settings window, and
  "clear journal" wiped only the displayed copy, after which the next write restored everything.
  Both now share one `Arc<Mutex<Journal>>`.
- **Timestamps serialise as ISO 8601 strings** (`weto_core::timestamp`). `SystemTime` defaults to
  a `{secs_since_epoch, nanos}` object, and macOS writes strings; the export is read by a human or
  an agent, so one format is mandatory. Field names with acronyms (`episodeID`, `parentPID`,
  `allowedIPRanges`, `hasIPInfoToken`) are renamed explicitly — serde's camelCase would give
  `episodeId`, and the file would need two parsers.

## Self-update

Checked at start-up and hourly, installed by the same process into the home directory.
The decision comes from the same pure function as on macOS and is checked by the shared
fixtures. A silent outcome hides both the window and the banner; auto-install runs without
a dialog; the restart is an `exec` over itself, by which point the launch symlink already
points at the new version.

- **The mechanism is shared with Windows.** `Updates`, `Progress` and the footer hints
  (`footer_hint`, `footer_shows_update`) live in `weto_update::updates`, behind the trait
  `UpdateInstalling` (`install(version, url)`, `progress()`); moved there from `weto-app`
  without behaviour changes. Linux plugs in `Installer`, Windows — `SetupInstaller`
  (`modules/windows.md`, "Self-update"). `weto-app/src/update.rs` keeps only the GTK glue:
  thread-local registration, `linux_updates`, `guard_the_launch` (rollback marker), `restart`,
  `present_requested`, repository constants and `current_version` (`WETO_VERSION`).

- **Rollback is built in:** a start attempt is marked before any window is created and
  cleared after five seconds of life. Two failures in a row mean the version does not
  start, and the app returns to the previous one by itself. macOS needs no such safety net —
  there the system installer validates the package.
- **A manual check ignores skip and deferral** — the only and sufficient way to bring back
  a skipped version, which is why there is no "unskip" button.
- **Every request is bounded.** The release check has an overall timeout of 30 s
  (`checker::CHECK_TIMEOUT`, ureq agent `timeout`): without it a channel that accepted the
  connection and went silent kept the footer tile «Проверка…» and insensitive until restart,
  since `check_now` refuses to start a second check while one is running. The archive download
  is bounded per connection (30 s) and per silence between reads (60 s), not in total — a total
  would cut an honest download on a slow link.
- **The update window is a port of `UpdateDialogView`** (`weto-app/src/update_window.rs`): what
  it shows is decided by `weto_update::dialog::UpdateDialogModel` (port of the macOS model, same
  tests), texts by `weto_update::strings::UpdateStrings`, the width by measuring the three live
  buttons (`dialog_width`, port of `minimumWidth`). A prompt opens it by itself; the close button
  postpones for 3 h (`RemindInterval::ON_CLOSE`). The checkbox and the Maintenance toggle are one
  value (`Updates::auto_install`), and turning it on installs the found version at once, as on
  macOS. No release notes (owner decision, 2026-10-06). Not ported: the texts about the helper
  daemon and about a release without a package (there is no daemon, and a release without a Linux
  archive is not a finding). Behaviour deviations, each forced or deliberate: the footer tile
  opens the window for an already found version instead of fetching again (same outcome, no
  network round-trip); a new prompt forgets a previous install failure — on macOS the window keeps
  only «Открыть страницу релиза» until restart; the `Checking` phase marks the manual check (the
  tile is insensitive until it answers), not an install-time re-check, which Linux does not have.
- **The stable path is the launch symlink, `~/.local/bin/weto`** (`Paths::launcher`, written
  literally the way `install.sh` writes it). Anything outside the running process that has to name
  the binary means that symlink, never the versioned directory: the autostart entry writes
  `paths.launcher` rather than `current_exe()` (on Linux that resolves through `/proc/self/exe` and
  is therefore versioned, so after two updates it pointed at a pruned directory and the session
  started nothing), and `uninstall.sh` finds the running copy with `pgrep -x weto` plus a
  `/proc/<pid>/exe` check under the data directory, because the process is launched through the
  symlink and a `pkill -f` on the `current` path matched nothing. Both are covered by
  `scripts/tests/install-contract.sh` and `weto-sys/tests/autostart.rs`; see
  `bugs/launch-path-is-the-symlink-not-the-version.md`.
- **The terminal version's archive is never an update.** It is published in the same release as
  `weto-cli-<v>-linux-<arch>.tar.gz` (static musl, one file `weto`) — OS and arch swapped and gzip
  instead of zstd, so it cannot match the app's `-<arch>-linux.tar.zst` suffix; `SHA256SUMS` and
  `install.sh` cannot either. `ReleaseChecker` still skips the `CLI_ASSET_PREFIX` (`weto-cli-`)
  as a second guard. The CLI updates itself (`weto update`), see `modules/weto-cli.md`.
- **No root anywhere** (in the GUI app; the terminal version runs from root by design —
  `decisions/whole-machine-guard-from-root.md`): not for installing, updating, killing targets or reading routes.
  There is no privileged helper in the Linux build at all. Download protection is the same
  as on macOS — https plus the GitHub delivery host list **and the release signature**
  (`weto-update/src/signature.rs`): Ed25519 over `SHA256SUMS` (`ring`), the asset name built from
  the version (`linux_archive_name`, `names_the_asset`), `signed_checksum` before the download and
  `verify_downloaded` after it; texts «Обновление не прошло проверку подписи: …». The key is the
  constant `RELEASE_PUBLIC_KEY`, kept equal to `shared/release/signing-public-key.txt` by a test;
  `shared/fixtures/release-signature.json` is run here (`tests/release_signature.rs`) and on macOS.
  [decisions/release-signing-without-team-id](../decisions/release-signing-without-team-id.md).

## Divergence control

`shared/fixtures/guard-policy.json` (`version: 5`) holds 46 cases extracted from the existing
Swift tests (v5 added the tunnel cases). `allowedCountries` / `allowedIPRanges` are optional in both runners, so a case that
predates the whitelist keeps its exact previous meaning. Both `weto-core/tests/policy_fixtures.rs` and
`macos/Tests/WetoCoreTests/GuardPolicyFixtureTests.swift` run them. A behavioural drift
between platforms fails a test naming the case, instead of surfacing as a kill-switch
that quietly stopped working on one OS.

`shared/fixtures/guard-transitions.json` does the same for the reducer, and it is read here too
(`weto-core/tests/guard_transition_fixtures.rs`): the policy answers about one moment, but a
divergence between the implementations lives in the transitions.

## Testing

672 tests (with `weto-cli`; macOS: 710), run in a Linux container (`linux/scripts/dev.sh`). Two contracts need
`CAP_NET_ADMIN` because they create interfaces and routing rules:
`policy-routing-contract.sh` and `netlink-events-contract.sh`. The notification and the terminal
lookup are tested against a real session bus: the test starts its own `dbus-daemon`, serves a fake
`org.freedesktop.Notifications` and a fake `org.freedesktop.Application`, and checks the wording,
the action and the choice of ancestor (`weto-sys/tests/notifications.rs`, `tests/terminal.rs`).
Everything that cannot be faked — a real WireGuard tunnel, the look of the tray icon, a window
actually coming to the front — is covered by the checklists in `linux/docs/manual-check.md`
and `linux/docs/manual-ui-check.md`.

Address services and signature: `weto-guard/tests/ip_services.rs` (agreement, pause and «Помехи» paths,
the ipinfo group, `answered` mark), `weto-sys/tests/ip_check.rs` (local server: redirects, secret
headers, field path, IPv6), `weto-config/tests/ip_services.rs` and `export_fixture.rs`,
`weto-ui/tests/address_services.rs`, `weto-app/tests/ip_services_card.rs` and `popup_readout.rs`,
`weto-cli/tests/ipservice.rs`, `weto-update/tests/{installer,release_signature}.rs`.

Возврат в терминал: `weto-core/tests/terminal_return.rs` (цикл), `weto-guard/tests/pause.rs` (с записывающим
`TerminalForegroundReturning`, `GuardController::with_terminal_returner`), `weto-ui/tests/pill_row.rs`
(форма строки с кнопкой). `weto-guard/tests/live_return.rs` идёт на настоящих tmux и GNU screen только
руками, не от root: в CI и контейнере разработки их нет — см. `runbooks/tests.md`.

The hold is tested in two files on purpose: the rule itself is pure (`weto-app/tests/lifecycle.rs`,
no display), while `tests/held_window.rs` runs a real `Application` and asserts all three halves at
once — the app outlives its last window, `active_window` is then empty so a tray click takes the
"build a new one" branch, and `quit` still arrives at `connect_shutdown`, where the resume lives.
It is a separate file because it is a separate process: GTK initialises once, from one thread, and
the runner is parallel.

The settings window is rebuilt on every open, so anything a closure keeps strongly outlives it.
A handler living inside a widget must hold that widget's ancestors (and the widget itself)
**weakly**: the VPN-app row's `show` held its own containers while their buttons held `show`, and
the target, geo-list and journal redraws did the same with their rows (the geo redraw also held its
own `Rc` slot) — the window went away, the cards and `Arc<AppState>` stayed, once per open.
`window_tick` removes its source in `unrealize` itself rather than on its next tick, so a closed
window frees its tick closures at once. `weto-app/tests/window_release.rs` checks both the window
and that `Arc::strong_count` of the state returns to its baseline after closing.

## Sibling crates

| Crate | Responsibility |
|---|---|
| `weto-ui` | design system on plain GTK4; two generated stylesheets, one per theme |
| `weto-tray` | StatusNotifierItem icon rendered from the shared `.icon` bundle |
| `weto-update` | release check, show policy, app-side `Updates` behind `UpdateInstalling` (shared with Windows), install into `$HOME`, rollback (install layout, rollback and `Installer` are Linux only) |
| `weto-app` | `weto` binary: status window, settings, update banner and window |
| `weto-cli` | `weto-cli` cargo binary, shipped as `weto`: the terminal version, no GTK/D-Bus, static musl — `modules/weto-cli.md` |

## How a pause plays out here

`GuardController` owns the reducer and does what it decides; there is no VM layer between
them, so the rules stay under test.

Feeding the reducer and applying its decision are two different steps, and they happen a different
number of times. `feed()` hands the reducer one input and touches nothing else; a tick may feed two
(`Reassessment` when the VPN app came back, then `Tick`), because knowledge about the exit changes
more than once in a second. `enforce()` runs **once**, after the last input of that pass, against
one scan — and that scan is the pass's only read of `/proc`. `run()` takes it before anything
else and hands it down: `vpn_app_status` (`is_running_in`), the pause plan and its signals, the
ledger observation, the running list on screen and `kill_context` all answer from the same
snapshot. They used to read for themselves, which cost a tick about three walks; the cost is the
smaller half of it, because a second read describes a second moment and a journal record would then
explain a kill with evidence from one instant and a VPN-app status from another. The only walk that
still happens on its own is the fallback inside the enforcer for a pass with no rules at all, where
`scan()` deliberately walks nothing: the ledger obligation does not depend on targets existing, and
a live VPN app must not look closed because the list it was matched against was empty. `dispatch()` is just the two together, for the paths whose input arrives outside the tick
loop — local evidence of a closed VPN client, which has to reach the targets before the network
rather than after five seconds of ipinfo timeout. A second enforcement inside one tick would signal
from data the first one had already changed: a target released by the first pass was declared
observed-running by the second, in the same tick that sent it its `SIGCONT`, although the obligation
is supposed to outlive the pass that signals it.

**The probe runs on its own track, and its answer is its own pass.** `start_probe` takes the
one-at-a-time gate (`ProbeGate`), records the revision and the fingerprint of that moment, and hands
the request to `BackgroundDispatching` — a thread in the app, a queue the test drains in the
harness. The pass returns without waiting; the request is the last thing it starts, after
`enforce()`. When the answer lands, `apply_probe` checks both barriers (a stale revision is
`discardedSettingsChanged`, a changed path `discardedPathChanged`, and both leave a record in the
checks journal), stores the reading, feeds `Verdict` and enforces — one input, one application,
exactly like a tick. Until this, the request ran inside the tick: the guard thread is the only
thing that ticks, so a target launched under a pause or under the ban lived for the whole ipinfo
timeout — five seconds on a dead channel — because nobody was left to apply anything. macOS never
had that gap (the probe is a `Task`, `applyLatestNetworkOutcome` is the second pass); this is the
port of it. The flying probe is never cancelled and never duplicated: while the verdict is stale
every tick asks again, and cancelling would mean the verdict never arrives on a slow channel. A skip
is recorded only for the button — automatic reasons ask every tick, and their skips would push the
one record the journal is kept for out of its fifty.

1. A probe answers *unproven*, or `announce_loss` feeds `VerdictLost` for a network cause
   (cold start, path change — everything but `ConfigurationChanged`, which a settings edit
   produces by bumping the revision and which stays in the running `Verifying`) → the phase
   becomes `Paused`, whose action is `Pause`. A pause opened by the loss carries
   `ExitNotVerified(cause)` («Выход ещё не проверен: …»), and `announce_loss` arms
   `pending_staleness` for it when `feed` returns `GuardEffect::Pause`. The first *unproven*
   answer replaces that reason (same `since`); `name_awaited_reason` (on every pass applying `Pause`, guarded
   by `PauseBook::episode_awaits_answer`) renames the episode and calls
   `KillReporting::pause_reason_named`, which `JournalWriter` turns into `refine_episode` on the
   pause episode only — the recovery episode keeps its own reason — and `weto-cli` logs as
   «причина паузы: …». A `Degraded` answer (geojs-self names the established IP) is admissible
   on any fingerprint and re-keys `established` to the current one with the old reading and
   revision, so the next tick does not announce the loss again.
   `ProcessEnforcer::pause` builds the plan (`pause_plan::plan`) and sends `SIGSTOP` in order —
   shell, target, descendants — writing every delivered pid into `stopped.json`. Processes the user
   had already stopped (`T`) are in `plan.skipped` and get nothing. `StoppedLedger::add` keys on pid
   **and** path, like everything else that identifies an entry: an entry with the same pid but
   another path is a dead owner of a recycled number, so the fresh record replaces it at the tail
   (the ledger is the stop order).

   `enforce()` applies **the current phase's action on every pass**, not the transition effect the
   reducer returned. A target launched while the guard already stands causes no transition, and
   nothing else can catch it — a launch event would need `CAP_NET_ADMIN` — which is exactly what the
   250 ms tick under a red status is for. Same shape as macOS `GuardVM.applyCurrentAction`, driven
   there by the watchdog. A newcomer joins the episode that is already open: it brings no reason of
   its own, a pid already described gets no second record, its plan keeps the shell → target →
   descendants order, and its ledger entry lands at the tail in stop order. Under `Danger` the same
   re-application **is** the launch ban: `terminate_targets` runs each pass and kills whatever now
   matches, with the episode's evidence as the reason.
   Each such pass also asks whether the ledger still has a reason to hold what it holds:
   `ProcessEnforcer::release` frees every live entry whose target (`StoppedProcess::target_entry`,
   the settings entry it was stopped under; a descendant carries its root's) is no longer among the
   settings targets — the user removed it, and weto has no business holding a process it no longer
   guards, let alone until the ceiling. It is the settings entry, not "matches no rule now": an
   orphaned descendant whose standing root was killed, or a session of a target that changed form,
   matches nothing and was still never released by the user; the old test freed them mid-pause
   with a false «цель снята с охраны». An entry written by an older version has no target and is
   held until the episode outcome. A shell is released only when no non-shell entry is still guarded (it
   stands for its target's terminal; freeing it first hands the terminal back and the target lands
   on `SIGTTIN`), signals go in the same reverse stop order, and the entry leaves the ledger by
   observation like any other. The record gets its own outcome — `RELEASE_SIGNALLED_TEXT` when the
   signal went out, `RELEASED_TEXT` once observed, both word for word with macOS — and
   `pause_resolved` skips those pids so the episode's outcome cannot overwrite them.

   Before the `SIGSTOP`, `pause` captures the terminal mode of every `plan.foreground_roots` pid
   it is about to stop (`TerminalModeKeeping::capture` by `terminal_device`) into `saved_modes`,
   keyed by pid + path; a mode already saved is never overwritten. Under tmux the pane shell is
   continued by the tmux server at once, takes the terminal mid-pause and switches its mode, and
   `claude` ignores the keyboard after `fg`. `restore_terminal_modes(Some(scan))` runs at the end
   of `enforce()`, after the ledger work and on the pass's own scan, and restores once when the
   process is not `T`, not in the ledger and holds the foreground again (`pause_plan::holds_foreground`);
   gone, another path or another tty drops the mode. In memory only, same as macOS.
   [bugs/tmux-takes-the-terminal-from-a-paused-target](../bugs/tmux-takes-the-terminal-from-a-paused-target.md).

   Цель, потерявшую передний план, охрана возвращает сама, когда пауза снята. Сервер tmux и GNU screen 4.09
   сразу продолжают остановленный шелл, поэтому SIGCONT оставляет цель в фоне. `settle_terminal_returns`
   идёт сразу за `restore_terminal_modes`: `awaiting_foreground` отдаёт ждущих `TerminalReturnTracker`
   (под паузой список пуст, и новая пауза обнуляет историю), а ввод уходит на дорожку `weto-return`:
   запуск tmux не имеет права идти ни в такте, ни на главном потоке GTK. `type_fg` держит мьютекс `typing`,
   потому что у двух целей конвейера терминал один. Вводит, только если `shell_holding_terminal` вернул
   шелл. Окно и сессию screen берёт из `/proc/<shell>/environ` (`STY`, `WINDOW`). Через `FG_SETTLE`
   (200 мс) режим терминала возвращается, не дожидаясь такта. `shutdown` отпускает ворота применения
   и зовёт `return_targets_before_exit`: ввод ждётся не дольше `EXIT_RETURN_CEILING` (3 с), потому что выход
   идёт с главного потока GTK, а режим возвращает `restore_terminal_modes_on_exit`, мимо учёта.
   Строки целей пересобираются только при смене того, что они говорят (`TargetsView`): кнопка,
   пересозданная посреди нажатия, нажатия не получила бы.
2. Every tick re-announces the loss if the verdict is stale, but the ceiling counts from the start
   of the pause (the bad result or the loss): `GuardInput::Tick` is the only thing that expires it, and a repeated announcement cannot
   restart it. At the ceiling (the user's setting, 1 min by default) the phase becomes
   `Danger(PauseExpired(ceiling))` and the targets are killed; the evidence names the ceiling that
   fired («Подтверждение не получено за 5 мин»). `ProcessEnforcer::terminate` kills what matches
   **and** every live non-shell ledger entry whose target is still in settings: an orphaned
   descendant is part of that target, and the old `SIGCONT` to "everything that does not match"
   sent it back to work exactly when the exit was proven unsafe. Shells and entries of removed
   targets get `SIGCONT` as before.
3. A good answer moves the phase back to a `Run` action — but the obligation is discharged by observation,
   not by delivery. `settle_resume` runs on **every** pass with running targets while the ledger is
   non-empty: it sends `SIGCONT` bottom-up and strikes an entry off only once the kernel shows the
   process running (or gone). A real background job answers each `SIGCONT` with another stop; after
   `RESUME_RETRY_LIMIT` (3, same as macOS) observed stops it stops being signalled — `notify` in zsh
   would otherwise print `suspended (tty input)` once a second — but the entry stays on the books
   and its record says «не возобновлено: процесс остался остановленным … командой fg» (a refused
   `SIGCONT` — «… сигнал продолжения не дошёл — недостаточно прав»), never «возобновлено», while
   the processes that did resume share the episode's «возобновлено …».
4. `recover_stopped()` runs before the first tick: `SIGCONT` by identity (pid **and** path, because
   pids get reused), a `startupRecovery` / `standingProcessesRemain` record in the checks journal,
   and its own kill-journal episode. An unreadable ledger leaves a `ledgerUnreadable` record.
5. `shutdown()` resumes everything on a clean exit and admits it cannot observe the result: the
   episode outcome is «возобновлено при выходе из Weto», and `shutdown_exceptions` gives the pids
   the scan still caught standing «продолжено при выходе из Weto — пошёл ли процесс, Weto проверит
   при следующем запуске» (refused ones — the refusal text). It hangs off one funnel —
   `application.connect_shutdown` in `main.rs` — because buttons are not an exit path: GApplication
   quits by itself once the last window is gone, and that route left the targets standing. A
   `SIGTERM` handler turns the session logout into the same `quit`, so it goes through the funnel
   too. The one hand-written call left is the uninstall button, where the order is load-bearing
   (resume before the ledger file is deleted); `shutdown()` is idempotent, and the second call at
   exit finds an empty ledger and does nothing. Idempotence and the exit flag live under one
   mutex — `GuardController::enforcement` — which every pass through `enforce()` (and
   `recover_stopped()`) holds while it applies a decision to processes. `feed()` takes it too: after
   the exit the reducer has no business moving either, or a tick arriving behind the exit would put
   `Пауза` back on a screen whose countdown nobody is counting any more. The guard runs in its own
   thread and `shutdown()` arrives from the GTK one: without those gates a tick already in flight
   sent its `SIGSTOP` **after** the final `SIGCONT`, and nothing was left to thaw the target — the
   ticks are over. A tick that arrives after the exit turns back at the gate, and the guard thread
   leaves its loop on `is_shut_down()` instead of spinning as a no-op. The gates cover the
   application only, not the probe: waiting behind a five-second ipinfo timeout would hang the
   exit. Lock order is always `enforcement` → `inner`.
6. **Uninstall is the one exit that has to observe the result.** Everywhere else an entry the exit
   could not resolve is handed to the next launch — the ledger file survives and
   `recover_stopped()` reads it — but after uninstall there is no next launch: the ledger goes with
   the app, and a process that never came back up from the last `SIGCONT` stays frozen forever. So
   the button calls `shutdown()` and then `GuardController::confirm_resumed`, which re-runs the
   same scan-and-resume road (`resume_from_ledger`, `skipping` deliberately empty, so entries the
   tick gave up on under `RESUME_RETRY_LIMIT` get one more signal) and returns whoever the kernel
   still shows standing. `settings_window.rs` drives it from `timeout_add_local`, six attempts
   300 ms apart — the same numbers as macOS `MaintenanceCard`, a `SIGCONT` that will land lands on
   the first one — and names the survivors by name and pid before offering «Удалить всё равно» /
   «Отмена». It takes no enforcement gate (a tick after the exit has nothing to do) and does **not**
   rewrite the episode outcome a second time: `shutdown()`'s «продолжено при выходе из Weto …» is the record of
   that standing.

## Not here yet

Secret Service over D-Bus — the token lives in a `0600` file. Country flags are not shipped, so
neither the tray nor the readout shows one. A target's pill icon comes only from its `.desktop`
entry; a command or path target keeps the terminal glyph.

**The pause has a face now.** The status window builds its title, shield colour and the
three explanation lines straight from `GuardPhase` (`explanation(phase)` takes no remaining time:
the paused «what next» line names no countdown, the badges do) (`weto_core::presentation::shield_color`,
`explanation`, `should_explain` — the same texts as macOS `GuardVM.statusColor` and
`StatusPresentation.explanation`, word for word), and every standing target gets a pause
badge with a live countdown (`weto_ui::components::pause_badge`/`pause_countdown_text`; «4:59»
above a minute, «43 с» in the last one — same as macOS). Цель, оставшаяся в фоне после паузы, получает
подпись, кнопку и подсказку — см. "How a pause plays out here" и "Raising the terminal".

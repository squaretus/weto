# WetoMenuBar

## Purpose
Executable target and the only UI surface of the app: the menu bar item with its status
popup, and the settings window (two tabs: settings, journal). It owns process lifecycle
concerns that cannot live in a library — the `@main` entry point, `AppDelegate`,
single-instance guard, residency declarations — and delegates every decision to
`AppCoordinator` from `WetoShared`. Views hold draft input and local error text only;
parsing, validation and persistence happen in the stores.

## Key files
- `macos/Sources/WetoMenuBar/WetoMenuBarApp.swift` — `@main` scene, `AppDelegate`, `SingleInstanceGuard`
- `macos/Sources/WetoMenuBar/MenuBarLabel.swift`
- `macos/Sources/WetoMenuBar/StatusPopupView.swift` — shield + title + refresh/gear, the three
  explanation lines (`StatusPresentation.explanation(for:)`, shown when `.shouldExplain`; the
  paused «what's next» line carries no countdown — the pills do), the geo readout (built by
  `StatusPresentation.lines(for:report:addressCheck:…)` — who named the address; on a disagreement
  one line per address, the later ones with an empty key and no «:»), live target
  pills. Под паузой у пилюли `WetoPauseBadge`, у цели в фоне после неё `WetoBackgroundLabel`. Кнопка
  «Вернуть в терминал» стоит после пилюли и только при `.offered`, вне паузы; подсказка «Не удалось
  вернуть автоматически…» стоит под строкой при `.failed` (`GuardVM.terminalReturns`)
- `macos/Sources/WetoMenuBar/MenuBarPopupPresenter.swift` — `PopupPresenting` implementation:
  finds the menu-bar-extra status button and popup window by class-name substring (no public
  AppKit/SwiftUI API for either) and toggles the popup open from code, the way a notification tap
  needs to
- `macos/Sources/WetoMenuBar/JournalRow.swift` — one row per episode (`JournalEpisode`), not per process: no pid in the window
- `macos/Sources/WetoMenuBar/Settings/SettingsWindow.swift`
- `macos/Sources/WetoMenuBar/Settings/TargetsCard.swift` — input format hint is `.wetoFieldHint` in the field, shown while it is empty
- `macos/Sources/WetoMenuBar/Settings/NetworkSettingsCard.swift` — VPN app, ipinfo token and the
  «Таймаут» row: a `WetoSegmentedControl` over `PauseCeiling.allCases` bound to
  `settings.pauseCeiling` through the binding setter (not `onChange`); the explanation is a `WetoHint` «?» right after «Таймаут»; token and timeout labels share one column (`labelColumn`)
- `macos/Sources/WetoMenuBar/Settings/IPServicesCard.swift` — «Сервисы адреса», **right after
  «Сеть и гео»**: a row per service (name, caption `JSON, поле ip: <url>` · headers count, the
  last answer with its time or an amber «нет ответа», a system switch — locked for the only
  active service, a trash — absent for the built-in but its place is kept so the switches stand on
  one vertical), a «Согласие» row (`AddressCheck.consensusText`, the hint explains the rule), then
  «URL + Проверить» (Enter also checks), the «Поле JSON» row, headers (name + value; a
  `WetoIconToggle` makes the value secret and the field a `SecureField`; «Добавить заголовок» is a
  `WetoTextLinkButtonStyle`), the raw answer in a `WetoResponseBlock` with the found address
  highlighted, the verdict in a `WetoNote` (green — matches the exit, amber — nothing to compare with,
  red — refusal), and «Название» + «Отменить»/«Сохранить», enabled only after an acceptable check.
  State and texts are in `WetoShared/IPServicesCardModel.swift` (`IPServicesCardText`, identical on
  Linux and Windows)
- `macos/Sources/WetoMenuBar/Settings/GeoListCard.swift` — built twice, for the blacklist and the whitelist
- `macos/Sources/WetoMenuBar/Settings/MaintenanceCard.swift` — «Удалить Weto…» asks the
  administrator password **first** (`maintenance.authorizeUninstall()`); on refusal an `NSAlert`
  «Weto не удалён … Weto продолжает работу.» and nothing is stopped or removed
- `macos/Sources/WetoMenuBar/Settings/JournalCard.swift` — latest 20 episodes; «Показаны последние 20 из N» counts episodes
- `macos/Sources/WetoMenuBar/Settings/SettingsFooter.swift`
- `macos/Resources/Weto-Info.plist` — bundle identity plus residency flags (copied by `macos/scripts/make-app.sh`);
  `NSAppleEventsUsageDescription` — текст запроса Automation на ввод `fg` в Terminal.app и iTerm2

## Entry points
- `WetoMenuBarApp` (`@main`) → `MenuBarExtra` with `.menuBarExtraStyle(.window)` +
  `Window(id: SettingsWindow.identifier /* "settings" */)`
- `AppDelegate.applicationDidFinishLaunching` → acquires singleton port, sets `.accessory`
  activation policy, disables automatic/sudden termination, `coordinator.start()`
- `AppDelegate.applicationWillTerminate` → `coordinator.stopForTermination()`
- `AppDelegate.coordinator: AppCoordinator` — injected into both scenes via `.environment(...)`
- `SettingsWindow.identifier` — the only string shared with `StatusPopupView`'s gear button
  (`openWindow(id:)` + `NSApplication.shared.activate`)
- `UserNotificationGuardNotifier.onOpen = { popupPresenter.openPopup() }`, wired once in
  `WetoMenuBarApp.init` — a tap on either notification (`GuardNotifying.notifyTerminated`/
  `.notifyBackgrounded`, see `weto-shared.md`) opens the popup instead of just foregrounding
  the app, so the explanation the user needs is already on screen

## Dependencies
- Package targets: `WetoShared` (`AppCoordinator`, `GuardVM`, `SettingsStore`, `EventLogStore`,
  `UpdateController` (from `UpdateKit`), `LaunchAgentManaging`, `Maintenance`, `StatusPresentation`), `WetoDesign`
  (`WetoTokens`, `WetoCard/Row/Panel/Divider`, `WetoSegmentedControl`, `WetoBanner`,
  button/field styles, `StatusShield`, `WetoPauseBadge`, `MenuBarImageRenderer`, `TargetIconStore`),
  `WetoCore` (`KillEvent`, `JournalEpisode`, `GuardStatusColor`, `Constants`, `AppTheme`), `WetoSystem`
  (`FlagImageStore` only)
- Frameworks: SwiftUI, AppKit (`NSAlert`, `NSOpenPanel`, `NSWorkspace`, `NSApplication`,
  `NSViewRepresentable`), CoreFoundation (`CFMessagePortCreateLocal`)
- No test target: `macos/Tests/` has no `WetoMenuBarTests`

## Side effects
<!-- generated, verify -->
- Creates a Mach message port `com.weto.app.singleton`; failure to create it terminates
  the process immediately (second copy loses)
- Holds an `NSObjectProtocol` activity token for the whole process lifetime
  (`beginActivity(.userInitiatedAllowingIdleSystemSleep)`) — App Nap would otherwise coalesce
  the guard's one-second timers into minutes, and a windowless `LSUIElement` app is exactly its
  target profile. Releasing the token brings the throttling back
- Mutates persisted state through stores on user input: `settings.targets`,
  `settings.vpnAppRule`, `settings.appTheme`,
  `settings.addEntry(_:to:)` / `removeEntry(_:from:)` (both geo lists), `settings.setIPInfoToken`
  (Keychain write), `settings.addIPService/setIPServiceEnabled/removeIPService` (list in
  `UserDefaults`, secret header values in the Keychain record `ip-service-secrets`), `eventLog.clear()`
- `MaintenanceCard` writes/removes `~/Library/LaunchAgents/com.weto.app.plist` via
  `launchAgent.enable()`/`disable()`, runs `maintenance.closeApp()` / `uninstall(authorization:)` and
  calls `NSApplication.shared.terminate` on success. Uninstall first awaits
  `coordinator.confirmResumed()` in a `Task` (up to `resumeConfirmations` = 6 polls,
  `resumeConfirmationStep` = 300 ms) — re-sent `SIGCONT`s plus a re-read of the scan
- `SettingsFooter` / status popup banner trigger `update.primaryAction()` and
  `update.installUpdate()` — network check and privileged install via the helper daemon
- `SettingsFooter` opens `Constants.githubRepoURL` in the default browser
- `TargetsCard.pickFromDisk` opens a modal `NSOpenPanel` rooted at `/Applications`
- `onAppear` hooks re-read system state: `guardVM.refreshRunningTargets()` (popup and
  window), `guardVM.refreshVPNCandidates()` (window)
- Reads flag SVGs through `FlagImageStore.shared` and app icons through
  `TargetIconStore.shared` while rendering

## Invariants / assumptions
<!-- generated, verify -->
- **Guard start belongs to `AppDelegate.applicationDidFinishLaunching`, never to `.task`
  on the popup content.** With `.menuBarExtraStyle(.window)` SwiftUI builds the popup
  lazily, so protection would not exist until the user first opened the menu.
- **Residency is declared explicitly.** `NSSupportsAutomaticTermination` and
  `NSSupportsSuddenTermination` are `false` in `Weto-Info.plist`, and the delegate also
  calls `ProcessInfo.disableAutomaticTermination` / `disableSuddenTermination`. The copy
  launched by launchd is flagged idle by macOS and gets killed silently in the moment it
  has no window — popup closed, settings window not yet created.
- **`NSAlert`, not SwiftUI `.alert`.** In an app with `MenuBarExtra` the SwiftUI alert
  dismisses the popover, so confirmations are `runModal()`.
- **Side effects hang off binding setters, not `onChange`.** `MaintenanceCard.onAppear`
  syncs the launch-at-login toggle with the system; `onChange` read that sync as a tap and
  re-registered the agent, meaning the app booted itself out of launchd and vanished
  together with the guard. Same rule for the theme, VPN picker and poll interval bindings.
- **Toggle state comes back from the system, not from the tap.** `setLaunchAtLogin` re-reads
  `launchAgent.isInstalled` after acting and shows `failureValue?.displayText`.
- **In a `Form`/label-column context a `TextField` first argument breaks row layout.**
  Placeholders are passed via `prompt:` plus `.labelsHidden()` everywhere.
- Only one copy is meaningful: activation policy is `.accessory` and `LSUIElement` is true,
  so there is no Dock icon and no window at launch.
- The module carries no domain logic and therefore no tests — anything worth testing must
  be pushed down into `WetoShared`/`WetoCore`.
- VPN picker tags carry the service **UUID**, never the name: two services can share a name.
- **`GeoListCard` is one component instantiated twice**, not two cards: `SettingsWindow` passes the
  title, the empty text, the removal-label tail and the add/remove closures. Its `newEntry` and
  `entryError` are `@State`, so each instance keeps its own draft — a shared store-side draft would
  let typing in one list surface in the other. A copy of the card for the whitelist would drift from
  the blacklist one exactly the way the store's parsing path would.
- The ipinfo token is never displayed in full unless the field is focused; `maskedToken`
  is compared against the draft to avoid saving the mask itself.
- **Uninstall never deletes over a standing target silently.** It is the one exit with no next
  launch to finish the resume (the ledger goes with the app), so the card waits out
  `confirmResumed()` and, if anything is still stopped, lists it by name and pid in a `.critical`
  alert with «Удалить всё равно» / «Отмена». The wait is `await`ed, not looped: a busy loop would
  freeze the UI for exactly the two seconds the targets need to come back up. The name is the last
  path component of the ledger entry — a target removed from the guard meanwhile has no display
  name left, and the binary is honester than an empty string. Same numbers and same wording on
  Linux (`settings_window.rs`); the «Закрыть приложение» text was aligned with it too — it no
  longer promises «до следующего входа в систему», which is false when autostart is off.

- **One clock drives every countdown in the popup.** `StatusPopupView` wraps its content in
  `TimelineView(.periodic(from: .now, by: 1))` only while `guardVM.pauseDeadline != nil`, and
  passes that single `Date` down to every target's `WetoPauseBadge`. Two independent per-badge
  timers would drift a second apart — the popup would visibly disagree with itself about how much
  time is left. The explanation's third line used to carry a countdown too; it was dropped as a
  duplicate of the pills, and the line no longer reads the clock.
- **`MenuBarPopupPresenter` reads private AppKit/SwiftUI class names**
  (`…StatusBarWindow…`, `…MenuBarExtraWindow…`) because `MenuBarExtra` exposes no public way to
  open its own popup from code. A future AppKit/SwiftUI version can silently break the match; the
  fallback is deliberately "always click" (which can toggle an already-open popup shut) rather than
  a crash — see the file's own comment for the exact visibility check that avoids that in the
  common case.
- **The app reaches the Dock only when it owns a window.** It is an accessory by default
  (`LSUIElement` plus `.accessory`), but the settings and update windows are ordinary
  windows, and without a Dock icon they cannot be found in Cmd+Tab or with the mouse.
  `DockPresence` watches windows appear and close and flips the activation policy. The menu
  bar popup does not count as a window (not titled, cannot become main) — otherwise the icon
  would blink every time the menu opens.

## Failure hotspots
<!-- generated, verify -->
- Any new `onChange`/`onAppear` pair on synchronized state — the launchd self-boot-out class
  of bug (app disappears with no crash report, `runs` counter in the hundreds)
- New SwiftUI `.alert`/`.confirmationDialog` inside the popup: silently closes the popover
- Adding a `.task`/`.onAppear` that starts long-lived work in popup content: runs lazily,
  or repeatedly on every popup open
- `SettingsWindowConfigurator` reaches `view.window` through `DispatchQueue.main.async`;
  timing changes in SwiftUI window creation can leave the titlebar unconfigured
- `ForEach` over `settings.targets` and over either geo list uses `id: \.element` — duplicate
  entries would collide, which is why the store refuses duplicates per list
- `uninstall()` partial failure path: terminating without showing `failureText` would leave
  files on disk while the user believes the system is clean
- Resource loading must go through `DesignResources`; `Bundle.module` lookups from this
  target break the signed `.app` layout

## Related docs
- `.claude/rules/ARCHITECTURE.md` — module index and key contracts
- `docs/design-system.md` — visual language the cards and popup must follow, including the pause
  badge and «Вернуть в терминал»
- `features/geo-whitelist.md` — the whitelist card (the screen has six cards)
- `features/pause-ceiling-setting.md` — the «Таймаут» row in «Сеть и гео»
- `features/pause-instead-of-kill.md` — the popup states this view renders
- `.claude/docs/debug-map.md`

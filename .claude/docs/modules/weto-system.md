# WetoSystem

## Purpose
Adapters to macOS. Every OS-facing capability the guard needs (network configuration, network
events, geo lookup over HTTP, process enumeration, process termination, target resolution,
Keychain, flag cache) lives here behind a protocol. This is the only layer allowed to import
`SystemConfiguration`, `Network`, `AppKit`, `Darwin`/`libproc`, `Security` and to use
`URLSession` — the boundary that keeps `WetoCore` pure. Consequently these protocols are the
only legitimate mocking points in the whole test suite; nothing inside `WetoCore` or
`WetoShared` is ever substituted.

## Key files
- `macos/Sources/WetoSystem/NetworkSnapshotReader.swift` — who carries the traffic, plus the names
  of raised interfaces (for the terminal version's tunnel)
- `macos/Sources/WetoSystem/RaisedInterfaces.swift` — `InterfaceListing`, `KernelInterfaceList`
  (`getifaddrs`, `IFF_UP` **and** `IFF_RUNNING`, sorted by name), `RaisedInterface` (name + addresses)
- `macos/Sources/WetoSystem/FileSecretStore.swift` — `SecretStoring` as `0600` files, the terminal
  version's token store (Keychain prompts after every rebuild, and a launchd job or an ssh session
  has nobody to show the dialog to)
- `macos/Sources/WetoSystem/RouteProbe.swift` — `RouteProbing`, `KernelRouteProbe`, `InterfaceAddresses`
- `macos/Sources/WetoSystem/NetworkEventSource.swift`
- `macos/Sources/WetoSystem/SearchPaths.swift` — `PATH` логин-шелла для поиска целей по имени
- `macos/Sources/WetoSystem/GeoProbe.swift` — the full probe (ipinfo + confirmation)
- `macos/Sources/WetoSystem/IPChecker.swift` — `IPChecking`, `IPChecker`, `IPServiceRequest`: the
  address check; `macos/Sources/WetoSystem/TracedFetch.swift` — `fetchTraced`
- `macos/Sources/WetoSystem/NetworkPathReporter.swift` (also `NetworkPathReporting`)
- `macos/Sources/WetoSystem/HTTPFetching.swift` — one `URLSession` per request, invalidated with the answer
- `macos/Sources/WetoSystem/ProcessRegistry.swift` — also the controlling tty (`e_tdev` → `terminalDevice`)
- `macos/Sources/WetoSystem/ProcessSignaler.swift` — `ProcessSignaling` (was `ProcessKilling`):
  `send(_:to:)` delivers `.kill`/`.stop`/`.resume` strictly in list order — pause's
  shell-then-target-then-descendants contract lives on this boundary, not in the caller
- `macos/Sources/WetoSystem/TerminalLocator.swift` — `TerminalLocating`: finds the `.app` that
  hosts a terminal target's pid and raises its window. Запасной путь: сюда приходят, когда нажатие
  «Вернуть в терминал» не вернуло цель
- `macos/Sources/WetoSystem/TerminalForegroundReturner.swift` — `TerminalForegroundReturning`: вводит
  `fg` в шелл цели через tmux или AppleScript (Terminal.app, iTerm2). Терминальная версия создаёт его
  с `allowsAutomation: false`
- `macos/Sources/WetoSystem/TerminalModeKeeper.swift` — `TerminalModeKeeping`: captures a
  target's `termios` by device before the pause and writes it back after `fg`
- `macos/Sources/WetoSystem/TargetResolver.swift`
- `macos/Sources/WetoSystem/KeychainStore.swift` (also `SecretStoring`, `SecretStoreError`, `TokenBox`)
- `macos/Sources/WetoSystem/FlagImageStore.swift`
- Tests: `macos/Tests/WetoSystemTests/{GeoProbeTests,RouteProbeTests,NetworkSnapshotReaderTests,NetworkEventSourceTests,FlagImageStoreTests,ProcessTests,KeychainStoreTests,FileSecretStoreTests,ProcessSignalerTests,TerminalLocatorTests,TerminalForegroundReturnerTests,HTTPFetcherPhasesTests,IPCheckerTests,TerminalModeKeeperTests,ForegroundJobPlanTests}.swift`

## Entry points
- `NetworkSnapshotReading.snapshot() → NetworkSnapshot` — sync, no throws; kernel route probe plus
  `upInterfaces` from `InterfaceListing.raisedInterfaces()` (`NetworkSnapshotReader(routeProbe:interfaces:)`).
- `FileSecretStore(directory:)` — `read`/`write` like Keychain; failures are `SecretStoreError.file(_)`
- `NetworkEventSourcing.start(handler: @Sendable (GuardTrigger) -> Void)` / `.stop()`
  (`NetworkEventSource(observesWorkspace: false)` — no `NSWorkspace` observers: the terminal
  version's root LaunchDaemon has no GUI session; process polling covers targets)
- `GuardTrigger` — `.networkPath`, `.dynamicStore`, `.route`, `.wake`, `.appLaunched(bundleID:)`,
  `.appTerminated(bundleID:)`, `.tick`, `.geoSchedule`
- `GeoProbing.probe() async → GeoProbeReport` (`GeoProbe` is an `actor`); the guard verdict is
  `report.outcome`, the popup reads the per-service breakdown. It is the *full* probe: the guard
  runs it only for a new address, an incomplete reading or when the address services gave no
  agreement
- `IPChecking.check(_ requests: [IPServiceRequest]) async → [IPServiceReading]` (`IPChecker`,
  `WetoSystem/IPChecker.swift`) — the 5 s address check: one request per active service, in
  parallel (a task group), answers returned in list order. `IPServiceRequest` carries the headers
  already assembled (secret values included) — the boundary knows nothing of settings or Keychain.
  Also used by the settings card and `weto ipservice test/add` (same checker, one request)
- `HTTPFetching.fetchTraced(service:url:headers:)` (extension, `TracedFetch.swift`) — a request
  with its `GeoServiceTrace` (code, time, raw body, phases; headers never); both `GeoProbe` and
  `IPChecker` use it, so success and refusal land in the journal identically
- `NetworkPathReporting.hasPath → Bool` — `NWPathMonitor.currentPath`, no request of its own
- `HTTPFetching.fetch(from:headers:) async throws → HTTPResponse`; impl `URLSessionHTTPFetcher(timeout:followRedirects:)`;
  `IPChecker` passes `followRedirects: false` — the session delegate answers every
  `willPerformHTTPRedirection` with `nil`, so a 3xx stays the answer and is read as the service's
  refusal by its code (a secret header must not follow `Location` to a foreign host).
  The whole answer — body, status and duration — because the journal cannot tell a timeout from a
  429 from a provider stub page returning 200 by a parsed result: parsing never happens on failure.
  `HTTPFetchError` carries the response for the same reason: the body of a 429 is what explains it.
- `ProcessLocating.allProcesses(includeArguments:) → [ProcessSnapshot]`,
  `.allProcesses()` (convenience, argv off), `.bundlePath(forBundleID:) → String?`
- `ProcessSignaling.send(_ signal: ProcessSignal, to: [Int32]) → [SignalResult]` —
  `.kill`/`.stop`/`.resume` (`SignalResult.isDelivered`, true for `nil` and `ESRCH` alike)
- `TerminalLocating.activateTerminal(owning pid:in processes:) → Bool` — brings the hosting
  `.app` to the front; `TerminalLocator.hostApplicationPID(of:in:)` is the pure lookup half
- `TerminalForegroundReturning.returnToForeground(target:shell:processes:usingAutomation:) →
  Result<Void, TerminalReturnError>` — `shell` приходит от `PausePlanner.shellHoldingTerminal`;
  `.success` значит «команда ушла», а не «цель вернулась». `usingAutomation: false` — на выходе
  из Weto: ждать там окно разрешения нельзя
- `TerminalModeKeeping.capture(device:) → Result<TerminalMode, TerminalModeError>`,
  `.restore(_:) → Result<Void, TerminalModeError>`; `TerminalMode` carries the device, the
  `/dev/ttysNNN` path (`devname`) and the raw `termios` bytes
- `TargetResolving.resolve(_ entry: String) → TargetRule?`
- `SecretStoring.read(account:) → String?`,
  `.write(_:account:) → Result<Void, SecretStoreError>`
- `TokenBox.value` — lock-guarded `String?`, the bridge that lets `GeoProbe` read a live token
- `FlagImageStore.shared.image(for:) → NSImage?` — reads the bundled set, no network
- `KernelRouteProbe.outgoingRoute() → OutgoingRoute?`, `InterfaceAddresses.all()/.owner(of:)`

## Dependencies
- System frameworks: `SystemConfiguration` (`SCDynamicStore`), `Network` (`NWPathMonitor`),
  `AppKit` (`NSWorkspace`), `Security` (Keychain), `Darwin` (`libproc`, `sysctl`, `kill`)
- libproc/sysctl calls: `proc_listallpids`, `proc_pidpath`, `proc_pidinfo`+`PROC_PIDTBSDINFO`,
  `CTL_KERN`/`KERN_PROCARGS2`
- External APIs: `v4.api.ipinfo.io/lite/me` (Bearer token), `free.freeipapi.com`,
  `get.geojs.io`. The ipinfo host is also the route probe's destination. Plus whatever https
  address services the user configured (default `get.geojs.io/v1/ip.json`), asked by `IPChecker`.
- Keychain: service `com.weto.ipinfo`, accounts `token` and `ip-service-secrets` (service
  injected by caller; the second is one JSON record of all secret header values)
- Filesystem: none on the geo/flag path — flags come from the app bundle (`shared/flags`)
- Internal: `WetoCore` only (`NetworkSnapshot`, `ProcessSnapshot`, `TargetRule`, `GeoOutcome`,
  `IPAddress`, `GeoResponses`, `Constants`). No dependency on `WetoShared` — direction is one-way.
- Consumers: `AppCoordinator` (wires the production set), `GuardVM`/`GuardController`/
  `ProcessEnforcer`, `SettingsStore` + `Maintenance` (Keychain), `MenuBarLabel` (flags),
  `WetoCLI` (`FileSecretStore`, `NetworkSnapshotReader`, `InterfaceListing` for `vpn list` and `vpn set` auto-detection)

## Side effects
<!-- generated, verify -->
- Sends `SIGKILL`, `SIGSTOP` or `SIGCONT` (no `SIGTERM` stage) to arbitrary pids via
  `ProcessSignaler`, strictly in the order the caller lists them.
- `TerminalLocator.activateTerminal` calls `NSRunningApplication.activate()` — brings a window
  to the front, the only UI-adjacent side effect below `WetoShared`.
- `TerminalForegroundReturner` запускает `tmux` с потолком 2 с на команду или `/usr/bin/osascript`
  с потолком 30 с: запас на окно разрешения Automation при первом запуске
  (`NSAppleEventsUsageDescription` в `Weto-Info.plist`).
- Network calls per address check (`IPChecker`, every 5 s): one request per active address
  service and nothing else — no ipinfo, no country. Sessions are per request, as in the probe.
- Network calls per `GeoProbe.probe()`: one ipinfo request, plus a confirmation request only when
  the address is new or the soft ceiling (60 s) has passed. When ipinfo refuses, one request to the
  geojs "who am I" endpoint instead — the address is what proves the verdict may be reused.
- Registers a `CFRunLoopSource` on the **main** run loop, an `NWPathMonitor` on private queue
  `com.weto.events`, and two `NSWorkspace` notification observers (`didWake`,
  `didLaunchApplication`). All are torn down in `stop()`, which `start()` calls first and
  `deinit` calls too.
- Keychain item add/update/delete under the injected service name.
- Creates the flag cache directory and writes downloaded `.svg` files into it.
- Reads the first two bytes of candidate executables (shebang sniffing in `TargetResolver`).
- `TerminalModeKeeper` opens a target's tty (`O_RDWR | O_NOCTTY | O_NONBLOCK`) and calls
  `tcgetattr` / `tcsetattr(TCSANOW)` on it — `TCSANOW`, so input typed after `fg` is not flushed.

## Invariants / assumptions
- **Ввод `fg` не запускает чужое.** От root ввода нет (`mayType`): охрана стоит над всей машиной,
  и запуск по подсказке чужих процессов отдал бы root локальному пользователю. `tmux` запускается,
  только если это обычный файл, владелец root или мы, без записи для группы и остальных
  (`isTrustedExecutable`): путь взят из таблицы процессов, а назвать процесс `tmux` может кто угодно.
  Каталог `/private/tmp/tmux-<uid>` обязан быть нашим и закрытым для группы и остальных, проверяется
  `lstat` (`isTrustedSocketDirectory`): `/tmp` общий, и сокет в чужом каталоге слушал бы его владелец.
- **Панель tmux ищется перебором сокетов и по терминалу цели.** `TMUX` и `TMUX_PANE` из окружения шелла
  macOS чужому процессу не отдаёт. Мёртвые сокеты отвечают ошибкой и пропускаются. Очистка строки и `fg`
  идут одной записью сырыми байтами (`send-keys -H 15 66 67 0d`, в AppleScript `character id 21`):
  в зазор вклинились бы отчёты мыши, а имя `C-u` при `extended-keys on` приходит шеллу как
  `ESC[27;5;117~` и строку не стирает. Сессии iTerm под `tmux -CC` идут путём tmux: родитель шелла там tmux.
- **Пути ввода только два, screen среди них нет.** Системный screen 4.00.03 ведёт себя как голый
  терминал, и ввод ему не нужен. Homebrew-screen не проверялся.
- **«Is there a network at all» costs nothing.** `NetworkPathReporter` answers from a running
  `NWPathMonitor`, never with a probe request of its own. The popup shows that line only when
  something failed — it is the answer to "is my VPN to blame, or the service?".
- **A refused confirmation keeps its reason.** When every confirmer fails, the report carries
  the failure of the one asked first, so an exhausted quota does not read as a generic outage.
  A confirmer skipped because it is cooling is not a refusal at all: its trace says
  `GeoServiceTrace.coolingDown` and carries no status, because no request was made.
<!-- generated, verify -->
- **Read-only core boundary.** Nothing here may be imported by `WetoCore`; the arrow points
  one way. Everything is exposed as a protocol so `WetoShared` tests can substitute it.
- **VPN classification never looks at the service name.** `Setup:/…/Interface` `Type` must be
  `VPN`, `IPSec`, or `PPP` with `SubType` in `{L2TP, PPTP}`. A Wi-Fi service named "VPN" must
  not qualify, and a renamed tunnel must keep qualifying.
- **Failure degrades to an empty snapshot, not to a throw.** If `SCDynamicStoreCreate` fails,
  `snapshot()` returns `NetworkSnapshot(services: [], primaryServiceUUID: nil)` — the resolver
  reads that as `.down`, so the fail-closed policy still fires. Never "optimise" this into a
  cached last-good snapshot.
- **A service with no `UserDefinedName` is dropped entirely** from the snapshot and therefore
  from the settings picker.
- **`Setup:` vs `State:` split is deliberate:** configuration (name, interface type) comes from
  `Setup:/Network/Service/<uuid>/…`, liveness (`InterfaceName`, `PrimaryService`) from
  `State:/…`. Mixing them makes a configured-but-down tunnel look up.
- **Caching is forbidden on the geo path.** `URLSessionHTTPFetcher` uses an ephemeral
  configuration, `urlCache = nil`, and `reloadIgnoringLocalAndRemoteCacheData` on both the
  configuration and each request; `GeoProbe` keeps no state between probes. A cached 200 would
  freeze the reported country while the real exit node changed.
- **No connection pool between probes.** `URLSessionHTTPFetcher.fetch` builds its own
  `URLSession` (and `MetricsCollector`) per request and calls `invalidateAndCancel` on the way out.
  A fake-IP tunnel (`198.18.0.0/15`) drops TCP connections silently on a client restart, the
  verdict fingerprint does not change, and a shared session kept handing every probe the same dead
  connection — timeouts for minutes on a healthy VPN, with DNS/connect/TLS phases all `0` in
  `checks.json`. Do not "optimise" the session back into a stored property.
  [bugs/stale-pooled-connection-under-fake-ip-tunnel](../bugs/stale-pooled-connection-under-fake-ip-tunnel.md).
- **The IP from ipinfo is validated by `IPAddress.isValid` before it is interpolated into the
  confirmation URLs.** A string from the network must never reach a URL unchecked.
- **The address check has its own invariants.** Only an https URL is requested (`IPService.isValidURL`
  also in `IPChecker.ask`; a bad one is a `transport("некорректный URL")` answer), redirects are
  not followed, headers never enter a trace, and a body is read as an address by the configured
  field path or whole (`AddressCheck.extractAddress`; IPv6 is a refusal). A service's failure is a
  *reading*, not an error — the agreement rule decides what silence means.
- **A failed confirmation is not an error.** Both confirmers failing yields
  `.resolved` with `confirmedCountry == nil`; turning that into a kill decision is
  `GuardPolicy`'s job (strict fail-closed), not the probe's.
- **The token is read per probe through a closure** (`TokenBox`), so editing it in settings takes
  effect without rebuilding `GeoProbe`. An empty/absent token short-circuits to `.unavailable`
  with zero network traffic.
- **Confirmation and the fallback own-address request get their own fetcher**
  (`geoConfirmationTimeoutSeconds`, 5s — the same as ipinfo and as Linux, where all three share
  one timeout). It used to be 2.5s to keep the fail-closed window short, but the probe never holds
  the tick and targets run until the answer: through a fake-IP tunnel DNS alone takes ~1s and TLS
  another ~1s, successful geojs answers sat right under the 2.5s cap (1.0–2.3s, up to 3.4s on Linux),
  and while ipinfo stayed silent from the provider's exit for an hour, a truncated fallback answer
  paused targets almost every minute with the VPN intact. Worst-case probe is now ~15s
  (ipinfo + two confirmers) instead of ~10s.
- **argv is opt-in.** `allProcesses(includeArguments: false)` is the default; `ProcessEnforcer`
  asks for argv only when at least one rule is `.script`. The full sweep of ~820 processes is
  ~2 ms (~5 ms with argv) and runs every 250 ms while unsafe, so this is a hot path.
- **argv is kept as separate elements, never joined.** Script targets are matched by exact
  equality of one argv element (`ProcessMatcher` uses set disjointness against `launchPaths`);
  substring matching killed look-alike wrappers and processes that merely mentioned the path.
- **argv buffer size is asked from the kernel** (`sysctl` with `nil` buffer) and capped at
  `ARG_MAX`, not preallocated — a fixed 256 KiB per process cost tens of MB on the hot path.
- **`ESRCH` counts as delivered.** `SignalResult.isDelivered` is true for `nil` and `ESRCH` alike,
  for every signal (`kill`, `stop`, `resume`): a process that vanished between enumeration and
  the signal is a success, not a failure.
- **A pid is not an identity across a pause.** The stopped-process ledger (`weto-shared.md`)
  pairs pid with `executablePath` before trusting "already stopped" or resuming on a crash
  restart — pid reuse would otherwise SIGCONT a stranger.
- **`TargetResolver` resolves symlinks into `path` and keeps the original candidate in
  `launchPaths`.** `TargetRule.init` merges `path` into `launchPaths`, so both spellings match.
  This is what makes `/usr/bin/nano` work when `proc_pidpath` reports `pico`.
- **Shebang ⇒ `.script` kind ⇒ argv matching.** A two-byte `#!` read decides the kind; for
  script targets `proc_pidpath` points at the interpreter (`node` for `qwen`), so path matching
  would take out every Node process.
- **Resolution order is fixed:** `.app` path suffix → bundle identifier (only when the entry
  has no `/` and contains `.`) → executable in a hardcoded search list (`/opt/homebrew/{bin,sbin}`,
  `/usr/local/{bin,sbin}`, `/usr/bin`, `/bin`, `/usr/sbin`, `/sbin`).
- **`PATH` is not consulted** — the search list is hardcoded. Anything outside it must be
  entered as an absolute path.
- **Keychain writes report failures.** `write` returns `Result`, and a swallowed error used to
  present an in-memory-only token as saved; `errSecItemNotFound` on delete is success.
- **`FlagImageStore.image(for:)` is synchronous and never touches the network.** The set ships
  in the bundle, so the first country renders without a round trip. The store used to fetch from
  a CDN and cache to disk: `cdn.jsdelivr.net` is blocked in Russia, and the download woke nobody —
  a flag sat in the cache unshown until the next observable state change.
- **The traffic carrier is asked of the kernel, never of the network configuration.**
  `State:/Network/Global/IPv4` is computed by `configd` from *network services*, and a tunnel
  opened outside NetworkExtension has no service at all: `scutil --nc list` is empty for it,
  `Setup:/Network/Service/…` has no entry, and `PrimaryInterface` names the underlying Wi-Fi while
  every public packet already leaves through `utun6`. Verified on a live machine. Dumping the
  default route is no better — such a client may not claim the default route at all, laying down
  prefix routes instead (`route get default → en0`, `route get 8.8.8.8 → utun6`).
- **The probe destination is the ipinfo host, not a fixed public address.** Clients exclude
  individual addresses from the tunnel: on the owner's machine `1.1.1.1` is pinned to `en0` by an
  explicit route, so probing it would declare a healthy tunnel broken. Ask about the address the
  verdict request will actually travel to.
- **Name resolution never blocks the guard.** The snapshot is taken every tick and DNS answers in
  seconds, so resolution runs on its own queue; the last known address survives a resolver outage,
  and `unresolved` is reported only when no address was ever obtained. A blinking resolver must not
  invalidate the verdict and kill targets.
- **"Raised" means `IFF_UP` and `IFF_RUNNING` together.** An interface switched on with no live
  link (`wg0` with no peer, a `tun` whose process died) carries nothing, and a tunnel that reads
  as up there would keep targets running through a dead VPN. The list is a separate boundary
  because interfaces cannot be raised or dropped in a test.
- **Route changes are only visible on `PF_ROUTE`.** A client that edits routes directly touches
  neither `Global/IPv4` nor any service, so `SCDynamicStore` notifications stay silent. Bringing up
  a tunnel adds routes by the hundred, so the burst is coalesced into one event.

## Failure hotspots
<!-- generated, verify -->
- **`NetworkEventSource` lifecycle and threading.** `SCDynamicStoreContext` holds
  `Unmanaged.passUnretained(self)` with no retain/release callbacks; correctness depends on
  `stop()` removing the run loop source before the object dies. Callbacks arrive from at least
  three places (private queue for `NWPathMonitor`, main run loop for `SCDynamicStore`,
  notification queue for `NSWorkspace`), so the handler is read under `NSLock` — any new
  emitter must go through `emit`. The `SCDynamicStore` source is attached to
  `CFRunLoopGetMain()`, so `start()` is useless without a live main run loop.
- **`NWPathMonitor` fires once immediately on `start`**, so the first trigger arrives before any
  real network change; code that treats the first event as "something changed" misbehaves.
- **Silently invisible processes.** `allProcesses` skips any pid where `proc_pidpath` returns
  ≤ 0 (other users, SIP-protected, races). A target running under a different user is simply
  never seen — this reads as "the kill didn't work".
- **`KERN_PROCARGS2` parsing.** argc is decoded byte-wise little-endian from the first 4 bytes,
  the first NUL-separated chunk (the exec path) is dropped, then `argc` chunks are taken. Any
  change to the drop/prefix arithmetic silently shifts argv and breaks script matching.
- **`proc_listallpids` counts pids, it does not count bytes.** The `buffersize` argument is in
  bytes, but the return value is already divided by `sizeof(int)` inside libproc. Dividing it
  again left exactly a quarter of the list — and the *newest* quarter, because the kernel walks
  `allproc` from newest to oldest. Anything older than the last ~200 launches was invisible:
  a long-lived target was never killed and never listed as running, and a VPN app opened a week
  ago read as closed. Every existing test spawned its process moments before the sweep, so none
  of them saw it; the guard is `launchd` (pid 1), which must always be in the list.
- **`proc_listallpids` races.** Capacity is queried, then over-allocated by 64 slots; processes
  spawning between the two calls can still be missed on that sweep.
- **The terminal mode is only as good as `terminalDevice`.** It is set only when
  `PROC_FLAG_CONTROLT` is present; `0` means no tty and nothing is captured. `restore` refuses a
  blob whose size differs from `MemoryLayout<termios>.size`. Any user process may set the mode of
  a tty it owns: `SIGTTOU` threatens only background members of that terminal's session, which
  weto is not.
- **`kill` returning `EPERM`** (root-owned target) is a genuine, unrecoverable failure that must
  surface to the user, unlike `ESRCH`.
- **Keychain is unavailable in unbundled runs** (`swift run WetoMenuBar`, and partly under
  `xctest`): `read` returns `nil`, so the token looks unset and the probe reports
  "no ipinfo token".
- **`RouteProbeTests` and `NetworkSnapshotReaderTests` read the live machine.** The route table
  cannot be faked, so they compare the probe against `/sbin/route -n get` and check that the
  outgoing address belongs to the named interface. They skip — never fail — when the machine has
  no route out; asserting a specific interface would make the suite machine-dependent.
- **The two confirmers are substitutes, and the choice is adaptive.** There is no "primary and
  fallback": a refusal or a 429 puts that service on a 300 s cooldown
  (`Constants.confirmationCooldownSeconds`) and the other one is asked, with the last service
  that answered asked first. Cooldown is a preference, not a ban — when all of them are cooling
  they are all asked anyway. Which services and why:
  `.claude/docs/decisions/geo-confirmation-services.md`; how to re-measure which exit the
  provider releases each of them through:
  `.claude/docs/runbooks/verify-geo-services.md`.
- **The flag set must cover every two-letter code a geo service can name.** A gap shows up as a
  blank menu bar icon, not as a red test — `FlagImageStoreTests` walks the system's region list for
  exactly that reason. The set is regenerated by `shared/tools/sync-flags.sh`; the copy under
  `macos/Sources/WetoDesign/Flags` is generated and must not be edited by hand.

## Related docs
- `.claude/rules/ARCHITECTURE.md` — module index and the invariants shared by both platforms
- `AGENTS.md` — boundary invariant and the domain traps summarised above
- `bugs/tunnel-without-network-service.md` — why the route owner is asked of the kernel
- `decisions/vpn-app-instead-of-tunnel.md` — why there is no tunnel picker any more
- `decisions/vpn-tunnel-in-terminal-version.md` — why the raised-interface list came back
- `decisions/geo-confirmation-services.md` — the request budget this module spends
- `decisions/pause-instead-of-kill.md` — the signal-order contract `ProcessSignaling` enforces
- `bugs/stale-pooled-connection-under-fake-ip-tunnel.md` — why the fetcher has no shared session
- `bugs/tmux-takes-the-terminal-from-a-paused-target.md` — why `TerminalModeKeeping` and
  `TerminalForegroundReturning` exist
- `features/terminal-target-returns-after-pause.md` — весь путь возврата цели

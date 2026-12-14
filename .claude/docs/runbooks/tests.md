# Tests

How to run the two independent test layers of weto: XCTest suites via SwiftPM and shell contracts under `macos/scripts/tests/`. No Docker, no Makefile — everything runs directly on the host (macOS 26+, Apple Silicon or Intel x86_64).

## Steps

### 1. XCTest suites (SwiftPM)

```bash
cd macos && swift build                              # compile first, faster feedback on syntax errors
cd macos && swift test                               # all test targets (694 tests)
cd macos && swift test --filter WetoCoreTests        # single target
cd macos && swift test --filter GuardPolicyTests     # single class
cd macos && swift test --filter test_written_secret_is_read_back   # single case
```

Test targets declared in `macos/Package.swift` (`macos/Tests/<name>/`):

| Target | Depends on | Covers |
| --- | --- | --- |
| `module-boundary-contract.sh` | все модули macOS и таргеты `UpdateKit` | разрешённые импорты по слоям: ядро без системы, `WetoSystem` без UI; `CryptoKit` в пакете — только в `UpdateKitSignature` (и в `WetoCLI`) |
| `WetoCoreTests` | `WetoCore` | `AddressCheckTests` / `IPServiceListTests` (agreement rule, field path, list invariants), `JournalExport` fixture v8, policy decisions (`GuardPolicy`, `GuardPolicyLocal`), `ProcessMatcher`, `IPRange`, geo response parsing, `GuardMachineTests` (the pause/kill reducer against `shared/fixtures/guard-transitions.json`), `VPNTunnelStatusTests`, `TerminalReturnTrackerTests` (цикл возврата цели в терминал) |
| `WetoSystemTests` | `WetoSystem`, `WetoCore` | boundary adapters: `IPCheckerTests` (parallel services, no redirects), `GeoProbe` (`HTTPFetcherPhasesTests` for DNS/connect/TLS/first-byte timing and `test_a_silent_pooled_connection_is_not_reused_by_the_next_request` — a local server that answers only on a second connection), `KeychainStore`, `FileSecretStoreTests`, `NetworkEventSource`, `NetworkSnapshotReader` (route + raised interfaces), process listing, `ProcessSignalerTests` (signal order and delivery), `TerminalLocatorTests`, `TerminalForegroundReturnerTests` (панель по терминалу, скрипты AppleScript, проверки бинарника и каталога сокетов, отказ от root), `TerminalModeKeeperTests` (raw mode captured on a real pty comes back after a shell-like change), `ForegroundJobPlanTests` (real pty job: `terminalDevice` from `e_tdev` resolves to `/dev/ttys*`) |
| `WetoSharedTests` | `WetoShared`, `WetoCore`, `WetoSystem`, `UpdateKit*` | VM layer: `GuardVM` (pause/resume, journal episodes; also the address check: disagreement, new address, «Помехи», the ipinfo group), `IPServicesCardModelTests`, `JournalExportFixtureTests`, `MaintenanceTests` (uninstall refused without the password), `ProcessEnforcerTests` (terminal mode captured before `SIGSTOP`, restored once in front again, dropped for a background or vanished target — through a recording `TerminalModeKeeping`), `LiveTmuxReturnTests` (настоящий tmux, только руками, см. раздел 6), `SettingsStore`, `EventLogStore`, `CheckLogStoreTests`, `StoppedLedgerTests`, `GuardNotifyingTests`, `LaunchAgentController`, `Maintenance`, `StatusPresentation`, `WetoUpdateTheme`, update banner texts |
| `WetoCLITests` | `WetoCLI`, `WetoCore`, `WetoSystem`, `WetoShared` | terminal version `weto`: `CommandParserTests` (grammar, help, parse errors), `CLICommandsTests` (every settings command against a temporary suite and directory, `vpn set` auto-detection), `SystemModeTests` (system paths under a temp root, non-root refusal hint, which commands stay open), `GuardStatusTests` (`status.json`, liveness by age and pid, `updateAvailable`), `ServiceTests` (plist text, idempotent install, `launchctl` calls), `UpdateTests` (asset names built from the version, signature + sum, trusted hosts, refusal texts, `O_EXCL|O_NOFOLLOW` temp file, daily check), `IPServiceCommandsTests` (`weto ipservice …`, secret values from stdin), `ServiceTests` (also the refusal of a system service from a directory not owned by root), `GuardLogTests` |
| `WetoDesignTests` | `WetoDesign` | `DesignResources` bundle resolution, `MenuBarImageRenderer`, `WetoResponseBlockTests` (highlight range), `WetoPauseBadgeTests` (countdown rounding), `WetoPillButtonStyleTests` (`.controlSize(.small)` is genuinely more compact than the default) |

`WetoCLI` is an executable target with its own test target (`@testable import`). `WetoHelper` and `WetoMenuBar` are executable targets with no test target: the helper's behaviour is root-only and the menu bar target is the `@main` entry point.

The update mechanism is a separate SPM package and its tests are **not** run by `swift test` of the root project:

```bash
cd macos && swift test --package-path macos/Packages/UpdateKit
```

| Target | Covers |
| --- | --- |
| `UpdateKitCoreTests` | `UpdateFeedConfiguration`, `SemanticVersion` / `ReleaseParser` (asset by exact name), `ReleasePackageURL` (first address only this repository's `releases/download/…`), `ChecksumListTests` (exact-name lookup in `SHA256SUMS`), `UpdatePolicy` (skip / reminder / clock moved back / auto-install), `UpdateProgress` (XPC triple, unknown phase), `UpdateDialogModel` |
| `UpdateKitSignatureTests` | `ReleaseVerifierTests`, `ReleaseSignatureFixtureTests` (runs `shared/fixtures/release-signature.json`: ok / assetMissing / badSignature) |
| `UpdateKitXPCTests` | `UpdaterService` reply mapping |
| `UpdateKitTests` | `UpdateController` against fake fetcher / installer / store / clock, `UserDefaultsUpdateStore`, `UninstallAuthorizationTests` |
| `UpdateKitHelperTests` | `HelperInstallState`, `HelperUpdateFlow` (refusals, ordering, recorded failures, signature before the reply, sum after the download), `ClientPinTests` (pin file, owner/mode/link checks, cdhash format), `TrustedPathTests`, `DownloadGuardTests`, `RotatingLogFileTests` (rotation, hard link), `HelperUninstallTests` (no right — nothing removed) |

CI (`.github/workflows/pr-checks.yml`, workflow `CI`, job `macos` on a matrix of two native runners — `macos-26` (arm64, check name **«Build & Test (macOS)»**, required by the `master` branch rule: keep the name) and `macos-26-intel` (x86_64, **«Build & Test (macOS Intel)»**), every PR — and only on
PRs: a `pull_request` run already tests the merge of the branch into `master`, so a second run
after the merge would re-check a tree that is already green) runs the same steps on each architecture: `swift build`, `swift test`, `swift test --package-path macos/Packages/UpdateKit`, then **Packaging contracts** — `bash macos/scripts/tests/build-artifact-contract.sh 9.9.9`, which does a real release build and therefore also runs `launch-agent-contract.sh` from inside `build.sh`. So both shell contracts below are gated on every PR, not only locally and on release. The step `chmod +x`s `build.sh`, `preinstall`, `postinstall` and both contract scripts before running them. A last step, **CLI archive**, runs `make-cli.sh release 9.9.9`, which fails when the binary's `lipo -archs` differs from the host architecture.

Intel locally on Apple Silicon (Rosetta): `cd macos && arch -x86_64 swift test --scratch-path /tmp/weto-x86` (a separate scratch path, so the arm64 `.build` is not rebuilt) and `arch -x86_64 /bin/bash scripts/tests/build-artifact-contract.sh 9.9.8`.

Both packaging failures the project has shipped so far ("the app never appeared" and "the popup crashed on click") were about packaging, which is why this step exists despite costing a full release build per PR.

### 2. Mocking rule of the project

Only system boundaries are substituted, and only through their protocols:
`GeoProbing`, `ProcessSignaling` (was `ProcessKilling`), `TerminalLocating`, `TerminalModeKeeping`,
`TerminalForegroundReturning`,
`StoppedLedgerPersisting`, `NetworkSnapshotReading`, `TargetResolving`, `NetworkEventSourcing`
(plus the adjacent `HTTPFetching`, `SecretStoring`, `ProcessLocating`, `InterfaceListing` in `macos/Sources/WetoSystem/`;
in `WetoCLI` — `ServiceControlling` (`launchctl`), `WetoAppDetecting`, `GuardProcessSignaling`, `CLIOutput`,
`ArchiveUnpacking` (`tar`), `ExecutableReplacing`; the update's network goes through `HTTPFetching`).
In the update package the boundaries are `ReleaseFetching`, `UpdateInstalling`,
`UpdateStateStoring`, `UpdateClock`, `URLOpening` — nothing else is substituted there either.
On Linux the same terminal-mode boundary is `weto_sys::terminal_mode::TerminalModeKeeping`,
injected with `ProcessEnforcer::with_terminal_modes` and recorded in
`weto-guard/tests/harness/mod.rs`: the real keeper would write to real ttys by invented device
numbers. Ввод `fg` там — `weto_sys::terminal_return::TerminalForegroundReturning`, подставляется через
`GuardController::with_terminal_returner`: настоящий запускал бы настоящий tmux.

Internal types are never substituted: `GuardPolicy`, `GuardController`, `ProcessEnforcer`, `ProcessMatcher` are exercised for real. This is what keeps the bulk of `WetoCoreTests` synchronous and double-free — `WetoCore` imports no system framework at all (project invariant, see `.claude/rules/ARCHITECTURE.md`). Test doubles live inline in the test file that needs them (`FakeFetcher` in `GeoProbeTests`, doubles in `GuardVMTests`, `LaunchAgentControllerTests`, `TestDoubles.swift` of `UpdateKitTests`); there is no shared mock/support target.

### 3. Launch agent contract

```bash
bash macos/scripts/tests/launch-agent-contract.sh <payload-root>
# e.g. after a build:
bash macos/scripts/tests/launch-agent-contract.sh macos/.build/release_build/_pkg-root
```

Takes the PKG payload root as its only argument and is also invoked automatically by `macos/scripts/build.sh` (line ~102) with the staged root, so a release build cannot be produced while the contract is red — which is also how it reaches CI (via the packaging-contracts step, which runs a real build).

What it asserts:

- `/Library/LaunchAgents` is absent/empty in the payload — the user agent must never be packaged system-wide.
- `Applications/Weto.app/Contents/MacOS/WetoMenuBar` exists and is executable.
- The update daemon *is* system-scoped: `Library/PrivilegedHelperTools/com.weto.helper` is in the payload, its `LaunchDaemons` plist is **not** (`postinstall` writes it, with a MachService, only when changed) and `postinstall` bootstraps it into the system domain; `macos/Resources/uninstall-weto.sh` boots it out and removes the pin right; `preinstall` leaves it loaded.
- Residency: `NSSupportsAutomaticTermination` and `NSSupportsSuddenTermination` are `false` in the built `Info.plist`, **and** `WetoMenuBarApp.swift` calls `disableAutomaticTermination` / `disableSuddenTermination`.
- `postinstall` resolves the console user's home via `NFSHomeDirectory`, writes into their `Library/LaunchAgents`, loads with `launchctl asuser … bootstrap`, does **not** verify startup via `pgrep`, and fails loudly when there is no GUI session.
- `preinstall` and the uninstaller remove both the user agent and the legacy system one, each with a `bootout` before deleting the plist.

`install-idempotency-contract.sh` (run against `preinstall`/`postinstall` in a sandbox with stub
`launchctl`, `sudo`, `codesign`, `security`) also pins the helper hardening: the agent plist is
written by the user's process (`sudo -u`), the daemon is not unloaded by `preinstall` and is
restarted last, a failure earlier makes the `trap` bootstrap it, the cdhash pin is written root 0600
in a 0700 directory and a non-cdhash string from `codesign` fails the install. A real installation
with the administrator password is not replaceable by it — manual procedure in `runbooks/release.md`
("Release signature").

### 4. Release artifact contract

```bash
bash macos/scripts/tests/build-artifact-contract.sh            # defaults to version 9.9.9
bash macos/scripts/tests/build-artifact-contract.sh 0.1.0
```

It performs a **real release build** (`macos/scripts/build.sh`), so run it in a separate `git worktree` or repo copy rather than in the tree you are editing. CI runs exactly `… 9.9.9` as the "Packaging contracts" step, on a fresh checkout where that concern does not apply.

What it asserts:

- `md5` of `macos/Sources/WetoCore/Constants.swift` and `macos/Resources/Weto-Info.plist` is unchanged before/after the build — the release script must not touch tracked files, the version only lands in the staging copy of the plist.
- `macos/.build/release_build/Weto-<version>.pkg` exists.
- `pkgutil --payload-files` contains no `docs/`.
- `CFBundleShortVersionString` inside the payload's `Weto.app/Contents/Info.plist` equals the requested version (not just the file name).
- The generated `Distribution` limits installation to the architecture of the staged
  `WetoMenuBar` executable. A native x86_64 PKG is therefore built on Intel, and an arm64 PKG on
  Apple Silicon.

### 4a. Terminal version: installer contract and CLI archives

```bash
bash shared/cli/tests/install-contract.sh            # macOS (arm64, x86_64) or Linux; needs curl
macos/scripts/make-cli.sh release 9.9.9              # archive must list only `weto`, host architecture
```

`install-contract.sh` fakes a release as a directory served over `file://` (`WETO_BASE_URL`,
`WETO_REQUIRE_ROOT=0`) with a stub `weto` that records its arguments, and asserts: only the file
verified against `SHA256SUMS` is installed, `service install` is called, a re-run installs over,
a corrupted archive installs nothing, and (with `uname` faked) that macOS x86_64 picks the
`-macos-x86_64` archive and never the arm64 one. CI runs it in the Linux jobs of `pr-checks.yml`
and `release.yml` only — on macOS it is local. `make-cli.sh release 9.9.9` runs in the macOS PR
jobs of both architectures (step «CLI archive»).

Linux side: `linux/crates/weto-cli/tests/{commands,run,service,status,system,update}.rs` run with
the workspace (657 tests in total); `system.rs` covers root paths under a temp root, `update.rs`
the fake `ReleaseFetching` / `BinaryFiles`. The PR build (`scripts/build.sh 9.9.9`) also builds
the static musl CLI and fails on a dynamic binary.

### 4b. Shared Rust crates under Windows

```bash
linux/scripts/dev.sh cargo check --target x86_64-pc-windows-gnu \
  -p weto-core -p weto-config -p weto-sys -p weto-guard -p weto-update
```

Fast local check in the dev container (mingw + target `x86_64-pc-windows-gnu`): it catches only a
Linux dependency leaking into shared code, not the behaviour of paths, threads and network.
`dev.sh` builds the image only when it is missing, so an image built before the mingw line must be
rebuilt once: `docker build -t weto-rust-dev -f linux/scripts/Dockerfile.dev linux/scripts`.

Behaviour is checked on a real Windows by CI: job `windows-shared` in `pr-checks.yml`, runners
`windows-2025` (x86_64) and `windows-11-arm` (aarch64; Rust is installed with rustup if absent),
`cargo clippy … --all-targets -- -D warnings` and `cargo test` for the same five crates, from
`linux/`. Linux-only integration tests are compiled out there by `#![cfg(target_os = "linux")]`.

### 4c. Windows workspace (`windows/crates`)

```bash
linux/scripts/dev.sh bash -c 'cd ../windows/crates && cargo test'      # чистая часть
linux/scripts/dev.sh bash -c 'cd ../windows/crates && cargo clippy --target x86_64-pc-windows-gnu --all-targets -- -D warnings'
```

Свой Cargo workspace (`weto-sys-windows`, `weto-ffi`, `weto-icons`) с path-зависимостями
на `linux/crates/*`. В контейнере идут только чистые модули — `process_table`, `target_resolver`,
`view`, `command`, `update`, `uninstall`:
всё, что зовёт Windows API, стоит под `cfg(windows)`, поэтому `cargo test` на Linux его не видит,
а clippy под `x86_64-pc-windows-gnu` его компилирует и проверяет, но не запускает. Тот же образ
с mingw, что и для 4b.

Живые тесты — `weto-sys-windows/tests/live.rs` и `weto-ffi/tests/abi.rs` (`cfg(windows)`) —
идут только на раннерах: настоящие процессы приостанавливаются, продолжаются и завершаются
(наблюдение — по состояниям потоков), проба маршрута сверяется с `Find-NetRoute`, токен и ключ
`Run` пишутся в Диспетчер учётных данных и реестр раннера; `abi.rs` проводит весь мост через ABI
с `APPDATA`/`LOCALAPPDATA` во временном каталоге. На машине разработчика под Windows они тоже
пройдут, но тронут его реестр и учётные данные (значение `Weto` в `Run`, `com.weto.ipinfo`).

CI: job `windows` в `pr-checks.yml`, раннеры `windows-2025` и `windows-11-arm`, из `windows/crates`:
`cargo fmt --all --check`, `cargo clippy --workspace --all-targets -- -D warnings`,
`cargo test --workspace --no-fail-fast`. Что проверяет каждый тест — `modules/windows.md`.

### 4d. Windows app and installer (`windows/app`, `windows/installer`)

Собирается только на Windows: `bash windows/scripts/build.sh 9.9.9 <x86_64|aarch64>` в Git Bash
(Rust, .NET SDK из `windows/app/global.json`, Inno Setup 6 по пути `ISCC` или умолчанию
`C:\Program Files (x86)\Inno Setup 6\ISCC.exe`). Живой Windows-машины у проекта нет, поэтому
глаза заменяет CI: job `windows-app` в `pr-checks.yml` (`windows-2025`, `windows-11-arm`):

1. **Build** — `windows/scripts/build.sh 9.9.9 "$ARCH"`: мост, иконки, `dotnet publish`, `setup.exe`.
2. **Screenshots** — `windows/scripts/tests/screenshot.ps1 -Exe … -Flag <флаг> -Out screens/<имя>`
   с флагами `--show-status`, `--show-status-sample` (образец паузы из `view::sample_status`),
   `--show-settings`, `--show-settings-end` (низ окна настроек), `--show-update-sample`
   (баннер и окно по `update::sample_update`); файл на окно, артефакт `windows-screens-<arch>`
   (выгружается и при падении).
3. **Installer contract** — `windows/scripts/tests/installer-contract.ps1 -Setup …`, `timeout-minutes: 15`:
   тихая установка (файлы, ярлык в «Пуске», Weto запущен), установка поверх работающего
   (новый pid), обновление из приложения (событие выхода выставляется сразу после запуска
   установщика: мьютекс свободен раньше, чем файлы), тихое удаление (нет каталога программы, ярлыка,
   `%APPDATA%\weto`, `%LOCALAPPDATA%\weto`, значения `Run`, записи `com.weto.ipinfo`).
   Установщик пишет `/LOG=`, на отказе журнал Inno печатается целиком.
   Тот же контракт идёт в job `windows` у `release.yml`.

Генераторы: job `generators` проверяет, что `gen-tokens --out-xaml-dir windows/app/Weto/Themes`
ничего не меняет — правка `Tokens.*.xaml` руками валит CI.

Ловушки, каждая уже стоила прогона:
- **`.ps1` — UTF-8 с BOM.** Windows PowerShell 5.1 читает файл без BOM в ANSI-кодировке, и байт
  `0x82` из буквы «т» становится кавычкой — скрипт ломается на разборе.
- **`Start-Process -Wait` в PS 5.1 ждёт всё дерево процессов**, а установщик в конце запускает
  Weto, который не выходит, — контракт висел до таймаута раннера. Ждать `-PassThru` + `WaitForExit()`.
  Деинсталлятор перезапускает себя из временного каталога и выходит сразу: конец удаления —
  исчезнувший каталог программы, а не код возврата.
- **Скриншоты — `PrintWindow` по окнам процесса, не снимок экрана:** на `windows-11-arm` экран
  закрыт OOBE (экран первичной настройки), и снимок показывал только его.
- **Скриншоты — в Windows PowerShell 5.1, не pwsh:** `Add-Type` на `System.Drawing` в pwsh 7
  вытесняет стандартные ссылки.
- **В Git Bash ключи ISCC `/D…` требуют `MSYS_NO_PATHCONV=1`**, иначе MSYS переписывает их в пути.
- Зависание установщика (окно, которого никто не закроет) без `timeout-minutes` держало бы раннер шесть часов.

### 5. Why these cannot be unit tests

<!-- generated, verify -->

Every invariant above lives in artifacts that XCTest never sees: shell installer scripts (`preinstall`, `postinstall`, `macos/Resources/uninstall-weto.sh`), the `pkgbuild` payload layout, and the generated `Info.plist`. A Swift process cannot observe how `installer` will lay out `/Library`, whether the staged plist got the version, or whether `postinstall` picked the console user's home instead of root's — and the failure mode of each is silent (app installed but never guarded, agent registered in the wrong domain, unsigned bundle). The contracts are grep-and-plist assertions on real build output, which is the only place that evidence exists.

### 6. Живые проверки возврата в терминал

Моки не покажут, что шелл забирает терминал у стоящей цели, поэтому есть проверки на настоящих
мультиплексорах. Они запускаются только руками: без переменных тесты пропускаются, в CI и контейнере
разработки Linux ни tmux, ни screen нет.

```bash
# macOS
cd macos && WETO_LIVE_TMUX=1 swift test --filter LiveTmuxReturnTests
# с настоящей программой, никакого запроса она не отправляет: текст набирается без Enter
cd macos && WETO_LIVE_TMUX=1 WETO_LIVE_TARGET=$HOME/.local/bin/claude swift test --filter LiveTmuxReturnTests
# без tmux, в настоящем приложении, уже открытом вручную; открывает своё окно (или terminal)
cd macos && WETO_LIVE_APP=iterm swift test --filter LiveTerminalAppReturnTests

# Linux, не от root: от root возврат отказывает, ничего не запуская
WETO_LIVE_TMUX=1 WETO_LIVE_SCREEN=1 WETO_LIVE_SHELL=/usr/bin/zsh <бинарник теста live_return>
```

Тест на Linux — `linux/crates/weto-guard/tests/live_return.rs`. `WETO_LIVE_SHELL` по умолчанию `/bin/bash`.

## Common issues

- **`XCTSkip` in `WetoSystemTests`** — expected, not a failure: `NetworkEventSourceTests` skips when no running app exposes a bundle ID, `NetworkSnapshotReaderTests` skips when the machine has no network service literally named `Wi-Fi`. These read the live system, so results differ per machine.
- **Keychain/notification tests under `swift run` or bare `swift test`** — `Bundle.main` is the xctest runner, not the app bundle. `Constants.appVersion` therefore checks `CFBundleIdentifier` and returns `dev`, and `UpdateController` takes the current version as a parameter. Don't "fix" a version mismatch by trusting `Bundle.main`.
- **`DesignResourcesTests` failing after moving resources** — resources must resolve through `DesignResources`, never `Bundle.module`; the generated `Bundle.module` only looks at the bundle root and the build machine's absolute path, and a resource bundle in the `.app` root makes `codesign` refuse to seal.
- **`build-artifact-contract.sh` reporting "сборка изменила отслеживаемые файлы версии"** — something in the release path is writing the version into tracked sources instead of the staging copy.
- **`launch-agent-contract.sh` failing with no payload** — the argument is mandatory; the script exits immediately if the payload root is not passed.
- **A PR red on "Packaging contracts" but green on `swift test`** — the break is in the release path, not in Swift behaviour: every `build.sh` guard (resource bundle, ad-hoc signing, `<relocate>`) and the whole launch-agent contract now gate PRs. `runbooks/release.md` lists what each failure message means.

## Where logs / metrics

- `swift test` output only; no test reports are archived. Build products and the release artifact under `macos/.build/` (`macos/.build/app/Weto.app`, `macos/.build/release_build/`).
- CI runs: GitHub Actions "PR Checks" workflow on `squaretus/weto`.
- Shell contracts print a single `✓`/`✗` line and exit non-zero on the first violation (`set -euo pipefail`).
